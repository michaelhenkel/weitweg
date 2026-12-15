use std::{collections::BTreeSet, time::Duration};

use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
    sync::{mpsc, watch},
};

use crate::{
    decode::{Decoder, Encoded},
    error::Error,
    model::{Command, Event, Frame, MAX_COMPRESSED_BYTES, MAX_TEXT_BYTES, Patch, Rect, Size},
    pixel::PixelFormat,
};

pub(crate) const PIXEL_ENCODINGS: [i32; 4] = [16, 6, 1, 0];

pub(crate) fn set_encodings(encodings: &[i32]) -> Result<Vec<u8>, Error> {
    let count = u16::try_from(encodings.len()).map_err(|_| Error::Limit)?;
    let mut message = Vec::with_capacity(4 + encodings.len() * 4);
    message.extend_from_slice(&[2, 0]);
    message.extend_from_slice(&count.to_be_bytes());
    for encoding in encodings {
        message.extend_from_slice(&encoding.to_be_bytes());
    }
    Ok(message)
}

/// Negotiated desktop features and completion of a native display release.
pub(crate) struct Viewer {
    pub visibility: tokio::sync::watch::Receiver<bool>,
    pub pixel_format: PixelFormat,
    pub apple: bool,
    pub media_peer: Option<std::net::SocketAddr>,
    pub virtual_display: bool,
    pub auto_updates: bool,
    pub finishing: tokio_util::sync::CancellationToken,
}

/// An authenticated message can span suspension. Keep its parser or writer
/// alive and give the peer a fresh I/O deadline when the viewer returns.
pub(crate) struct MessageDeadline {
    duration: Duration,
    visibility: watch::Receiver<bool>,
}

impl MessageDeadline {
    pub(crate) fn new(duration: Duration, visibility: watch::Receiver<bool>) -> Self {
        Self {
            duration,
            visibility,
        }
    }

    async fn run<T>(
        &mut self,
        operation: impl Future<Output = Result<T, Error>>,
    ) -> Result<T, Error> {
        self.budget().run(operation).await
    }

    fn budget(&mut self) -> PeerBudget<'_> {
        PeerBudget {
            remaining: self.duration,
            deadline: self,
        }
    }
}

/// Only time spent awaiting peer I/O is charged to the current message.
struct PeerBudget<'a> {
    remaining: Duration,
    deadline: &'a mut MessageDeadline,
}

impl PeerBudget<'_> {
    async fn read<T>(
        &mut self,
        operation: impl Future<Output = std::io::Result<T>>,
    ) -> Result<T, Error> {
        self.run(async { Ok(operation.await?) }).await
    }

    async fn run<T>(
        &mut self,
        operation: impl Future<Output = Result<T, Error>>,
    ) -> Result<T, Error> {
        tokio::pin!(operation);
        loop {
            let visibility = &mut self.deadline.visibility;
            let observed = visibility.has_changed();
            if matches!(observed, Ok(true)) {
                self.remaining = self.deadline.duration;
            }
            let visible = *visibility.borrow_and_update();
            if !visible && observed.is_err() {
                return Err(Error::Closed);
            }
            let start = tokio::time::Instant::now();
            tokio::select! {
                biased;
                result = &mut operation => {
                    if visible { self.remaining = self.remaining.saturating_sub(start.elapsed()); }
                    return result;
                }
                changed = visibility.changed(), if observed.is_ok() => {
                    if changed.is_err() && !visible { return Err(Error::Closed); }
                    self.remaining = self.deadline.duration;
                }
                () = tokio::time::sleep(self.remaining), if visible => return Err(Error::Timeout),
            }
        }
    }
}

pub(crate) enum WriteCommand {
    Input(Command),
    Close(tokio::sync::oneshot::Sender<()>),
    Media(zeroize::Zeroizing<Vec<u8>>),
    Subscribe(Size),
    Request {
        size: Size,
        incremental: bool,
    },
    Layout {
        size: Size,
        screen: Option<(u32, u32)>,
    },
}

pub(crate) async fn read_server_init<S: AsyncRead + Unpin>(
    stream: &mut S,
) -> Result<(Size, Vec<u8>), Error> {
    let size = Size {
        width: stream.read_u16().await?,
        height: stream.read_u16().await?,
    };
    size.pixel_count()?;
    let mut format = [0; 16];
    stream.read_exact(&mut format).await?;
    let name_length = stream.read_u32().await? as usize;
    if name_length > 4096 {
        return Err(Error::Limit);
    }
    let mut name = vec![0; name_length];
    stream.read_exact(&mut name).await?;
    Ok((size, name))
}

pub(crate) async fn initialize_media<S: AsyncWrite + Unpin>(
    stream: &mut S,
    size: Size,
    requested: Option<Size>,
) -> Result<Size, Error> {
    stream
        .write_all(&set_encodings(&[
            1010, 16, 6, 1, 0, -223, -224, 1105, 1107, 1109, 1110,
        ])?)
        .await?;
    if let Some(mode) = requested {
        stream
            .write_all(&crate::apple_display::configuration(mode)?)
            .await?;
    }
    stream.write_all(&crate::media::viewer_info()).await?;
    request(stream, size, false).await?;
    stream.flush().await?;
    Ok(size)
}

pub(crate) async fn initialize<S: AsyncRead + AsyncWrite + Unpin>(
    stream: &mut S,
    initial_size: Option<Size>,
    virtual_display: bool,
    pixel_format: PixelFormat,
) -> Result<Size, Error> {
    let size = match initial_size {
        Some(size) => size,
        None => read_server_init(stream).await?.0,
    };
    stream.write_all(&pixel_format.set_format()).await?;
    let mut encodings = PIXEL_ENCODINGS.to_vec();
    encodings.extend([-223, -224, -308]);
    if virtual_display {
        encodings.push(crate::apple_display::DISPLAY_INFO);
    }
    stream.write_all(&set_encodings(&encodings)?).await?;
    request(stream, size, false).await?;
    stream.flush().await?;
    Ok(size)
}

async fn request<W: AsyncWrite + Unpin>(
    writer: &mut W,
    size: Size,
    incremental: bool,
) -> Result<(), Error> {
    let mut data = vec![3, u8::from(incremental), 0, 0, 0, 0];
    data.extend_from_slice(&size.width.to_be_bytes());
    data.extend_from_slice(&size.height.to_be_bytes());
    writer.write_all(&data).await?;
    Ok(())
}

#[derive(Default, PartialEq)]
enum PointerControl {
    #[default]
    Shared,
    Drag,
    Motion,
}

#[derive(Default)]
struct HeldInput {
    keys: BTreeSet<u32>,
    pointer: (u16, u16),
    buttons: u8,
    control: PointerControl,
}

impl HeldInput {
    async fn release<W: AsyncWrite + Unpin>(
        &mut self,
        writer: &mut W,
        apple: Option<&mut crate::apple::InputCipher>,
    ) -> Result<(), Error> {
        for key in &self.keys {
            write_key(writer, *key, false, apple.as_deref()).await?;
        }
        write_pointer(writer, self.pointer, 0, apple).await?;
        if self.control != PointerControl::Shared {
            writer.write_all(crate::apple::RELEASE_CONTROL).await?;
        }
        self.keys.clear();
        self.buttons = 0;
        self.control = PointerControl::Shared;
        Ok(())
    }
}

pub(crate) async fn write_loop<W: AsyncWrite + Unpin>(
    mut writer: W,
    commands: &mut mpsc::Receiver<WriteCommand>,
    mut size: Size,
    mut deadline: MessageDeadline,
    apple: Option<crate::apple::AppleSession>,
    finishing: &tokio_util::sync::CancellationToken,
    input: &crate::input::InputQueue,
) -> Result<(), Error> {
    let mut virtual_display_created = false;
    let capabilities = apple
        .as_ref()
        .map(|session| session.capabilities)
        .unwrap_or_default();
    let mut apple_input = apple.map(|session| session.input);
    let high_performance = capabilities.media_peer.is_some();
    let mut first_click = true;
    let mut screen = None;
    let mut held = HeldInput::default();
    let mut scroll_remainder = (0_i32, 0_i32);
    let mut subscribed = false;
    let mut renewal = tokio::time::interval(Duration::from_secs(10));
    renewal.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        let command = tokio::select! {
            biased;
            command = commands.recv() => match command {
                Some(command) => command,
                None => return Ok(()),
            },
            local = input.next() => WriteCommand::Input(local?),
            _ = renewal.tick(), if subscribed => WriteCommand::Subscribe(size),
        };
        deadline
            .run(async {
                match command {
                    WriteCommand::Subscribe(extent) => {
                        // Apple command 9 registers the entire current desktop for
                        // change-driven delivery. Zero selects adaptive pacing.
                        let mut message = [0; 16];
                        message[0] = 9;
                        message[3] = 1;
                        if high_performance {
                            // Native HEVC can cover a 60 Hz desktop at this interval.
                            message[7] = 16;
                        }
                        message[12..14].copy_from_slice(&extent.width.to_be_bytes());
                        message[14..16].copy_from_slice(&extent.height.to_be_bytes());
                        writer.write_all(&message).await?;
                        subscribed = true;
                        renewal.reset();
                    }
                    WriteCommand::Close(done) => {
                        held.release(&mut writer, apple_input.as_mut()).await?;
                        writer.flush().await?;
                        finishing.cancel();
                        let _ = done.send(());
                    }
                    WriteCommand::Media(data) => writer.write_all(&data).await?,
                    WriteCommand::Request {
                        size: updated,
                        incremental,
                    } => {
                        size = updated;
                        request(&mut writer, size, incremental).await?;
                    }
                    WriteCommand::Layout {
                        size: updated,
                        screen: updated_screen,
                    } => {
                        size = updated;
                        screen = updated_screen;
                        scroll_remainder = (0, 0);
                        first_click = true;
                    }
                    WriteCommand::Input(command) => match command {
                        Command::Scroll {
                            x,
                            y,
                            delta_x,
                            delta_y,
                            phase,
                        } => {
                            held.pointer = (x.min(size.width - 1), y.min(size.height - 1));
                            if let Some(message) =
                                capabilities.scroll(held.pointer, (delta_x, delta_y), phase)
                            {
                                writer.write_all(&message).await?;
                            } else {
                                scroll_remainder.0 =
                                    (scroll_remainder.0 + i32::from(delta_x)).clamp(-128, 128);
                                scroll_remainder.1 =
                                    (scroll_remainder.1 + i32::from(delta_y)).clamp(-128, 128);
                                for (remainder, positive, negative) in [
                                    (&mut scroll_remainder.0, 32, 64),
                                    (&mut scroll_remainder.1, 8, 16),
                                ] {
                                    while remainder.abs() >= 16 {
                                        let button =
                                            if *remainder > 0 { positive } else { negative };
                                        write_pointer(&mut writer, held.pointer, button, None)
                                            .await?;
                                        write_pointer(&mut writer, held.pointer, 0, None).await?;
                                        *remainder -= remainder.signum() * 16;
                                    }
                                }
                            }
                            if matches!(
                                phase,
                                crate::model::ScrollPhase::Ended
                                    | crate::model::ScrollPhase::Cancelled
                            ) {
                                scroll_remainder = (0, 0);
                            }
                        }
                        Command::Click { x, y, button } => {
                            held.pointer = (x.min(size.width - 1), y.min(size.height - 1));
                            // macOS suppresses shared pointer input briefly when capture starts
                            // or a display changes. Scope native control to this single click.
                            let claim = first_click && capabilities.absolute_control;
                            let mut click = Vec::with_capacity(62);
                            if claim {
                                click.extend_from_slice(crate::apple::CLAIM_CONTROL);
                            }
                            for buttons in [0, button.mask(), 0] {
                                write_pointer(
                                    &mut click,
                                    held.pointer,
                                    buttons,
                                    apple_input.as_mut(),
                                )
                                .await?;
                            }
                            if claim {
                                click.extend_from_slice(crate::apple::RELEASE_CONTROL);
                            }
                            writer.write_all(&click).await?;
                            if held.control != PointerControl::Shared {
                                writer.write_all(crate::apple::RELEASE_CONTROL).await?;
                                held.control = PointerControl::Shared;
                            }
                            held.buttons = 0;
                            first_click = false;
                        }
                        Command::PointerControl { active } => {
                            if capabilities.absolute_control {
                                if active && held.control == PointerControl::Shared {
                                    writer.write_all(crate::apple::CLAIM_CONTROL).await?;
                                    held.control = PointerControl::Motion;
                                } else if !active && held.control == PointerControl::Motion {
                                    writer.write_all(crate::apple::RELEASE_CONTROL).await?;
                                    held.control = PointerControl::Shared;
                                }
                            }
                        }
                        Command::Pointer { x, y, buttons } => {
                            let buttons = buttons.mask();
                            held.pointer = (x.min(size.width - 1), y.min(size.height - 1));
                            if held.buttons == 0
                                && buttons != 0
                                && let Some(apple) = apple_input.as_mut()
                            {
                                // Position the Mac cursor before sending a down edge. macOS
                                // otherwise starts a window drag at its previous cursor position.
                                if first_click && capabilities.absolute_control {
                                    writer.write_all(crate::apple::CLAIM_CONTROL).await?;
                                    held.control = PointerControl::Drag;
                                }
                                write_pointer(&mut writer, held.pointer, 0, Some(apple)).await?;
                                first_click = false;
                            }
                            write_pointer(&mut writer, held.pointer, buttons, apple_input.as_mut())
                                .await?;
                            held.buttons = buttons;
                            if buttons == 0 && held.control == PointerControl::Drag {
                                writer.write_all(crate::apple::RELEASE_CONTROL).await?;
                                held.control = PointerControl::Shared;
                            }
                        }
                        Command::Key { keysym, pressed } => {
                            if pressed {
                                debug_assert!(held.keys.len() < 256 || held.keys.contains(&keysym));
                                held.keys.insert(keysym);
                            } else {
                                held.keys.remove(&keysym);
                            }
                            write_key(&mut writer, keysym, pressed, apple_input.as_ref()).await?;
                        }
                        Command::Finish => {
                            if !held.keys.is_empty()
                                || held.buttons != 0
                                || held.control != PointerControl::Shared
                            {
                                held.release(&mut writer, apple_input.as_mut()).await?;
                            }
                            finishing.cancel();
                            if virtual_display_created && !high_performance {
                                writer
                                    .write_all(&crate::apple_display::release_request()?)
                                    .await?;
                            }
                        }
                        Command::ReleaseInput => {
                            held.release(&mut writer, apple_input.as_mut()).await?;
                        }
                        Command::InsertText(text) => {
                            // One command per UIKit insertion preserves complete press/release pairs.
                            let mut encoded = Vec::with_capacity(4096);
                            for scalar in text.chars() {
                                let Some(key) = text_keysym(scalar) else {
                                    continue;
                                };
                                write_key(&mut encoded, key, true, apple_input.as_ref()).await?;
                                write_key(&mut encoded, key, false, apple_input.as_ref()).await?;
                                if encoded.len() >= 4096 {
                                    writer.write_all(&encoded).await?;
                                    encoded.clear();
                                }
                            }
                            writer.write_all(&encoded).await?;
                        }
                        Command::Clipboard(text) => {
                            if text.len() > MAX_TEXT_BYTES {
                                return Err(Error::Limit);
                            }
                            let bytes = text
                                .chars()
                                .map(|c| u8::try_from(u32::from(c)).map_err(|_| Error::Unsupported))
                                .collect::<Result<Vec<_>, _>>()?;
                            writer.write_all(&[6, 0, 0, 0]).await?;
                            writer.write_u32(bytes.len() as u32).await?;
                            writer.write_all(&bytes).await?;
                        }
                        Command::ResizeRetina { logical_size } => {
                            if capabilities.virtual_display {
                                virtual_display_created = true;
                                writer
                                    .write_all(&crate::apple_display::retina_configuration(
                                        logical_size,
                                    )?)
                                    .await?;
                            }
                        }
                        Command::Resize(requested) => {
                            requested.pixel_count()?;
                            if capabilities.virtual_display {
                                virtual_display_created = true;
                                writer
                                    .write_all(&crate::apple_display::configuration(requested)?)
                                    .await?;
                            } else if let Some((id, flags)) = screen {
                                let mut data = vec![251, 0];
                                data.extend_from_slice(&requested.width.to_be_bytes());
                                data.extend_from_slice(&requested.height.to_be_bytes());
                                data.extend_from_slice(&[1, 0]);
                                data.extend_from_slice(&id.to_be_bytes());
                                data.extend_from_slice(&[0, 0, 0, 0]);
                                data.extend_from_slice(&requested.width.to_be_bytes());
                                data.extend_from_slice(&requested.height.to_be_bytes());
                                data.extend_from_slice(&flags.to_be_bytes());
                                writer.write_all(&data).await?;
                            }
                        }
                        Command::Refresh => request(&mut writer, size, false).await?,
                    },
                }
                writer.flush().await?;
                Ok(())
            })
            .await?;
        if finishing.is_cancelled() {
            if virtual_display_created && !high_performance {
                // The concurrent reader closes the socket on the offer. Give
                // a server that does not answer a bounded shutdown deadline.
                tokio::time::sleep(Duration::from_secs(3)).await;
            }
            return Ok(());
        }
    }
}

fn text_keysym(scalar: char) -> Option<u32> {
    Some(match scalar {
        '\r' | '\n' => 0xff0d,
        '\t' => 0xff09,
        '\u{8}' => 0xff08,
        '\u{1b}' => 0xff1b,
        '\u{7f}' => 0xffff,
        c if c.is_control() => return None,
        c if u32::from(c) <= 255 => u32::from(c),
        c => 0x0100_0000 | u32::from(c),
    })
}

async fn write_key<W: AsyncWrite + Unpin>(
    writer: &mut W,
    key: u32,
    pressed: bool,
    apple: Option<&crate::apple::InputCipher>,
) -> Result<(), Error> {
    if let Some(message) = apple.and_then(|input| input.key(key, pressed)) {
        writer.write_all(&message).await?;
        return Ok(());
    }
    let mut data = vec![4, u8::from(pressed), 0, 0];
    data.extend_from_slice(&key.to_be_bytes());
    writer.write_all(&data).await?;
    Ok(())
}

async fn write_pointer<W: AsyncWrite + Unpin>(
    writer: &mut W,
    point: (u16, u16),
    buttons: u8,
    apple: Option<&mut crate::apple::InputCipher>,
) -> Result<(), Error> {
    let mut buttons = buttons;
    if let Some(apple) = apple {
        if buttons & !7 == 0
            && let Some(message) = apple.pointer(point, buttons)
        {
            writer.write_all(&message).await?;
            return Ok(());
        }
        buttons = crate::apple::InputCipher::button_mask(buttons);
    }
    let mut data = vec![5, buttons];
    data.extend_from_slice(&point.0.to_be_bytes());
    data.extend_from_slice(&point.1.to_be_bytes());
    writer.write_all(&data).await?;
    Ok(())
}

pub(crate) async fn read_loop<R: AsyncRead + Unpin>(
    reader: R,
    size: Size,
    commands: mpsc::Sender<WriteCommand>,
    events: &mpsc::Sender<Event>,
    deadline: Duration,
    viewer: &Viewer,
) -> Result<(), Error> {
    let mut reader = BufReader::with_capacity(65536, reader);
    let mut media = viewer.media_peer.map(|peer| {
        crate::media::Media::new(
            peer,
            deadline.min(Duration::from_secs(10)),
            viewer.visibility.clone(),
        )
    });
    let mut size = size;
    let pixel_format = viewer.pixel_format;
    let mut decoder = Some(
        tokio::task::spawn_blocking(move || Decoder::new(size, pixel_format))
            .await
            .map_err(|_| Error::Worker)??,
    );
    let virtual_display = viewer.virtual_display;
    let mut deadline = MessageDeadline::new(deadline, viewer.visibility.clone());
    let apple_capture = viewer.apple;
    let mut can_resize = virtual_display;
    let mut replacing_surface = false;
    let mut subscription = None;
    let mut coverage = apple_capture
        .then(|| crate::coverage::Coverage::new(size))
        .transpose()?;
    loop {
        // Waiting for the first byte has no deadline: a static desktop may be idle.
        // Once a message starts, its full read has one deadline. Cancellation of
        // the session drops the socket; this parser is never resumed mid-message.
        let kind = if let Some(media) = media.as_mut() {
            tokio::select! {
                kind = reader.read_u8() => kind?,
                request = media.next_request() => {
                    commands.send(WriteCommand::Media(request?))
                        .await.map_err(|_| Error::Closed)?;
                    continue;
                }
            }
        } else {
            reader.read_u8().await?
        };
        let mut message = deadline.budget();
        match kind {
            0 => {
                message.read(reader.read_u8()).await?;
                let rectangles = message.read(reader.read_u16()).await?;
                if rectangles > 4096 && rectangles != u16::MAX {
                    return Err(Error::Limit);
                }
                // Pipeline one incremental request while this update is
                // decoded and presented. GPU work must not add to the RTT.
                let pipelined = media.is_none() && coverage.is_none() && !viewer.auto_updates;
                let mut layout_changed = false;
                if pipelined {
                    queue_request(&commands, size, true).await?;
                }
                let mut patches = Vec::new();
                let mut patch_bytes = 0;
                for index in 0..rectangles {
                    if index >= 4096 {
                        return Err(Error::Limit);
                    }
                    let rect = Rect {
                        x: message.read(reader.read_u16()).await?,
                        y: message.read(reader.read_u16()).await?,
                        width: message.read(reader.read_u16()).await?,
                        height: message.read(reader.read_u16()).await?,
                    };
                    let encoding = message.read(reader.read_i32()).await?;
                    if media.is_some() {
                        tracing::debug!(event = "vnc_media_rectangle", encoding);
                    }
                    if viewer.finishing.is_cancelled() && matches!(encoding, 1103 | -302) {
                        return Err(Error::Closed);
                    }
                    if let Some(media) = media.as_mut() {
                        match encoding {
                            crate::media::ENCODING | 1107 | 1109 | 1110 => {
                                let mut body =
                                    vec![0; usize::from(message.read(reader.read_u16()).await?)];
                                message.read(reader.read_exact(&mut body)).await?;
                                media.set_resize_capability(can_resize);
                                if encoding == crate::media::ENCODING
                                    && let Some(message) =
                                        media.negotiate(&body, size, events).await?
                                {
                                    commands
                                        .send(WriteCommand::Media(message))
                                        .await
                                        .map_err(|_| Error::Closed)?;
                                }
                                continue;
                            }
                            -302 => continue,
                            _ => {}
                        }
                    }
                    if encoding == -224 {
                        break;
                    }
                    let display_size =
                        if encoding == crate::apple_display::DISPLAY_INFO && virtual_display {
                            let length = usize::from(message.read(reader.read_u16()).await?);
                            let mut body = vec![0; length];
                            message.read(reader.read_exact(&mut body)).await?;
                            match crate::apple_display::single_display(&body)? {
                                Some(layout) if layout != size => Some(layout),
                                Some(_) if media.is_some() => {
                                    // A new logical mode can keep the same pixel extent.
                                    events
                                        .send(Event::DesktopGeometry {
                                            size,
                                            can_resize,
                                            requested: None,
                                        })
                                        .await
                                        .map_err(|_| Error::Closed)?;
                                    continue;
                                }
                                _ => continue,
                            }
                        } else {
                            None
                        };
                    if display_size.is_some() || encoding == -223 || encoding == -308 {
                        let new_size = display_size.unwrap_or(Size {
                            width: rect.width,
                            height: rect.height,
                        });
                        new_size.pixel_count()?;
                        let mut screen = None;
                        let mut accepted = true;
                        if encoding == -308 {
                            let count = message.read(reader.read_u8()).await?;
                            let mut padding = [0; 3];
                            message.read(reader.read_exact(&mut padding)).await?;
                            if count == 0 || count > 32 {
                                return Err(Error::InvalidMessage);
                            }
                            for _ in 0..count {
                                let id = message.read(reader.read_u32()).await?;
                                let screen_rect = Rect {
                                    x: message.read(reader.read_u16()).await?,
                                    y: message.read(reader.read_u16()).await?,
                                    width: message.read(reader.read_u16()).await?,
                                    height: message.read(reader.read_u16()).await?,
                                };
                                let flags = message.read(reader.read_u32()).await?;
                                if screen_rect.validate(new_size)? == 0 {
                                    return Err(Error::InvalidMessage);
                                }
                                if count == 1 {
                                    screen = Some((id, flags));
                                }
                            }
                            accepted = rect.x != 1 || rect.y == 0;
                            if !accepted {
                                events
                                    .send(Event::ResizeRejected)
                                    .await
                                    .map_err(|_| Error::Closed)?;
                            }
                        }
                        if accepted {
                            publish_patches(events, size, &mut patches, can_resize).await?;
                            patch_bytes = 0;
                            layout_changed |= apple_capture || size != new_size;
                            replacing_surface |= size != new_size;
                            size = new_size;
                            if apple_capture || replacing_surface {
                                coverage = Some(crate::coverage::Coverage::new(size)?);
                            }
                            can_resize = virtual_display || screen.is_some();
                            let mut owned = decoder.take().ok_or(Error::Worker)?;
                            decoder = Some(
                                tokio::task::spawn_blocking(move || {
                                    owned.resize(size)?;
                                    Ok::<_, Error>(owned)
                                })
                                .await
                                .map_err(|_| Error::Worker)??,
                            );
                            commands
                                .send(WriteCommand::Layout { size, screen })
                                .await
                                .map_err(|_| Error::Closed)?;
                            let event = if media.is_some() {
                                Event::DesktopGeometry {
                                    size,
                                    can_resize,
                                    requested: None,
                                }
                            } else {
                                Event::Frame(Frame {
                                    size,
                                    patches: Vec::new(),
                                    can_resize,
                                })
                            };
                            events.send(event).await.map_err(|_| Error::Closed)?;
                        }
                        continue;
                    }
                    let count = rect.validate(size)?;
                    let encoded = match encoding {
                        0 => {
                            let mut data = vec![0; count * pixel_format.bytes_per_pixel()];
                            message.read(reader.read_exact(&mut data)).await?;
                            Encoded::Raw(data)
                        }
                        1 => Encoded::Copy {
                            x: message.read(reader.read_u16()).await?,
                            y: message.read(reader.read_u16()).await?,
                        },
                        6 | 16 => {
                            let length = message.read(reader.read_u32()).await? as usize;
                            if length > MAX_COMPRESSED_BYTES {
                                return Err(Error::Limit);
                            }
                            let mut data = vec![0; length];
                            message.read(reader.read_exact(&mut data)).await?;
                            if encoding == 6 {
                                Encoded::Zlib(data)
                            } else {
                                Encoded::Zrle(data)
                            }
                        }
                        _ => return Err(Error::Unsupported),
                    };
                    let mut owned = decoder.take().ok_or(Error::Worker)?;
                    let mut surface = coverage.take();
                    let (next_decoder, patch, remaining) = tokio::task::spawn_blocking(move || {
                        let patch = owned.decode(rect, encoded)?;
                        if count == 0 {
                            return Ok((owned, None, surface));
                        }
                        if encoding != 1 && surface.as_mut().is_some_and(|known| known.record(rect))
                        {
                            surface = None;
                        }
                        let ready = if !replacing_surface {
                            Some(patch)
                        } else if surface.is_none() {
                            Some(owned.complete_frame(patch))
                        } else {
                            None
                        };
                        Ok::<_, Error>((owned, ready, surface))
                    })
                    .await
                    .map_err(|_| Error::Worker)??;
                    decoder = Some(next_decoder);
                    coverage = remaining;
                    let Some(patch) = patch else { continue };
                    replacing_surface = false;
                    // Small rectangles share one GPU submission. A large
                    // rectangle is published immediately without retaining
                    // another full desktop worth of pending patches.
                    if patch_bytes + patch.pixels.len() > 8 * 1024 * 1024 {
                        publish_patches(events, size, &mut patches, can_resize).await?;
                        patch_bytes = 0;
                    }
                    patch_bytes += patch.pixels.len();
                    patches.push(patch);
                    if patch_bytes >= 8 * 1024 * 1024 || patches.len() >= 64 {
                        publish_patches(events, size, &mut patches, can_resize).await?;
                        patch_bytes = 0;
                    }
                }
                publish_patches(events, size, &mut patches, can_resize).await?;
                if media.is_some() {
                    if subscription != Some(size) {
                        commands
                            .send(WriteCommand::Subscribe(size))
                            .await
                            .map_err(|_| Error::Closed)?;
                        subscription = Some(size);
                    }
                } else if viewer.auto_updates && coverage.is_none() {
                    if subscription != Some(size) || layout_changed {
                        commands
                            .send(WriteCommand::Subscribe(size))
                            .await
                            .map_err(|_| Error::Closed)?;
                        subscription = Some(size);
                    }
                } else if layout_changed || !pipelined {
                    subscription = None;
                    queue_request(&commands, size, !layout_changed && coverage.is_none()).await?;
                }
            }
            2 => events.send(Event::Bell).await.map_err(|_| Error::Closed)?,
            3 => {
                let mut padding = [0; 3];
                message.read(reader.read_exact(&mut padding)).await?;
                let length = message.read(reader.read_u32()).await? as usize;
                if length > MAX_TEXT_BYTES {
                    return Err(Error::Limit);
                }
                let mut text = vec![0; length];
                message.read(reader.read_exact(&mut text)).await?;
                events
                    .send(Event::Clipboard(text.into_iter().map(char::from).collect()))
                    .await
                    .map_err(|_| Error::Closed)?;
            }
            _ => return Err(Error::Unsupported),
        }
    }
}

async fn queue_request(
    commands: &mpsc::Sender<WriteCommand>,
    size: Size,
    incremental: bool,
) -> Result<(), Error> {
    commands
        .send(WriteCommand::Request { size, incremental })
        .await
        .map_err(|_| Error::Closed)
}

async fn publish_patches(
    events: &mpsc::Sender<Event>,
    size: Size,
    patches: &mut Vec<Patch>,
    can_resize: bool,
) -> Result<(), Error> {
    if !patches.is_empty() {
        events
            .send(Event::Frame(Frame {
                size,
                patches: std::mem::take(patches),
                can_resize,
            }))
            .await
            .map_err(|_| Error::Closed)?;
    }
    Ok(())
}

#[cfg(test)]
mod startup_tests {
    use super::*;

    #[test]
    fn inserted_text_uses_x11_navigation_symbols() {
        for (ch, key) in [
            ('\t', 0xff09),
            ('\r', 0xff0d),
            ('\n', 0xff0d),
            ('\u{8}', 0xff08),
            ('\u{1b}', 0xff1b),
            ('\u{7f}', 0xffff),
            ('ü', 0xfc),
            ('界', 0x0100_754c),
        ] {
            assert_eq!(text_keysym(ch), Some(key));
        }
        assert_eq!(text_keysym('\u{1}'), None);
        assert_eq!(text_keysym('\u{80}'), None);
    }

    #[tokio::test]
    async fn local_consumer_delay_does_not_exhaust_the_message_budget() -> Result<(), Error> {
        let (_sender, visible) = watch::channel(true);
        let mut deadline = MessageDeadline::new(Duration::from_millis(10), visible);
        let mut message = deadline.budget();
        message.read(async { Ok(()) }).await?;
        tokio::time::sleep(Duration::from_millis(25)).await;
        let (mut peer, mut reader) = tokio::io::duplex(1);
        let (result, sent) = tokio::join!(message.read(reader.read_u8()), peer.write_u8(1));
        sent?;
        assert_eq!(result?, 1);
        assert!(matches!(
            message.read(reader.read_u8()).await,
            Err(Error::Timeout)
        ));
        Ok(())
    }

    #[tokio::test]
    async fn suspended_partial_message_resumes_at_the_original_byte() -> Result<(), Error> {
        let (visible, visibility) = watch::channel(true);
        let mut deadline = MessageDeadline::new(Duration::ZERO, visibility);
        let (mut writer, mut reader) = tokio::io::duplex(2);
        writer.write_u8(0xab).await?;
        let read = deadline.run(async { Ok(reader.read_u16().await?) });
        tokio::pin!(read);
        assert!(futures_util::poll!(&mut read).is_pending());
        visible.send_replace(false);
        // The read timeout expires with the second byte still missing.
        tokio::time::sleep(Duration::from_millis(2)).await;
        assert!(futures_util::poll!(&mut read).is_pending());
        visible.send_replace(true);
        writer.write_u8(0xcd).await?;
        assert_eq!(read.await?, 0xabcd);
        Ok(())
    }

    #[tokio::test]
    async fn resumed_stalled_message_has_a_deadline() {
        let (visible, visibility) = watch::channel(false);
        let mut deadline = MessageDeadline::new(Duration::ZERO, visibility);
        let read = deadline.run(std::future::pending::<Result<(), Error>>());
        tokio::pin!(read);
        assert!(futures_util::poll!(&mut read).is_pending());
        visible.send_replace(true);
        assert!(matches!(read.await, Err(Error::Timeout)));
    }

    #[tokio::test]
    async fn configures_the_requested_display_before_subscribing_to_media() -> Result<(), Error> {
        let size = Size {
            width: 1920,
            height: 1080,
        };
        let desired = Size {
            width: 960,
            height: 674,
        };
        let mut wire = Vec::new();
        initialize_media(&mut wire, size, Some(desired)).await?;
        let count = usize::from(u16::from_be_bytes([wire[2], wire[3]]));
        let offset = 4 + 4 * count;
        let configuration = crate::apple_display::configuration(desired)?;
        assert!(wire[offset..].starts_with(&configuration));
        assert!(wire[offset + configuration.len()..].starts_with(&crate::media::viewer_info()));
        Ok(())
    }
}
