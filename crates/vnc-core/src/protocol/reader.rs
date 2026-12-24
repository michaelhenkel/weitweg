//! One consumer owns the RFB read stream and its per-connection framebuffer.
use super::{
    MessageDeadline, Viewer, WriteCommand,
    deadline::PeerBudget,
    encoding::Encoding,
    message::{ArchiveHeader, DropFolderHeader, FileCopyHeader, ServerMessage, Status},
};
use crate::{
    coverage::Coverage,
    decode::{Decoder, Encoded},
    error::Error,
    files::{self, Downloads},
    media::{Media, MediaRequest},
    model::{
        DisplaySource, Event, Frame, MAX_COMPRESSED_BYTES, MAX_TEXT_BYTES, MacDisplay, Patch, Rect,
        Size,
    },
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
        displays: Vec::new(),
        selected: None,
        pasteboard: viewer.pasteboard.then(Pasteboard::default),
        downloads: viewer.files.clone().map(Downloads::new),
    };
    loop {
        // An idle desktop can remain silent indefinitely. Only a complete first
        // byte starts a message, after which a single budget spans all its reads.
        let kind = if let Some(media) = updates.media.as_mut() {
            tokio::select! {
                kind=reader.read_u8()=>kind?,
                request=media.next_request()=> {
                    match request? {
                        MediaRequest::Send(data) => updates.send(WriteCommand::Media(data)).await?,
                        MediaRequest::StopHdr => updates.publish(Event::HdrUnsustained).await?,
                    }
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
        match ServerMessage::from_id(kind).ok_or(Error::Unsupported)? {
            ServerMessage::FramebufferUpdate => updates.framebuffer_update(&mut message).await?,
            ServerMessage::Bell => updates.publish(Event::Bell).await?,
            ServerMessage::Status if viewer.apple => {
                let status = message.apple_status().await?;
                if status == Status::EndedAtMac {
                    return Err(Error::EndedAtMac);
                }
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
            ServerMessage::Pasteboard if viewer.pasteboard => {
                updates.receive_pasteboard(&mut message).await?;
            }
            ServerMessage::Drag if viewer.apple => updates.receive_drag(&mut message).await?,
            ServerMessage::DropFolder if viewer.files.is_some() => {
                let (id, folder) = message.drop_folder().await?;
                updates.publish(Event::FilesDropped { id, folder }).await?;
            }
            ServerMessage::FileCopy if viewer.files.is_some() => {
                let payload = message.file_copy().await?;
                updates.receive_file(payload).await?;
            }
            ServerMessage::CutText => {
                updates
                    .publish(Event::Clipboard(message.clipboard().await?))
                    .await?
            }
            ServerMessage::Status
            | ServerMessage::DropFolder
            | ServerMessage::Pasteboard
            | ServerMessage::Drag
            | ServerMessage::FileCopy => {
                return Err(Error::Unsupported);
            }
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
    async fn encoding(&mut self) -> Result<Encoding, Error> {
        let id = self.budget.read(self.reader.read_i32()).await?;
        Encoding::from_id(id).ok_or(Error::Unsupported)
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
    /// The desktop size and one 28-byte record for each display. The rectangle
    /// repeats the size, and only a Mac without the newer layout sends this.
    async fn skip_legacy_layout(&mut self) -> Result<(), Error> {
        const RECORD_BYTES: usize = 28;
        let header = self.bytes(10).await?;
        let count = u16::from_be_bytes([header[8], header[9]]);
        if count > MAX_SCREENS.into() {
            return Err(Error::Limit);
        }
        self.bytes(usize::from(count) * RECORD_BYTES).await?;
        Ok(())
    }
    // MiscStatus is a server message, not a framebuffer rectangle.
    async fn apple_status(&mut self) -> Result<Status, Error> {
        self.byte().await?;
        if self.u16().await? != Status::PAYLOAD_BYTES {
            return Err(Error::InvalidMessage);
        }
        if self.u16().await? != Status::VERSION {
            return Err(Error::Unsupported);
        }
        self.u16().await.map(Status::from_code)
    }
    async fn clipboard(&mut self) -> Result<String, Error> {
        self.skip_padding().await?;
        let len = self.u32().await? as usize;
        if len > MAX_TEXT_BYTES {
            return Err(Error::Limit);
        }
        Ok(self.bytes(len).await?.into_iter().map(char::from).collect())
    }
    async fn drop_folder(&mut self) -> Result<(u32, String), Error> {
        let mut header = [0; DropFolderHeader::BYTES];
        self.budget
            .read(self.reader.read_exact(&mut header))
            .await?;
        let header = DropFolderHeader::parse(&header);
        if header.path_bytes > DropFolderHeader::MAX_PATH_BYTES {
            return Err(Error::Limit);
        }
        let path = self.bytes(header.path_bytes as usize).await?;
        let path = String::from_utf8_lossy(&path);
        Ok((header.id, path.trim_end_matches('\0').to_owned()))
    }
    async fn file_copy(&mut self) -> Result<Vec<u8>, Error> {
        let mut header = [0; FileCopyHeader::BYTES];
        self.budget
            .read(self.reader.read_exact(&mut header))
            .await?;
        let header = FileCopyHeader::parse(&header);
        if header.payload_bytes > FileCopyHeader::MAX_PAYLOAD_BYTES {
            return Err(Error::Limit);
        }
        self.bytes(header.payload_bytes as usize).await
    }
    async fn archive_header(&mut self) -> Result<ArchiveHeader, Error> {
        let mut header = [0; ArchiveHeader::BYTES];
        self.budget
            .read(self.reader.read_exact(&mut header))
            .await?;
        Ok(ArchiveHeader::parse(&header))
    }
    /// Reads a packed archive in parts. Contents that are too large to keep
    /// are read as well, because the next message starts after them.
    async fn archive(&mut self, header: &ArchiveHeader, keep: bool) -> Result<Vec<u8>, Error> {
        let mut body = Vec::new();
        let mut part = vec![0; 32 * 1024];
        let mut remaining = header.compressed_bytes as usize;
        while remaining > 0 {
            let count = remaining.min(part.len());
            self.budget
                .read(self.reader.read_exact(&mut part[..count]))
                .await?;
            self.budget.renew();
            if keep {
                body.extend_from_slice(&part[..count]);
            }
            remaining -= count;
        }
        Ok(body)
    }
    async fn pasteboard(&mut self) -> Result<(pasteboard::Reply, Vec<u8>), Error> {
        let reply = pasteboard::Reply(self.archive_header().await?);
        let body = self.archive(&reply.0, pasteboard::fits(&reply.0)).await?;
        Ok((reply, body))
    }
    async fn pixels(
        &mut self,
        format: PixelFormat,
        count: usize,
        encoding: Encoding,
    ) -> Result<Encoded, Error> {
        match encoding {
            Encoding::Raw => Ok(Encoded::Raw(
                self.bytes(count * format.bytes_per_pixel()).await?,
            )),
            Encoding::CopyRect => Ok(Encoded::Copy {
                x: self.u16().await?,
                y: self.u16().await?,
            }),
            Encoding::Zlib | Encoding::Zrle => {
                let len = self.u32().await? as usize;
                if len > MAX_COMPRESSED_BYTES {
                    return Err(Error::Limit);
                }
                let bytes = self.bytes(len).await?;
                Ok(if encoding == Encoding::Zlib {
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
    displays: Vec<MacDisplay>,
    /// The display this viewer asked the Mac for.
    selected: Option<u32>,
    commands: mpsc::Sender<WriteCommand>,
    events: &'a mpsc::Sender<Event>,
    viewer: &'a Viewer,
    media: Option<Media>,
    surface: Option<Surface>,
    pasteboard: Option<Pasteboard>,
    downloads: Option<Downloads>,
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
    async fn receive_drag<R: AsyncRead + Unpin>(
        &mut self,
        msg: &mut Message<'_, R>,
    ) -> Result<(), Error> {
        let header = msg.archive_header().await?;
        let offered = self.downloads.is_some() && pasteboard::fits(&header);
        let body = msg.archive(&header, offered).await?;
        if self.downloads.is_none() {
            return Ok(());
        }
        let paths = tokio::task::spawn_blocking(move || files::dragged_paths(&header, &body))
            .await
            .map_err(|_| Error::Worker)?;
        self.publish(Event::DraggedFiles(paths)).await
    }
    async fn receive_file(&mut self, payload: Vec<u8>) -> Result<(), Error> {
        if let Some(files) = &self.viewer.files
            && let Some(downloads) = &mut self.downloads
            && let Some(event) = files::receive(files, downloads, payload).await?
        {
            self.publish(event).await?;
        }
        Ok(())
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
            if encoding == Encoding::LastRect {
                break;
            }
            if self.viewer.finishing.is_cancelled()
                && matches!(encoding, Encoding::StreamKey | Encoding::MediaAnswer)
            {
                return Err(Error::Closed);
            }
            if self.media_rectangle(msg, encoding).await? {
                continue;
            }
            match encoding {
                Encoding::DisplayInfo if self.viewer.apple => {
                    let displays = crate::apple_display::displays(&msg.apple_record().await?)?;
                    if let Some(size) = self.shown_size(displays).await? {
                        if size != self.size {
                            layout_changed |= self.install_layout(size, None, &mut batch).await?;
                        } else if self.media.is_some() {
                            // A density change can keep the same pixel dimensions.
                            self.geometry().await?;
                        }
                    }
                }
                Encoding::DesktopSize
                | Encoding::ExtendedDesktopSize
                | Encoding::LegacyDisplayInfo => {
                    if encoding == Encoding::LegacyDisplayInfo {
                        msg.skip_legacy_layout().await?;
                    }
                    let size = Size {
                        width: rect.width,
                        height: rect.height,
                    };
                    size.pixel_count()?;
                    let screen = if encoding == Encoding::ExtendedDesktopSize {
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
        encoding: Encoding,
    ) -> Result<bool, Error> {
        let Some(media) = &mut self.media else {
            return Ok(false);
        };
        if encoding == Encoding::MediaAnswer {
            return Ok(true);
        }
        if encoding != Encoding::MediaNegotiation && !Encoding::NOTICES.contains(&encoding) {
            return Ok(false);
        }
        let body = msg.apple_record().await?;
        media.set_resize_capability(self.can_resize);
        if encoding == Encoding::MediaNegotiation
            && let Some(response) = media.negotiate(&body, self.size, self.events).await?
        {
            self.send(WriteCommand::Media(response)).await?;
        }
        Ok(true)
    }
    /// The size of the desktop that follows this layout, if the layout tells.
    async fn shown_size(&mut self, displays: Vec<MacDisplay>) -> Result<Option<Size>, Error> {
        if displays != self.displays {
            self.displays.clone_from(&displays);
            self.publish(Event::Displays(displays.clone())).await?;
        }
        let wanted = match self.viewer.display {
            _ if displays.is_empty() => return Ok(None),
            DisplaySource::All | DisplaySource::Virtual => {
                return crate::apple_display::extent(&displays).map(Some);
            }
            DisplaySource::Main => None,
            DisplaySource::Display(place) => Some(place).filter(|_| self.media.is_none()),
        };
        // Someone may have moved the display since it was chosen.
        let same_size = |place: Rect, bounds: Rect| {
            (place.width, place.height) == (bounds.width, bounds.height)
        };
        let Some(shown) = displays
            .iter()
            .find(|display| Some(display.bounds) == wanted)
            .or_else(|| {
                displays.iter().find(|display| {
                    !display.is_main && wanted.is_some_and(|place| same_size(place, display.bounds))
                })
            })
            .or_else(|| displays.iter().find(|display| display.is_main))
            .or(displays.first())
        else {
            return Ok(None);
        };
        let size = Size {
            width: shown.bounds.width,
            height: shown.bounds.height,
        };
        if displays.len() > 1 && self.selected != Some(shown.id) {
            self.send(WriteCommand::SelectDisplay(shown.id)).await?;
            self.selected = Some(shown.id);
            // High Performance shows the main display in any case and takes only
            // the pointer from this. Other updates keep the old layout until the
            // Mac answers with the next one.
            return Ok(self.media.is_some().then_some(size));
        }
        Ok(Some(size))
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
        encoding: Encoding,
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
                        records.insert(0, crate::media::ViewerInfo.encode());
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

    async fn status(mut data: &[u8]) -> Result<Status, Error> {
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
        assert_eq!(status(&body).await?, Status::Alive);
        Ok(())
    }

    async fn read(wire: &[u8], apple: bool) -> (Option<Error>, Vec<Event>) {
        let (error, events, _) = read_from(wire, apple, DisplaySource::Virtual).await;
        (error, events)
    }

    /// Reads messages from a server and returns the end, the published events
    /// and the displays that this viewer selected.
    async fn read_from(
        wire: &[u8],
        apple: bool,
        display: DisplaySource,
    ) -> (Option<Error>, Vec<Event>, Vec<u32>) {
        let (_visible, visibility) = tokio::sync::watch::channel(true);
        let (commands, mut written) = mpsc::channel(32);
        let (events, mut published) = mpsc::channel(32);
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
            display,
            auto_updates: true,
            pasteboard: false,
            files: None,
            finishing: tokio_util::sync::CancellationToken::new(),
        };
        let timeout = Duration::from_secs(5);
        let result = read_loop(wire, size, commands, &events, timeout, &viewer).await;
        let mut received = Vec::new();
        while let Ok(event) = published.try_recv() {
            received.push(event);
        }
        let mut selected = Vec::new();
        while let Ok(command) = written.try_recv() {
            if let WriteCommand::SelectDisplay(id) = command {
                selected.push(id);
            }
        }
        (result.err(), received, selected)
    }

    /// An update with the layout of two displays, the main one on the right.
    fn two_displays() -> Vec<u8> {
        let mut wire = vec![0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0];
        wire.extend(Encoding::DisplayInfo.id().to_be_bytes());
        wire.extend(132_u16.to_be_bytes());
        wire.extend([0, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]);
        for (id, [top, left, bottom, right], main) in [(5, [0, 4, 3, 10], 1), (6, [0, 0, 2, 4], 0)]
        {
            wire.extend([0; 16]);
            wire.extend(u32::to_be_bytes(id));
            for edge in [top, left, bottom, right, top, left, bottom, right] {
                wire.extend(u16::to_be_bytes(edge));
            }
            wire.extend(u32::to_be_bytes(main));
            wire.extend([0; 16]);
        }
        wire
    }

    #[tokio::test]
    async fn a_chosen_display_takes_effect_with_the_answer_of_the_mac() {
        // The Mac lists its displays, then answers the selection.
        let wire = [two_displays(), two_displays()].concat();
        let place = |x, y, width, height| {
            DisplaySource::Display(Rect {
                x,
                y,
                width,
                height,
            })
        };
        for (source, answered, selection) in [
            (place(0, 0, 4, 2), (4, 2), vec![6]),
            // It has moved since, or it is gone.
            (place(9, 9, 4, 2), (4, 2), vec![6]),
            (place(0, 0, 8, 8), (6, 3), vec![5]),
            (DisplaySource::Main, (6, 3), vec![5]),
        ] {
            let first = read_from(&wire[..wire.len() / 2], true, source).await;
            assert!(matches!(&first.1[..], [Event::Displays(list)] if list.len() == 2));
            let (_, events, selected) = read_from(&wire, true, source).await;
            assert_eq!(selected, selection);
            assert!(matches!(
                &events[..],
                [Event::Displays(_), Event::Frame(frame)]
                    if (frame.size.width, frame.size.height) == answered && !frame.can_resize
            ));
        }
        for source in [DisplaySource::All, DisplaySource::Virtual] {
            let (_, events, selected) = read_from(&two_displays(), true, source).await;
            assert!(selected.is_empty());
            assert!(matches!(
                &events[..],
                [Event::Displays(_), Event::Frame(frame)]
                    if (frame.size.width, frame.size.height) == (10, 3)
            ));
        }
    }

    #[tokio::test]
    async fn an_older_layout_changes_the_size_and_keeps_the_stream_aligned() {
        let mut wire = vec![0, 0, 0, 1, 0, 0, 0, 0, 0, 6, 0, 4];
        wire.extend(Encoding::LegacyDisplayInfo.id().to_be_bytes());
        wire.extend([0, 6, 0, 4, 0, 6, 0, 4, 0, 2]);
        wire.extend([0xa5; 56]);
        wire.push(ServerMessage::Bell as u8);
        let (_, events) = read(&wire, true).await;
        assert!(matches!(
            &events[..],
            [Event::Frame(frame), Event::Bell]
                if (frame.size.width, frame.size.height) == (6, 4)
        ));
    }

    #[tokio::test]
    async fn a_drag_on_the_mac_keeps_the_session_open() {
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
        wire.push(ServerMessage::Bell as u8);
        let (end, events) = read(&wire, true).await;
        assert!(matches!(end, Some(Error::Network(_))), "{end:?}");
        assert!(matches!(events[..], [Event::Bell]));
        let (end, events) = read(&wire, false).await;
        assert!(matches!(end, Some(Error::Unsupported)));
        assert!(events.is_empty());
    }

    #[tokio::test]
    async fn ending_the_session_at_the_mac_is_final() {
        // Display power, then the end of the session.
        let wire = [20, 0, 0, 4, 0, 1, 0, 5, 20, 0, 0, 4, 0, 1, 0, 1, 2];
        let (end, events) = read(&wire, true).await;
        assert!(end.is_some_and(|error| matches!(error, Error::EndedAtMac) && !error.retryable()));
        assert!(events.is_empty());
    }
}
