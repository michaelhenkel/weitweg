//! Generated Swift API for the Rust remote desktop client.
//!
//! Each Connection owns its Tokio runtime. Commands are bounded and ordered;
//! next_event has exactly one consumer and provides rendering backpressure.
//! All coordinates and dimensions are remote pixels. Disconnect is idempotent.

use std::{
    sync::{Arc, Mutex},
    time::Duration,
};

use tokio::{
    runtime::{Builder, Runtime},
    sync::mpsc,
};
use vnc_core::{config, error, model, session::Session};

uniffi::setup_scaffolding!();

#[uniffi::export]
pub fn enable_diagnostics() {
    let _ = tracing_subscriber::fmt()
        .with_max_level(tracing_subscriber::filter::LevelFilter::INFO)
        .try_init();
}

/// Validate an imported trust anchor before the editor stores it.
#[uniffi::export]
pub fn validate_trusted_certificate(pem: Vec<u8>) -> Result<(), Failure> {
    if pem.is_empty() {
        return Err(Failure::Certificate);
    }
    config::tls_config(&pem)?;
    Ok(())
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
pub enum Security {
    Apple,
    VeNCrypt,
    Tls,
}

impl From<Security> for config::Security {
    fn from(value: Security) -> Self {
        match value {
            Security::Apple => Self::Apple,
            Security::Tls => Self::Tls,
            Security::VeNCrypt => Self::VeNCrypt,
        }
    }
}

#[uniffi::export]
pub fn validate_credentials(
    security: Security,
    username: String,
    password: String,
) -> Result<(), Failure> {
    config::validate_credentials(security.into(), &username, &password).map_err(Into::into)
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
pub enum PixelFormat {
    Rgb888,
    Rgb565,
}

#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct DesktopSize {
    pub width: u16,
    pub height: u16,
}

impl From<DesktopSize> for model::Size {
    fn from(size: DesktopSize) -> Self {
        Self {
            width: size.width,
            height: size.height,
        }
    }
}

impl From<model::Size> for DesktopSize {
    fn from(size: model::Size) -> Self {
        Self {
            width: size.width,
            height: size.height,
        }
    }
}

/// The size is in points. A Retina display has twice as many pixels on both
/// axes. Servers other than a Mac use only the size.
#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct VirtualDisplayMode {
    pub logical_size: DesktopSize,
    pub retina: bool,
    #[uniffi(default = false)]
    pub hdr: bool,
}

impl From<VirtualDisplayMode> for model::DisplayMode {
    fn from(mode: VirtualDisplayMode) -> Self {
        Self {
            logical_size: mode.logical_size.into(),
            retina: mode.retina,
            hdr: mode.hdr,
        }
    }
}

impl From<model::DisplayMode> for VirtualDisplayMode {
    fn from(mode: model::DisplayMode) -> Self {
        Self {
            logical_size: mode.logical_size.into(),
            retina: mode.retina,
            hdr: mode.hdr,
        }
    }
}

/// A part of the Mac's desktop in pixels.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Record)]
pub struct DesktopArea {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
}

/// What a Mac shows to this viewer. Only a new connection can change it.
#[derive(Clone, Copy, Debug, PartialEq, uniffi::Enum)]
pub enum DisplaySource {
    /// A display that the Mac creates in the size the viewer asks for.
    Virtual,
    /// The Mac's own display that has the menu bar.
    Main,
    /// One of the Mac's own displays, or the main one while it is gone. High
    /// Performance always sends the main display.
    Display { area: DesktopArea },
    /// All of the Mac's own displays in their arrangement.
    All,
}

impl From<DisplaySource> for model::DisplaySource {
    fn from(source: DisplaySource) -> Self {
        match source {
            DisplaySource::Virtual => Self::Virtual,
            DisplaySource::Main => Self::Main,
            DisplaySource::Display { area } => Self::Display(model::Rect {
                x: area.x,
                y: area.y,
                width: area.width,
                height: area.height,
            }),
            DisplaySource::All => Self::All,
        }
    }
}

/// A display that is part of the Mac's desktop.
#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct MacDisplay {
    pub area: DesktopArea,
    pub logical_size: DesktopSize,
    pub is_main: bool,
}

impl From<model::MacDisplay> for MacDisplay {
    fn from(display: model::MacDisplay) -> Self {
        Self {
            area: DesktopArea {
                x: display.bounds.x,
                y: display.bounds.y,
                width: display.bounds.width,
                height: display.bounds.height,
            },
            logical_size: display.logical_size.into(),
            is_main: display.is_main,
        }
    }
}

#[derive(uniffi::Record)]
pub struct ConnectionConfig {
    pub host: String,
    pub port: u16,
    pub security: Security,
    #[uniffi(default = false)]
    pub high_performance: bool,
    /// Legacy single-density initial size. Supply at most one initial display request.
    #[uniffi(default = None)]
    pub initial_desktop: Option<DesktopSize>,
    /// A negotiated mode includes logical dimensions and backing density.
    #[uniffi(default = None)]
    pub initial_mode: Option<VirtualDisplayMode>,
    /// Only a Mac offers more than its default.
    pub display: DisplaySource,
    pub pixel_format: PixelFormat,
    pub trusted_server_key: Option<String>,
    pub username: String,
    pub password: String,
    pub ca_pem: Vec<u8>,
    pub connect_timeout_ms: u32,
    pub message_timeout_ms: u32,
}

#[derive(Clone, Copy, Debug, uniffi::Enum)]
pub enum ConnectionState {
    Connecting,
    Connected,
    Reconnecting,
    Disconnected,
    WaitingForMedia,
}

#[derive(Clone, Copy, Debug, uniffi::Error)]
pub enum Failure {
    TrustRequired,
    HostKeyChanged,
    Configuration,
    Security,
    Certificate,
    Authentication,
    Unsupported,
    ConsoleSelectionRequired,
    InvalidMessage,
    Limit,
    MediaUnavailable,
    Timeout,
    Closed,
    Backpressure,
    Worker,
    Network,
    Busy,
    MediaInUse,
    InvalidCommand,
    EndedAtMac,
}

// The bridge carries stable categories. Each client supplies its own localized text.
impl std::fmt::Display for Failure {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(self, formatter)
    }
}

impl std::error::Error for Failure {}

impl From<error::Error> for Failure {
    fn from(error: error::Error) -> Self {
        match error {
            error::Error::TrustRequired { .. } => Self::TrustRequired,
            error::Error::HostKeyChanged => Self::HostKeyChanged,
            error::Error::InvalidCommand => Self::InvalidCommand,
            error::Error::Configuration => Self::Configuration,
            error::Error::Security => Self::Security,
            error::Error::Certificate => Self::Certificate,
            error::Error::Authentication => Self::Authentication,
            error::Error::Unsupported => Self::Unsupported,
            error::Error::ConsoleSelectionRequired => Self::ConsoleSelectionRequired,
            error::Error::InvalidMessage => Self::InvalidMessage,
            error::Error::Limit => Self::Limit,
            error::Error::MediaUnavailable => Self::MediaUnavailable,
            error::Error::MediaInUse => Self::MediaInUse,
            error::Error::EndedAtMac => Self::EndedAtMac,
            error::Error::Timeout => Self::Timeout,
            error::Error::Closed => Self::Closed,
            error::Error::Backpressure => Self::Backpressure,
            error::Error::Worker => Self::Worker,
            error::Error::Network(_) => Self::Network,
        }
    }
}

#[derive(uniffi::Record)]
pub struct Patch {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
    pub pixels: Vec<u8>,
}

#[derive(uniffi::Record)]
pub struct Frame {
    pub width: u16,
    pub height: u16,
    pub patches: Vec<Patch>,
    pub can_resize: bool,
}

#[derive(Debug, uniffi::Enum)]
pub enum MediaKind {
    Audio,
    Video,
}

impl From<model::MediaKind> for MediaKind {
    fn from(kind: model::MediaKind) -> Self {
        match kind {
            model::MediaKind::Audio => Self::Audio,
            model::MediaKind::Video => Self::Video,
        }
    }
}

/// Ticks per second on the native Mac RTP clock for this stream kind.
#[uniffi::export]
pub fn media_clock_rate_hz(kind: MediaKind) -> u32 {
    match kind {
        MediaKind::Audio => model::MediaKind::Audio,
        MediaKind::Video => model::MediaKind::Video,
    }
    .clock_rate_hz()
}

/// Concatenated authenticated datagrams in wire order, with one length per datagram.
#[derive(uniffi::Record)]
pub struct PacketBatch {
    pub payload: Vec<u8>,
    pub lengths: Vec<u32>,
}

#[derive(Debug, uniffi::Object)]
pub struct Playback {
    inner: Arc<vnc_core::playback::Playback>,
}

#[uniffi::export]
impl Playback {
    pub fn presented(&self) {
        self.inner.presented();
    }
    pub fn request_keyframe(&self) {
        self.inner.request_keyframe();
    }
    pub fn prioritize_input(&self) {
        self.inner.prioritize_input();
    }
}

type DownloadFailure = model::DownloadFailure;
#[uniffi::remote(Enum)]
pub enum DownloadFailure {
    Refused,
    Storage,
    Incomplete,
}

type UploadFailure = model::UploadFailure;
#[uniffi::remote(Enum)]
pub enum UploadFailure {
    Refused,
    DiskFull,
    NotPermitted,
    Unreadable,
    Unconfirmed,
    Cancelled,
}

type DraggedItem = model::DraggedItem;
#[uniffi::remote(Record)]
pub struct DraggedItem {
    pub name: String,
    pub is_folder: bool,
}

#[derive(uniffi::Enum)]
pub enum Event {
    DesktopGeometry {
        width: u16,
        height: u16,
        can_resize: bool,
        requested: Option<VirtualDisplayMode>,
    },
    /// The displays of the Mac that this session can show.
    Displays {
        displays: Vec<MacDisplay>,
    },
    /// HDR video does not arrive in time over this connection. Ask for the
    /// same display without HDR.
    HdrUnsustained,
    MediaClock {
        kind: MediaKind,
        ssrc: u32,
        rtp_timestamp: u32,
        ntp_timestamp: u64,
    },
    MediaStarted {
        width: u16,
        height: u16,
        tiles: u32,
        can_resize: bool,
        /// The pictures carry ten bits per color in PQ. The Mac's white is 100 nits.
        hdr: bool,
        playback: Arc<Playback>,
    },
    MediaPackets {
        kind: MediaKind,
        batch: PacketBatch,
    },
    TrustRequired {
        fingerprint: String,
    },
    State {
        state: ConnectionState,
    },
    Frame {
        frame: Frame,
    },
    Clipboard {
        text: String,
    },
    /// Paths of the files and folders that a drag on the Mac holds. Empty once
    /// the drag ends.
    DraggedFiles {
        paths: Vec<String>,
    },
    DownloadProgress {
        id: u32,
        received_bytes: u64,
        total_bytes: u64,
    },
    /// `complete` is false when symbolic links inside a folder were left out.
    Downloaded {
        id: u32,
        path: String,
        complete: bool,
    },
    DownloadFailed {
        id: u32,
        failure: DownloadFailure,
    },
    /// A drag from this device ended in this folder of the Mac.
    FilesDropped {
        id: u32,
        folder: String,
    },
    UploadProgress {
        id: u32,
        sent_bytes: u64,
        total_bytes: u64,
    },
    /// The Mac has stored every item, or the upload is over.
    Uploaded {
        id: u32,
        failure: Option<UploadFailure>,
    },
    Bell,
    ResizeRejected,
    Failed {
        failure: Failure,
    },
}

type PointerButton = model::PointerButton;
#[uniffi::remote(Enum)]
pub enum PointerButton {
    Primary,
    Middle,
    Secondary,
}

type PointerButtons = model::PointerButtons;
#[uniffi::remote(Record)]
pub struct PointerButtons {
    pub primary: bool,
    pub middle: bool,
    pub secondary: bool,
}

#[derive(uniffi::Enum)]
pub enum Command {
    Scroll {
        x: u16,
        y: u16,
        delta_x: i16,
        delta_y: i16,
        phase: ScrollPhase,
    },
    Click {
        x: u16,
        y: u16,
        button: PointerButton,
    },
    Pointer {
        x: u16,
        y: u16,
        buttons: PointerButtons,
    },
    Key {
        keysym: u32,
        pressed: bool,
    },
    Clipboard {
        text: String,
    },
    InsertText {
        text: String,
    },
    Resize {
        mode: VirtualDisplayMode,
    },
    Refresh,
    ReleaseInput,
    Finish,
    PointerControl {
        active: bool,
    },
    /// Copies a file or folder from the Mac into an existing, empty folder of
    /// this device. The caller chooses an ID it has not used in this session.
    Download {
        id: u32,
        path: String,
        folder: String,
    },
    CancelDownload {
        id: u32,
    },
    /// Starts a drag on the Mac at its pointer. Hold the primary button before
    /// and until the drop.
    BeginFileDrag {
        id: u32,
        items: Vec<DraggedItem>,
    },
    CancelFileDrag {
        id: u32,
    },
    /// Copies files and folders into a folder of the Mac. The items use
    /// consecutive IDs from `id` on, which the caller has not used before.
    Upload {
        id: u32,
        sources: Vec<String>,
        folder: String,
    },
    CancelUpload {
        id: u32,
    },
}

#[derive(Clone, Copy, uniffi::Enum)]
pub enum ScrollPhase {
    Began,
    Changed,
    Ended,
    Cancelled,
}

type ReceiverSlot<T> = Arc<Mutex<Option<mpsc::Receiver<T>>>>;

/// Returns the receiver on completion or cancellation, without holding a lock
/// across an await. Cancellation cannot orphan the sole event consumer.
struct ReceiverLease<T> {
    owner: ReceiverSlot<T>,
    receiver: Option<mpsc::Receiver<T>>,
}

impl<T> Drop for ReceiverLease<T> {
    fn drop(&mut self) {
        if let Ok(mut slot) = self.owner.lock() {
            *slot = self.receiver.take();
        }
    }
}

async fn receive_next<T>(slot: &ReceiverSlot<T>) -> Result<Option<T>, Failure> {
    let receiver = slot
        .lock()
        .map_err(|_| Failure::Worker)?
        .take()
        .ok_or(Failure::Busy)?;
    let mut lease = ReceiverLease {
        owner: Arc::clone(slot),
        receiver: Some(receiver),
    };
    Ok(lease.receiver.as_mut().ok_or(Failure::Worker)?.recv().await)
}

#[derive(uniffi::Object)]
pub struct Connection {
    session: Arc<Session>,
    events: ReceiverSlot<model::Event>,
    runtime: Option<Runtime>,
}

#[uniffi::export]
impl Connection {
    /// Construct off the main actor; network work starts on the owned runtime.
    #[uniffi::constructor]
    pub fn new(configuration: ConnectionConfig) -> Result<Arc<Self>, Failure> {
        let mode = match (configuration.initial_desktop, configuration.initial_mode) {
            (Some(_), Some(_)) => return Err(Failure::Configuration),
            (_, Some(mode)) => Some(mode),
            (size, None) => size.map(|logical_size| VirtualDisplayMode {
                logical_size,
                retina: false,
                hdr: false,
            }),
        };
        let tls = config::tls_config(&configuration.ca_pem)?;
        let config = config::Config {
            host: configuration.host,
            high_performance: configuration.high_performance,
            display: configuration.display.into(),
            pixel_format: match configuration.pixel_format {
                PixelFormat::Rgb888 => vnc_core::pixel::PixelFormat::Rgb888,
                PixelFormat::Rgb565 => vnc_core::pixel::PixelFormat::Rgb565,
            },
            port: configuration.port,
            security: configuration.security.into(),
            trusted_server_key: configuration.trusted_server_key,
            credentials: config::Credentials {
                username: configuration.username,
                password: configuration.password.into(),
            },
            tls,
            connect_timeout: Duration::from_millis(u64::from(configuration.connect_timeout_ms)),
            message_timeout: Duration::from_millis(u64::from(configuration.message_timeout_ms)),
        };
        let runtime = Builder::new_multi_thread()
            .worker_threads(2)
            .max_blocking_threads(2)
            .enable_all()
            .thread_name("remote-core")
            .build()
            .map_err(|_| Failure::Worker)?;
        let (session, events) = {
            let _guard = runtime.enter();
            Session::start_with_mode(config, mode.map(Into::into))?
        };
        Ok(Arc::new(Self {
            session: Arc::new(session),
            events: Arc::new(Mutex::new(Some(events))),
            runtime: Some(runtime),
        }))
    }

    pub fn send(&self, command: Command) -> Result<(), Failure> {
        let command = match command {
            Command::Scroll {
                x,
                y,
                delta_x,
                delta_y,
                phase,
            } => model::Command::Scroll {
                x,
                y,
                delta_x,
                delta_y,
                phase: match phase {
                    ScrollPhase::Began => model::ScrollPhase::Began,
                    ScrollPhase::Changed => model::ScrollPhase::Changed,
                    ScrollPhase::Ended => model::ScrollPhase::Ended,
                    ScrollPhase::Cancelled => model::ScrollPhase::Cancelled,
                },
            },
            Command::Click { x, y, button } => model::Command::Click { x, y, button },
            Command::PointerControl { active } => model::Command::PointerControl { active },
            Command::Pointer { x, y, buttons } => model::Command::Pointer { x, y, buttons },
            Command::Key { keysym, pressed } => model::Command::Key { keysym, pressed },
            Command::InsertText { text } => model::Command::InsertText(text),
            Command::Clipboard { text } => model::Command::Clipboard(text),
            Command::Resize { mode } => model::Command::Resize(mode.into()),
            Command::Refresh => model::Command::Refresh,
            Command::ReleaseInput => model::Command::ReleaseInput,
            Command::Finish => model::Command::Finish,
            Command::Download { id, path, folder } => model::Command::Download {
                id,
                path,
                folder: folder.into(),
            },
            Command::CancelDownload { id } => model::Command::CancelDownload { id },
            Command::BeginFileDrag { id, items } => model::Command::BeginFileDrag { id, items },
            Command::CancelFileDrag { id } => model::Command::CancelFileDrag { id },
            Command::Upload {
                id,
                sources,
                folder,
            } => model::Command::Upload {
                id,
                sources: sources.into_iter().map(Into::into).collect(),
                folder,
            },
            Command::CancelUpload { id } => model::Command::CancelUpload { id },
        };
        self.session.send(command).map_err(Into::into)
    }

    pub fn set_viewer_visible(&self, visible: bool) {
        self.session.set_viewer_visible(visible);
    }

    pub async fn release_and_disconnect(&self) {
        if let Some(runtime) = &self.runtime {
            let session = Arc::clone(&self.session);
            let _ = runtime
                .spawn(async move { session.release_and_disconnect().await })
                .await;
        }
    }

    pub fn disconnect(&self) {
        self.session.disconnect();
    }

    pub async fn next_event(&self) -> Result<Event, Failure> {
        let event = receive_next(&self.events).await?.ok_or(Failure::Closed)?;
        Ok(match event {
            model::Event::DesktopGeometry {
                size,
                can_resize,
                requested,
            } => Event::DesktopGeometry {
                width: size.width,
                height: size.height,
                can_resize,
                requested: requested.map(Into::into),
            },
            model::Event::Displays(displays) => Event::Displays {
                displays: displays.into_iter().map(Into::into).collect(),
            },
            model::Event::HdrUnsustained => Event::HdrUnsustained,
            model::Event::MediaClock {
                kind,
                ssrc,
                rtp_timestamp,
                ntp_timestamp,
            } => Event::MediaClock {
                kind: kind.into(),
                ssrc,
                rtp_timestamp,
                ntp_timestamp,
            },
            model::Event::MediaStarted {
                size,
                tiles,
                can_resize,
                hdr,
                playback,
            } => Event::MediaStarted {
                width: size.width,
                height: size.height,
                tiles,
                can_resize,
                hdr,
                playback: Arc::new(Playback { inner: playback }),
            },
            model::Event::MediaPackets { kind, packets } => Event::MediaPackets {
                kind: kind.into(),
                batch: {
                    let mut payload = Vec::with_capacity(packets.iter().map(|p| p.len()).sum());
                    let mut lengths = Vec::with_capacity(packets.len());
                    for packet in packets {
                        lengths.push(u32::try_from(packet.len()).map_err(|_| Failure::Limit)?);
                        payload.extend_from_slice(&packet);
                    }
                    PacketBatch { payload, lengths }
                },
            },
            model::Event::TrustRequired { fingerprint } => Event::TrustRequired { fingerprint },
            model::Event::State(state) => Event::State {
                state: match state {
                    model::ConnectionState::Connecting => ConnectionState::Connecting,
                    model::ConnectionState::Connected => ConnectionState::Connected,
                    model::ConnectionState::Reconnecting => ConnectionState::Reconnecting,
                    model::ConnectionState::Disconnected => ConnectionState::Disconnected,
                    model::ConnectionState::WaitingForMedia => ConnectionState::WaitingForMedia,
                },
            },
            model::Event::Frame(frame) => Event::Frame {
                frame: Frame {
                    width: frame.size.width,
                    height: frame.size.height,
                    can_resize: frame.can_resize,
                    patches: frame
                        .patches
                        .into_iter()
                        .map(|patch| Patch {
                            x: patch.rect.x,
                            y: patch.rect.y,
                            width: patch.rect.width,
                            height: patch.rect.height,
                            pixels: patch.pixels,
                        })
                        .collect(),
                },
            },
            model::Event::Clipboard(text) => Event::Clipboard { text },
            model::Event::DraggedFiles(paths) => Event::DraggedFiles { paths },
            model::Event::DownloadProgress {
                id,
                received,
                total,
            } => Event::DownloadProgress {
                id,
                received_bytes: received,
                total_bytes: total,
            },
            model::Event::Downloaded { id, result } => match result {
                Ok(item) => Event::Downloaded {
                    id,
                    path: item.path.to_string_lossy().into_owned(),
                    complete: item.complete,
                },
                Err(failure) => Event::DownloadFailed { id, failure },
            },
            model::Event::FilesDropped { id, folder } => Event::FilesDropped { id, folder },
            model::Event::UploadProgress { id, sent, total } => Event::UploadProgress {
                id,
                sent_bytes: sent,
                total_bytes: total,
            },
            model::Event::Uploaded { id, failure } => Event::Uploaded { id, failure },
            model::Event::Bell => Event::Bell,
            model::Event::ResizeRejected => Event::ResizeRejected,
            model::Event::Failed(error) => Event::Failed {
                failure: error.into(),
            },
        })
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.session.disconnect();
        if let Some(runtime) = self.runtime.take() {
            runtime.shutdown_background();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{future::Future, task::Poll};

    use super::*;

    #[tokio::test]
    async fn cancelling_the_consumer_preserves_event_ownership()
    -> Result<(), Box<dyn std::error::Error>> {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let connection = Connection::new(ConnectionConfig {
            host: "127.0.0.1".into(),
            port: listener.local_addr()?.port(),
            security: Security::Apple,
            high_performance: false,
            initial_desktop: None,
            initial_mode: None,
            display: DisplaySource::Virtual,
            pixel_format: PixelFormat::Rgb888,
            trusted_server_key: None,
            username: "test".into(),
            password: String::new(),
            ca_pem: Vec::new(),
            connect_timeout_ms: 5000,
            message_timeout_ms: 5000,
        })?;
        assert!(matches!(
            connection.next_event().await?,
            Event::State {
                state: ConnectionState::Connecting
            }
        ));
        let mut pending = Box::pin(connection.next_event());
        std::future::poll_fn(|cx| {
            assert!(pending.as_mut().poll(cx).is_pending());
            Poll::Ready(())
        })
        .await;
        assert!(matches!(connection.next_event().await, Err(Failure::Busy)));
        drop(pending);
        connection.disconnect();
        let terminal =
            tokio::time::timeout(Duration::from_secs(2), connection.next_event()).await??;
        assert!(matches!(
            terminal,
            Event::State {
                state: ConnectionState::Disconnected
            }
        ));
        assert!(matches!(
            connection.next_event().await,
            Err(Failure::Closed)
        ));
        Ok(())
    }
}
