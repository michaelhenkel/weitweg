//! One consumer owns the RFB read stream and its per-connection framebuffer.
use super::{
    MessageDeadline, Viewer, WriteCommand, deadline::PeerBudget, encoding, message::server,
};
use crate::{
    coverage::Coverage,
    decode::{Decoder, Encoded},
    error::Error,
    media::Media,
    model::{Event, Frame, MAX_COMPRESSED_BYTES, MAX_TEXT_BYTES, Patch, Rect, Size},
    pasteboard::{self, Contents, Pasteboard},
    pixel::PixelFormat,
};
use std::time::Duration;
use tokio::{
    io::{AsyncRead, AsyncReadExt, BufReader},
    sync::mpsc,
};

const MAX_RECTANGLES: u16 = 4096;
const MAX_SCREENS: u8 = 32;
const MAX_BATCH_BYTES: usize = 8 * 1024 * 1024;
const MAX_BATCH_PATCHES: usize = 64;

pub(crate) async fn read_loop<R: AsyncRead + Unpin>(
    reader: R,
    size: Size,
    commands: mpsc::Sender<WriteCommand>,
    events: &mpsc::Sender<Event>,
    timeout: Duration,
    viewer: &Viewer,
) -> Result<(), Error> {
    let mut reader = BufReader::with_capacity(64 * 1024, reader);
    let mut deadline = MessageDeadline::new(timeout, viewer.visibility.clone());
    let media = viewer.media_peer.map(|peer| {
        Media::new(
            peer,
            timeout.min(Duration::from_secs(10)),
            viewer.visibility.clone(),
        )
    });
    let format = viewer.pixel_format;
    let apple = viewer.apple;
    let surface = tokio::task::spawn_blocking(move || Surface::new(size, format, apple))
        .await
        .map_err(|_| Error::Worker)??;
    let mut updates = FramebufferUpdates {
        size,
        commands,
        events,
        viewer,
        media,
        surface: Some(surface),
        can_resize: viewer.virtual_display,
        subscription: None,
        pasteboard: viewer.pasteboard.then(Pasteboard::default),
    };
    loop {
        // An idle desktop can remain silent indefinitely. Only a complete first
        // byte starts a message, after which a single budget spans all its reads.
        let kind = if let Some(media) = updates.media.as_mut() {
            tokio::select! {
                kind=reader.read_u8()=>kind?,
                request=media.next_request()=> {
                    updates.send(WriteCommand::Media(request?)).await?;
                    continue;
                }
            }
        } else {
            reader.read_u8().await?
        };
        let mut message = Message {
            reader: &mut reader,
            budget: deadline.budget(),
        };
        match kind {
            server::FRAMEBUFFER_UPDATE => updates.framebuffer_update(&mut message).await?,
            server::BELL => updates.publish(Event::Bell).await?,
            server::APPLE_STATUS if viewer.media_peer.is_some() || viewer.pasteboard => {
                let status = message.apple_status().await?;
                if let Some(pasteboard) = &mut updates.pasteboard
                    && let Some(records) = pasteboard.on_status(status)
                {
                    updates.send(WriteCommand::Pasteboard(records)).await?;
                }
                if let Some(media) = &mut updates.media
                    && let Some(request) = media.on_status(status, updates.size)?
                {
                    updates.send(WriteCommand::Media(request)).await?;
                }
            }
            server::APPLE_PASTEBOARD if viewer.pasteboard => {
                updates.receive_pasteboard(&mut message).await?;
            }
            server::APPLE_DRAG if viewer.apple => message.skip_drag().await?,
            server::SERVER_CUT_TEXT => {
                updates
                    .publish(Event::Clipboard(message.clipboard().await?))
                    .await?
            }
            _ => return Err(Error::Unsupported),
        }
    }
}

struct Message<'a, R> {
    reader: &'a mut R,
    budget: PeerBudget<'a>,
}

impl<R: AsyncRead + Unpin> Message<'_, R> {
    async fn byte(&mut self) -> Result<u8, Error> {
        self.budget.read(self.reader.read_u8()).await
    }
    async fn u16(&mut self) -> Result<u16, Error> {
        self.budget.read(self.reader.read_u16()).await
    }
    async fn u32(&mut self) -> Result<u32, Error> {
        self.budget.read(self.reader.read_u32()).await
    }
    async fn encoding(&mut self) -> Result<i32, Error> {
        self.budget.read(self.reader.read_i32()).await
    }
    async fn bytes(&mut self, len: usize) -> Result<Vec<u8>, Error> {
        let mut bytes = vec![0; len];
        self.budget.read(self.reader.read_exact(&mut bytes)).await?;
        Ok(bytes)
    }
    async fn skip_padding(&mut self) -> Result<(), Error> {
        self.budget
            .read(self.reader.read_exact(&mut [0; 3]))
            .await?;
        Ok(())
    }
    async fn rect(&mut self) -> Result<Rect, Error> {
        Ok(Rect {
            x: self.u16().await?,
            y: self.u16().await?,
            width: self.u16().await?,
            height: self.u16().await?,
        })
    }
    async fn apple_record(&mut self) -> Result<Vec<u8>, Error> {
        let len = self.u16().await?;
        self.bytes(len.into()).await
    }
    // MiscStatus is a server message, not a framebuffer rectangle.
    async fn apple_status(&mut self) -> Result<u16, Error> {
        self.byte().await?;
        if self.u16().await? != 4 {
            return Err(Error::InvalidMessage);
        }
        if self.u16().await? != 1 {
            return Err(Error::Unsupported);
        }
        self.u16().await
    }
    async fn clipboard(&mut self) -> Result<String, Error> {
        self.skip_padding().await?;
        let len = self.u32().await? as usize;
        if len > MAX_TEXT_BYTES {
            return Err(Error::Limit);
        }
        Ok(self.bytes(len).await?.into_iter().map(char::from).collect())
    }
    /// Reads past the names and image of an item dragged on the Mac: padding, a
    /// drag ID, the expanded size and the compressed size, then the zlib data.
    async fn skip_drag(&mut self) -> Result<(), Error> {
        self.skip_padding().await?;
        let _drag = self.u32().await?;
        let _expanded = self.u32().await?;
        let mut remaining = self.u32().await? as usize;
        let mut part = vec![0; remaining.min(32 * 1024)];
        while remaining > 0 {
            let count = remaining.min(part.len());
            self.budget
                .read(self.reader.read_exact(&mut part[..count]))
                .await?;
            self.budget.renew();
            remaining -= count;
        }
        Ok(())
    }
    async fn pasteboard(&mut self) -> Result<(pasteboard::Reply, Vec<u8>), Error> {
        let mut header = [0; pasteboard::Reply::HEADER_BYTES];
        self.budget
            .read(self.reader.read_exact(&mut header))
            .await?;
        let reply = pasteboard::Reply::parse(&header);
        let mut body = Vec::new();
        let mut part = vec![0; 32 * 1024];
        let mut remaining = reply.compressed_bytes;
        while remaining > 0 {
            let count = remaining.min(part.len());
            self.budget
                .read(self.reader.read_exact(&mut part[..count]))
                .await?;
            self.budget.renew();
            // Read past contents that are too large to keep.
            if reply.fits() {
                body.extend_from_slice(&part[..count]);
            }
            remaining -= count;
        }
        Ok((reply, body))
    }
    async fn pixels(
        &mut self,
        format: PixelFormat,
        count: usize,
        encoding: i32,
    ) -> Result<Encoded, Error> {
        match encoding {
            encoding::RAW => Ok(Encoded::Raw(
                self.bytes(count * format.bytes_per_pixel()).await?,
            )),
            encoding::COPY_RECT => Ok(Encoded::Copy {
                x: self.u16().await?,
                y: self.u16().await?,
            }),
            encoding::ZLIB | encoding::ZRLE => {
                let len = self.u32().await? as usize;
                if len > MAX_COMPRESSED_BYTES {
                    return Err(Error::Limit);
                }
                let bytes = self.bytes(len).await?;
                Ok(if encoding == encoding::ZLIB {
                    Encoded::Zlib(bytes)
                } else {
                    Encoded::Zrle(bytes)
                })
            }
            _ => Err(Error::Unsupported),
        }
    }

    async fn screen_layout(&mut self, size: Size) -> Result<Option<(u32, u32)>, Error> {
        let count = self.byte().await?;
        self.skip_padding().await?;
        if !(1..=MAX_SCREENS).contains(&count) {
            return Err(Error::InvalidMessage);
        }
        let mut screen = None;
        for _ in 0..count {
            let id = self.u32().await?;
            let bounds = self.rect().await?;
            let flags = self.u32().await?;
            if bounds.validate(size)? == 0 {
                return Err(Error::InvalidMessage);
            }
            if count == 1 {
                screen = Some((id, flags));
            }
        }
        Ok(screen)
    }
}

// The CPU framebuffer and compression dictionaries move together onto the
// blocking worker. A replacement surface becomes visible after its pixels arrive.
struct Surface {
    decoder: Decoder,
    coverage: Option<Coverage>,
    replacing: bool,
}
impl Surface {
    fn new(size: Size, format: PixelFormat, apple: bool) -> Result<Self, Error> {
        Ok(Self {
            decoder: Decoder::new(size, format)?,
            coverage: apple.then(|| Coverage::new(size)).transpose()?,
            replacing: false,
        })
    }
    fn resize(&mut self, old: Size, new: Size, apple: bool) -> Result<(), Error> {
        self.replacing |= old != new;
        if apple || old != new {
            self.coverage = Some(Coverage::new(new)?);
        }
        self.decoder.resize(new)
    }
    fn decode(&mut self, rect: Rect, encoded: Encoded) -> Result<Option<Patch>, Error> {
        let copied = matches!(encoded, Encoded::Copy { .. });
        let patch = self.decoder.decode(rect, encoded)?;
        if patch.pixels.is_empty() {
            return Ok(None);
        }
        if !copied && self.coverage.as_mut().is_some_and(|c| c.record(rect)) {
            self.coverage = None;
        }
        if !self.replacing {
            return Ok(Some(patch));
        }
        if self.coverage.is_some() {
            return Ok(None);
        }
        self.replacing = false;
        Ok(Some(self.decoder.complete_frame(patch)))
    }
}

#[derive(Default)]
struct PatchBatch {
    patches: Vec<Patch>,
    bytes: usize,
}

struct FramebufferUpdates<'a> {
    size: Size,
    can_resize: bool,
    subscription: Option<Size>,
    commands: mpsc::Sender<WriteCommand>,
    events: &'a mpsc::Sender<Event>,
    viewer: &'a Viewer,
    media: Option<Media>,
    surface: Option<Surface>,
    pasteboard: Option<Pasteboard>,
}

impl FramebufferUpdates<'_> {
    async fn send(&self, command: WriteCommand) -> Result<(), Error> {
        self.commands.send(command).await.map_err(|_| Error::Closed)
    }
    async fn publish(&self, event: Event) -> Result<(), Error> {
        self.events.send(event).await.map_err(|_| Error::Closed)
    }
    async fn receive_pasteboard<R: AsyncRead + Unpin>(
        &mut self,
        msg: &mut Message<'_, R>,
    ) -> Result<(), Error> {
        let (reply, body) = msg.pasteboard().await?;
        if self
            .pasteboard
            .as_ref()
            .is_some_and(|pasteboard| pasteboard.is_outdated(&reply))
        {
            return Ok(());
        }
        let contents = tokio::task::spawn_blocking(move || reply.contents(&body))
            .await
            .map_err(|_| Error::Worker)?;
        match contents {
            Contents::TextAvailable => {
                self.send(WriteCommand::Pasteboard(pasteboard::fetch_data()))
                    .await
            }
            Contents::Text(text) => self.publish(Event::Clipboard(text)).await,
            Contents::NoText => self.publish(Event::Clipboard(String::new())).await,
        }
    }
    fn covered(&self) -> bool {
        self.surface.as_ref().is_some_and(|s| s.coverage.is_none())
    }

    async fn framebuffer_update<R: AsyncRead + Unpin>(
        &mut self,
        msg: &mut Message<'_, R>,
    ) -> Result<(), Error> {
        msg.byte().await?;
        let count = msg.u16().await?;
        if count > MAX_RECTANGLES && count != u16::MAX {
            return Err(Error::Limit);
        }
        let pipelined = self.media.is_none() && self.covered() && !self.viewer.auto_updates;
        if pipelined {
            self.send(WriteCommand::Request {
                size: self.size,
                incremental: true,
            })
            .await?;
        }
        let mut batch = PatchBatch::default();
        let mut layout_changed = false;
        for index in 0..count {
            if index >= MAX_RECTANGLES {
                return Err(Error::Limit);
            }
            let rect = msg.rect().await?;
            let encoding = msg.encoding().await?;
            if encoding == encoding::LAST_RECT {
                break;
            }
            if self.viewer.finishing.is_cancelled()
                && matches!(encoding, encoding::MEDIA_OFFER | encoding::MEDIA_ANSWER)
            {
                return Err(Error::Closed);
            }
            if self.media_rectangle(msg, encoding).await? {
                continue;
            }
            match encoding {
                crate::apple_display::DISPLAY_INFO if self.viewer.virtual_display => {
                    let record = msg.apple_record().await?;
                    if let Some(size) = crate::apple_display::single_display(&record)? {
                        if size != self.size {
                            layout_changed |= self.install_layout(size, None, &mut batch).await?;
                        } else if self.media.is_some() {
                            // A density change can keep the same pixel dimensions.
                            self.geometry().await?;
                        }
                    }
                }
                encoding::DESKTOP_SIZE | encoding::EXTENDED_DESKTOP_SIZE => {
                    let size = Size {
                        width: rect.width,
                        height: rect.height,
                    };
                    size.pixel_count()?;
                    let screen = if encoding == encoding::EXTENDED_DESKTOP_SIZE {
                        let screen = msg.screen_layout(size).await?;
                        if rect.x == 1 && rect.y != 0 {
                            self.publish(Event::ResizeRejected).await?;
                            continue;
                        }
                        screen
                    } else {
                        None
                    };
                    layout_changed |= self.install_layout(size, screen, &mut batch).await?;
                }
                _ => {
                    self.pixel_rectangle(msg, rect, encoding, &mut batch)
                        .await?
                }
            }
        }
        self.flush(&mut batch).await?;
        self.request_next(pipelined, layout_changed).await
    }
    async fn media_rectangle<R: AsyncRead + Unpin>(
        &mut self,
        msg: &mut Message<'_, R>,
        encoding: i32,
    ) -> Result<bool, Error> {
        let Some(media) = &mut self.media else {
            return Ok(false);
        };
        if encoding == encoding::MEDIA_ANSWER {
            return Ok(true);
        }
        if encoding != crate::media::ENCODING && !encoding::MEDIA_NOTIFICATIONS.contains(&encoding)
        {
            return Ok(false);
        }
        let body = msg.apple_record().await?;
        media.set_resize_capability(self.can_resize);
        if encoding == crate::media::ENCODING
            && let Some(response) = media.negotiate(&body, self.size, self.events).await?
        {
            self.send(WriteCommand::Media(response)).await?;
        }
        Ok(true)
    }
    async fn geometry(&self) -> Result<(), Error> {
        self.publish(Event::DesktopGeometry {
            size: self.size,
            can_resize: self.can_resize,
            requested: None,
        })
        .await
    }
    async fn install_layout(
        &mut self,
        size: Size,
        screen: Option<(u32, u32)>,
        batch: &mut PatchBatch,
    ) -> Result<bool, Error> {
        size.pixel_count()?;
        self.flush(batch).await?;
        let old = self.size;
        let apple = self.viewer.apple;
        let mut surface = self.surface.take().ok_or(Error::Worker)?;
        self.surface = Some(
            tokio::task::spawn_blocking(move || {
                surface.resize(old, size, apple)?;
                Ok::<_, Error>(surface)
            })
            .await
            .map_err(|_| Error::Worker)??,
        );
        self.size = size;
        self.can_resize = self.viewer.virtual_display || screen.is_some();
        self.send(WriteCommand::Layout { size, screen }).await?;
        if self.media.is_some() {
            self.geometry().await?;
        } else {
            self.publish(Event::Frame(Frame {
                size,
                can_resize: self.can_resize,
                patches: Vec::new(),
            }))
            .await?;
        }
        Ok(apple || old != size)
    }
    async fn pixel_rectangle<R: AsyncRead + Unpin>(
        &mut self,
        msg: &mut Message<'_, R>,
        rect: Rect,
        encoding: i32,
        batch: &mut PatchBatch,
    ) -> Result<(), Error> {
        let count = rect.validate(self.size)?;
        let encoded = msg
            .pixels(self.viewer.pixel_format, count, encoding)
            .await?;
        let mut surface = self.surface.take().ok_or(Error::Worker)?;
        let (surface, patch) = tokio::task::spawn_blocking(move || {
            let patch = surface.decode(rect, encoded)?;
            Ok::<_, Error>((surface, patch))
        })
        .await
        .map_err(|_| Error::Worker)??;
        self.surface = Some(surface);
        // Keep compressed dictionaries in sync without publishing Standard
        // pixels when the Mac has declined the High Performance stream.
        if self.media.as_ref().is_some_and(Media::waiting_for_media) {
            return Ok(());
        }
        if let Some(patch) = patch {
            if batch.bytes + patch.pixels.len() > MAX_BATCH_BYTES {
                self.flush(batch).await?;
            }
            batch.bytes += patch.pixels.len();
            batch.patches.push(patch);
            if batch.bytes >= MAX_BATCH_BYTES || batch.patches.len() >= MAX_BATCH_PATCHES {
                self.flush(batch).await?;
            }
        }
        Ok(())
    }
    async fn flush(&self, batch: &mut PatchBatch) -> Result<(), Error> {
        if !batch.patches.is_empty() {
            let patches = std::mem::take(&mut batch.patches);
            batch.bytes = 0;
            self.publish(Event::Frame(Frame {
                size: self.size,
                patches,
                can_resize: self.can_resize,
            }))
            .await?;
        }
        Ok(())
    }
    async fn request_next(&mut self, pipelined: bool, layout_changed: bool) -> Result<(), Error> {
        let media = self.media.is_some();
        if media || (self.viewer.auto_updates && self.covered()) {
            if self.subscription != Some(self.size) || (!media && layout_changed) {
                self.send(WriteCommand::Subscribe(self.size)).await?;
                self.subscription = Some(self.size);
                if let Some(mut records) = self.pasteboard.as_mut().and_then(Pasteboard::start) {
                    if !media {
                        // Standard setup omits the viewer description that status records need.
                        records.insert(0, crate::media::viewer_info().to_vec());
                    }
                    self.send(WriteCommand::Pasteboard(records)).await?;
                }
            }
        } else if layout_changed || !pipelined {
            self.subscription = None;
            self.send(WriteCommand::Request {
                size: self.size,
                // A standard RFB server can answer the full refresh with a second
                // layout announcement and defer its dirty pixels to the next request.
                incremental: !layout_changed && (!self.viewer.apple || self.covered()),
            })
            .await?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn status(mut data: &[u8]) -> Result<u16, Error> {
        let (_visible, visibility) = tokio::sync::watch::channel(true);
        let mut deadline = MessageDeadline::new(Duration::from_secs(1), visibility);
        Message {
            reader: &mut data,
            budget: deadline.budget(),
        }
        .apple_status()
        .await
    }

    #[tokio::test]
    async fn status_requires_complete_version_one_framing() -> Result<(), Error> {
        let body = [0, 0, 4, 0, 1, 0, 4];
        for len in 0..body.len() {
            assert!(matches!(status(&body[..len]).await, Err(Error::Network(_))));
        }
        assert!(matches!(
            status(&[0, 0, 5, 0, 1, 0, 4, 0]).await,
            Err(Error::InvalidMessage)
        ));
        assert!(matches!(
            status(&[0, 0, 4, 0, 2, 0, 4]).await,
            Err(Error::Unsupported)
        ));
        assert_eq!(status(&body).await?, 4);
        Ok(())
    }

    #[tokio::test]
    async fn a_drag_on_the_mac_keeps_the_session_open() -> Result<(), Error> {
        let drag = |compressed: usize| {
            let mut message = vec![32, 0, 0, 0, 0, 0, 0, 1];
            message.extend(20_000_u32.to_be_bytes());
            message.extend((compressed as u32).to_be_bytes());
            message.resize(message.len() + compressed, 0xa5);
            message
        };
        // The Mac reports the dragged item, then an empty one after the drop.
        let mut wire = drag(70_000);
        wire.extend(drag(0));
        wire.push(server::BELL);
        for (apple, bells) in [(true, 1), (false, 0)] {
            let (_visible, visibility) = tokio::sync::watch::channel(true);
            let (commands, _written) = mpsc::channel(8);
            let (events, mut published) = mpsc::channel(8);
            let size = Size {
                width: 2,
                height: 1,
            };
            let viewer = Viewer {
                visibility,
                pixel_format: PixelFormat::Rgb888,
                apple,
                media_peer: None,
                virtual_display: false,
                auto_updates: true,
                pasteboard: false,
                finishing: tokio_util::sync::CancellationToken::new(),
            };
            let timeout = Duration::from_secs(5);
            let result = read_loop(&wire[..], size, commands, &events, timeout, &viewer).await;
            match result {
                Err(Error::Network(_)) => assert!(apple),
                Err(Error::Unsupported) => assert!(!apple, "the drag ended the session"),
                other => panic!("unexpected end: {other:?}"),
            }
            assert_eq!(published.len(), bells);
            if apple {
                assert!(matches!(published.try_recv(), Ok(Event::Bell)));
            }
        }
        Ok(())
    }
}
