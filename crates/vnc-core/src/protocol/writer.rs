//! Serializes framebuffer requests, control records and local input onto one socket.
use std::{collections::BTreeSet, path::PathBuf, sync::Arc, time::Duration};

use tokio::{
    io::{AsyncWrite, AsyncWriteExt},
    sync::mpsc,
    time::{Interval, MissedTickBehavior},
};
use tokio_util::sync::CancellationToken;

use super::{MessageDeadline, WriteCommand, message, request};
use crate::{
    apple::{self, AppleCapabilities, AppleSession, InputCipher},
    error::Error,
    files::{self, FileTransfers, Upload},
    input::InputQueue,
    model::{
        Command, MAX_TEXT_BYTES, POINTS_PER_WHEEL_TICK, PointerButton, PointerButtons, ScrollPhase,
        Size,
    },
    pasteboard,
};

/// RFB wheel buttons for the plain pointer fallback.
const WHEEL_UP: u8 = 8;
const WHEEL_DOWN: u8 = 16;
const WHEEL_LEFT: u8 = 32;
const WHEEL_RIGHT: u8 = 64;
/// Bound the undelivered wheel distance to eight ticks per axis.
const MAX_WHEEL_BACKLOG: i32 = 8 * POINTS_PER_WHEEL_TICK as i32;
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
    writer: W,
    commands: &mut mpsc::Receiver<WriteCommand>,
    size: Size,
    mut deadline: MessageDeadline,
    apple: Option<AppleSession>,
    finishing: &CancellationToken,
    input: &InputQueue,
) -> Result<(), Error> {
    let (uploads, mut upload_records) = mpsc::channel(1);
    let mut client = ClientWriter::new(writer, size, apple, finishing, uploads);
    loop {
        let command = tokio::select! {
            biased;
            command = commands.recv() => match command {
                Some(command) => command,
                None => return Ok(()),
            },
            local = input.next() => WriteCommand::Input(local?),
            _ = client.renewal.tick(), if client.subscribed => WriteCommand::Subscribe(client.size),
            Some(record) = upload_records.recv() => WriteCommand::File(record),
        };
        deadline.run(client.write(command)).await?;
        if finishing.is_cancelled() {
            if client.virtual_display_created && client.capabilities.media_peer.is_none() {
                // The reader normally completes the release when the Mac replies.
                tokio::time::sleep(Duration::from_secs(3)).await;
            }
            return Ok(());
        }
    }
}

struct ClientWriter<'a, W> {
    writer: W,
    size: Size,
    screen: Option<(u32, u32)>,
    capabilities: AppleCapabilities,
    apple_input: Option<InputCipher>,
    files: Option<Arc<FileTransfers>>,
    /// Feeds upload records to the write loop.
    uploads: mpsc::Sender<Vec<u8>>,
    held: HeldInput,
    first_click: bool,
    scroll_remainder: (i32, i32),
    virtual_display_created: bool,
    finishing: &'a CancellationToken,
    subscribed: bool,
    renewal: Interval,
}

impl<'a, W: AsyncWrite + Unpin> ClientWriter<'a, W> {
    fn new(
        writer: W,
        size: Size,
        apple: Option<AppleSession>,
        finishing: &'a CancellationToken,
        uploads: mpsc::Sender<Vec<u8>>,
    ) -> Self {
        let mut renewal = tokio::time::interval(Duration::from_secs(10));
        renewal.set_missed_tick_behavior(MissedTickBehavior::Skip);
        Self {
            writer,
            size,
            screen: None,
            capabilities: apple.as_ref().map(|s| s.capabilities).unwrap_or_default(),
            files: apple.as_ref().and_then(|s| s.files.clone()),
            uploads,
            apple_input: apple.map(|s| s.input),
            held: HeldInput::default(),
            first_click: true,
            scroll_remainder: (0, 0),
            virtual_display_created: false,
            finishing,
            subscribed: false,
            renewal,
        }
    }
    async fn write(&mut self, command: WriteCommand) -> Result<(), Error> {
        match command {
            WriteCommand::Subscribe(extent) => {
                let interval = if self.capabilities.media_peer.is_some() {
                    apple::MEDIA_PACING_MS
                } else {
                    apple::ADAPTIVE_PACING_MS
                };
                self.writer
                    .write_all(
                        &apple::AutomaticUpdates {
                            extent,
                            interval_ms: interval,
                        }
                        .encode(),
                    )
                    .await?;
                self.subscribed = true;
                self.renewal.reset();
            }
            WriteCommand::Close(done) => {
                self.held
                    .release(&mut self.writer, self.apple_input.as_mut())
                    .await?;
                self.writer.flush().await?;
                self.finishing.cancel();
                let _ = done.send(());
            }
            WriteCommand::Media(data) => self.writer.write_all(&data).await?,
            WriteCommand::Pasteboard(records) => self.write_records(&records).await?,
            WriteCommand::File(record) => self.writer.write_all(&record).await?,
            WriteCommand::Request {
                size: updated,
                incremental,
            } => {
                self.size = updated;
                request(&mut self.writer, self.size, incremental).await?;
            }
            WriteCommand::Layout {
                size: updated,
                screen: updated_screen,
            } => {
                self.size = updated;
                self.screen = updated_screen;
                self.scroll_remainder = (0, 0);
                self.first_click = true;
            }
            WriteCommand::Input(command) => self.input(command).await?,
        }
        self.writer.flush().await?;
        Ok(())
    }

    async fn input(&mut self, command: Command) -> Result<(), Error> {
        match command {
            Command::Scroll {
                x,
                y,
                delta_x,
                delta_y,
                phase,
            } => self.scroll(x, y, delta_x, delta_y, phase).await,
            Command::Click { x, y, button } => self.click(x, y, button).await,
            Command::PointerControl { active } => self.pointer_control(active).await,
            Command::Pointer { x, y, buttons } => self.pointer(x, y, buttons).await,
            Command::Key { keysym, pressed } => self.key(keysym, pressed).await,
            Command::Finish => self.finish().await,
            Command::ReleaseInput => {
                self.held
                    .release(&mut self.writer, self.apple_input.as_mut())
                    .await
            }
            Command::InsertText(text) => self.insert_text(&text).await,
            Command::Clipboard(text) => self.clipboard(&text).await,
            Command::ResizeRetina { logical_size } => {
                if self.capabilities.virtual_display {
                    self.virtual_display_created = true;
                    self.writer
                        .write_all(&crate::apple_display::retina_configuration(logical_size)?)
                        .await?;
                }
                Ok(())
            }
            Command::Resize(size) => self.resize(size).await,
            Command::Refresh => request(&mut self.writer, self.size, false).await,
            Command::Download { id, path, folder } => self.download(id, &path, folder).await,
            Command::CancelDownload { id } => self.cancel_download(id).await,
            command @ (Command::BeginFileDrag { .. }
            | Command::CancelFileDrag { .. }
            | Command::Upload { .. }
            | Command::CancelUpload { .. }) => self.send_files(command).await,
        }
    }
    async fn scroll(
        &mut self,
        x: u16,
        y: u16,
        delta_x: i16,
        delta_y: i16,
        phase: ScrollPhase,
    ) -> Result<(), Error> {
        self.held.pointer = (x.min(self.size.width - 1), y.min(self.size.height - 1));
        if self.capabilities.precise_scroll {
            let event = apple::ScrollEvent {
                point: self.held.pointer,
                delta: (delta_x, delta_y),
                phase,
            };
            self.writer.write_all(&event.encode()).await?;
        } else {
            let tick = i32::from(POINTS_PER_WHEEL_TICK);
            self.scroll_remainder.0 = (self.scroll_remainder.0 + i32::from(delta_x))
                .clamp(-MAX_WHEEL_BACKLOG, MAX_WHEEL_BACKLOG);
            self.scroll_remainder.1 = (self.scroll_remainder.1 + i32::from(delta_y))
                .clamp(-MAX_WHEEL_BACKLOG, MAX_WHEEL_BACKLOG);
            for (remainder, positive, negative) in [
                (&mut self.scroll_remainder.0, WHEEL_LEFT, WHEEL_RIGHT),
                (&mut self.scroll_remainder.1, WHEEL_UP, WHEEL_DOWN),
            ] {
                while remainder.abs() >= tick {
                    let button = if *remainder > 0 { positive } else { negative };
                    write_pointer(&mut self.writer, self.held.pointer, button, None).await?;
                    write_pointer(&mut self.writer, self.held.pointer, 0, None).await?;
                    *remainder -= remainder.signum() * tick;
                }
            }
        }
        if matches!(
            phase,
            crate::model::ScrollPhase::Ended | crate::model::ScrollPhase::Cancelled
        ) {
            self.scroll_remainder = (0, 0);
        }
        Ok(())
    }
    async fn click(&mut self, x: u16, y: u16, button: PointerButton) -> Result<(), Error> {
        self.held.pointer = (x.min(self.size.width - 1), y.min(self.size.height - 1));
        // macOS suppresses shared pointer input briefly when capture starts
        // or a display changes. Scope native control to this single click.
        let claim = self.first_click && self.capabilities.absolute_control;
        let mut click = Vec::with_capacity(62);
        if claim {
            click.extend_from_slice(crate::apple::CLAIM_CONTROL);
        }
        for buttons in [0, button.mask(), 0] {
            write_pointer(
                &mut click,
                self.held.pointer,
                buttons,
                self.apple_input.as_mut(),
            )
            .await?;
        }
        if claim {
            click.extend_from_slice(crate::apple::RELEASE_CONTROL);
        }
        self.writer.write_all(&click).await?;
        if self.held.control != PointerControl::Shared {
            self.writer.write_all(crate::apple::RELEASE_CONTROL).await?;
            self.held.control = PointerControl::Shared;
        }
        self.held.buttons = 0;
        self.first_click = false;
        Ok(())
    }
    async fn pointer_control(&mut self, active: bool) -> Result<(), Error> {
        if self.capabilities.absolute_control {
            if active && self.held.control == PointerControl::Shared {
                self.writer.write_all(crate::apple::CLAIM_CONTROL).await?;
                self.held.control = PointerControl::Motion;
            } else if !active && self.held.control == PointerControl::Motion {
                self.writer.write_all(crate::apple::RELEASE_CONTROL).await?;
                self.held.control = PointerControl::Shared;
            }
        }
        Ok(())
    }
    async fn pointer(&mut self, x: u16, y: u16, buttons: PointerButtons) -> Result<(), Error> {
        let buttons = buttons.mask();
        self.held.pointer = (x.min(self.size.width - 1), y.min(self.size.height - 1));
        if self.held.buttons == 0
            && buttons != 0
            && let Some(apple) = self.apple_input.as_mut()
        {
            // Position the Mac cursor before sending a down edge. macOS
            // otherwise starts a window drag at its previous cursor position.
            if self.first_click && self.capabilities.absolute_control {
                self.writer.write_all(crate::apple::CLAIM_CONTROL).await?;
                self.held.control = PointerControl::Drag;
            }
            write_pointer(&mut self.writer, self.held.pointer, 0, Some(apple)).await?;
            self.first_click = false;
        }
        write_pointer(
            &mut self.writer,
            self.held.pointer,
            buttons,
            self.apple_input.as_mut(),
        )
        .await?;
        self.held.buttons = buttons;
        if buttons == 0 && self.held.control == PointerControl::Drag {
            self.writer.write_all(crate::apple::RELEASE_CONTROL).await?;
            self.held.control = PointerControl::Shared;
        }
        Ok(())
    }
    async fn key(&mut self, keysym: u32, pressed: bool) -> Result<(), Error> {
        if pressed {
            debug_assert!(self.held.keys.len() < 256 || self.held.keys.contains(&keysym));
            self.held.keys.insert(keysym);
        } else {
            self.held.keys.remove(&keysym);
        }
        write_key(&mut self.writer, keysym, pressed, self.apple_input.as_ref()).await?;
        Ok(())
    }
    async fn finish(&mut self) -> Result<(), Error> {
        if !self.held.keys.is_empty()
            || self.held.buttons != 0
            || self.held.control != PointerControl::Shared
        {
            self.held
                .release(&mut self.writer, self.apple_input.as_mut())
                .await?;
        }
        self.finishing.cancel();
        if self.virtual_display_created && self.capabilities.media_peer.is_none() {
            self.writer
                .write_all(&crate::apple_display::release_request()?)
                .await?;
        }
        Ok(())
    }
    async fn insert_text(&mut self, text: &str) -> Result<(), Error> {
        // One command per UIKit insertion preserves complete press/release pairs.
        let mut encoded = Vec::with_capacity(4096);
        for scalar in text.chars() {
            let Some(key) = text_keysym(scalar) else {
                continue;
            };
            write_key(&mut encoded, key, true, self.apple_input.as_ref()).await?;
            write_key(&mut encoded, key, false, self.apple_input.as_ref()).await?;
            if encoded.len() >= 4096 {
                self.writer.write_all(&encoded).await?;
                encoded.clear();
            }
        }
        self.writer.write_all(&encoded).await?;
        Ok(())
    }
    async fn clipboard(&mut self, text: &str) -> Result<(), Error> {
        if text.len() > MAX_TEXT_BYTES {
            return Err(Error::Limit);
        }
        if self.capabilities.pasteboard {
            return self.write_records(&pasteboard::replace(text)?).await;
        }
        // An old Mac without pasteboard commands takes Latin-1 only. The session
        // rejects other characters for servers that are not Macs.
        let bytes = text
            .chars()
            .map(|c| u8::try_from(u32::from(c)).unwrap_or(b'?'))
            .collect::<Vec<_>>();
        let length = u32::try_from(bytes.len()).map_err(|_| Error::Limit)?;
        self.writer
            .write_all(&message::CutTextHeader { text_bytes: length }.encode())
            .await?;
        self.writer.write_all(&bytes).await?;
        Ok(())
    }
    async fn download(&mut self, id: u32, path: &str, folder: PathBuf) -> Result<(), Error> {
        if let Some(files) = &self.files {
            files.start_download(id, folder)?;
            self.writer
                .write_all(&files::start_download(id, path)?)
                .await?;
        }
        Ok(())
    }
    async fn cancel_download(&mut self, id: u32) -> Result<(), Error> {
        if let Some(files) = &self.files {
            files.cancel_download(id)?;
            self.writer.write_all(&files::stop(id)?).await?;
        }
        Ok(())
    }
    async fn send_files(&mut self, command: Command) -> Result<(), Error> {
        let Some(files) = &self.files else {
            return Ok(());
        };
        match command {
            Command::BeginFileDrag { id, items } => {
                let message = files::begin_drag(id, &items)?;
                self.write_records(&[message]).await?;
            }
            Command::CancelFileDrag { id } => {
                self.writer.write_all(&files::cancel_drag(id)).await?;
            }
            Command::Upload {
                id,
                sources,
                folder,
            } => {
                let upload = Upload {
                    id,
                    sources,
                    folder,
                    messages: self.uploads.clone(),
                    files: files.clone(),
                };
                // It ends with the write loop, which owns the receiving half.
                tokio::spawn(upload.run());
            }
            Command::CancelUpload { id } => files.cancel_upload(id)?,
            _ => {}
        }
        Ok(())
    }
    async fn write_records(&mut self, records: &[Vec<u8>]) -> Result<(), Error> {
        const PART_BYTES: usize = 32 * 1024;
        for part in records.iter().flat_map(|record| record.chunks(PART_BYTES)) {
            self.writer.write_all(part).await?;
        }
        Ok(())
    }
    async fn resize(&mut self, requested: Size) -> Result<(), Error> {
        requested.pixel_count()?;
        if self.capabilities.virtual_display {
            self.virtual_display_created = true;
            self.writer
                .write_all(&crate::apple_display::configuration(requested)?)
                .await?;
        } else if let Some((id, flags)) = self.screen {
            self.writer
                .write_all(
                    &message::DesktopSizeRequest {
                        size: requested,
                        screen_id: id,
                        screen_flags: flags,
                    }
                    .encode(),
                )
                .await?;
        }
        Ok(())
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
    let mut key = key;
    if let Some(input) = apple {
        key = crate::apple::mac_keysym(key);
        if let Some(message) = input.key(key, pressed) {
            writer.write_all(&message).await?;
            return Ok(());
        }
    }
    let event = message::KeyEvent {
        keysym: key,
        pressed,
    };
    writer.write_all(&event.encode()).await?;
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
    writer
        .write_all(&message::PointerEvent { point, buttons }.encode())
        .await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::text_keysym;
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
}
