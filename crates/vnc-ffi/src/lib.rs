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

#[derive(Clone, Copy, Debug, uniffi::Enum)]
pub enum Security {
    Apple,
    VeNCrypt,
    Tls,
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

#[derive(uniffi::Record)]
pub struct ConnectionConfig {
    pub host: String,
    pub port: u16,
    pub security: Security,
    #[uniffi(default = false)]
    pub high_performance: bool,
    #[uniffi(default = None)]
    pub initial_desktop: Option<DesktopSize>,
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

#[derive(Clone, Copy, Debug, thiserror::Error, uniffi::Error)]
pub enum Failure {
    #[error("The computer's identity must be verified.")]
    TrustRequired,
    #[error("The computer's identity has changed.")]
    HostKeyChanged,
    #[error("Check the connection settings.")]
    Configuration,
    #[error("This computer does not offer supported encryption.")]
    Security,
    #[error("The computer's certificate could not be verified.")]
    Certificate,
    #[error("Check your username and password.")]
    Authentication,
    #[error("This computer uses an unsupported remote desktop feature.")]
    Unsupported,
    #[error("The computer sent an invalid message.")]
    InvalidMessage,
    #[error("The remote desktop exceeds the resource limit.")]
    Limit,
    #[error("The Mac media stream did not start.")]
    MediaUnavailable,
    #[error("The connection timed out.")]
    Timeout,
    #[error("The connection closed.")]
    Closed,
    #[error("Input could not be delivered. Reconnect to continue.")]
    Backpressure,
    #[error("The remote desktop worker stopped.")]
    Worker,
    #[error("The network connection failed.")]
    Network,
    #[error("Computer discovery failed.")]
    Discovery,
    #[error("Only one event consumer is allowed.")]
    Busy,
    #[error("Another Screen Sharing session is using High Performance mode.")]
    MediaInUse,
}

impl From<error::Error> for Failure {
    fn from(error: error::Error) -> Self {
        match error {
            error::Error::TrustRequired { .. } => Self::TrustRequired,
            error::Error::HostKeyChanged => Self::HostKeyChanged,
            error::Error::Configuration => Self::Configuration,
            error::Error::Security => Self::Security,
            error::Error::Certificate => Self::Certificate,
            error::Error::Authentication => Self::Authentication,
            error::Error::Unsupported => Self::Unsupported,
            error::Error::InvalidMessage => Self::InvalidMessage,
            error::Error::Limit => Self::Limit,
            error::Error::MediaUnavailable => Self::MediaUnavailable,
            error::Error::MediaInUse => Self::MediaInUse,
            error::Error::Timeout => Self::Timeout,
            error::Error::Closed => Self::Closed,
            error::Error::Backpressure => Self::Backpressure,
            error::Error::Worker => Self::Worker,
            error::Error::Network(_) => Self::Network,
            error::Error::Discovery => Self::Discovery,
        }
    }
}

#[derive(Debug, uniffi::Record)]
pub struct Patch {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
    pub pixels: Vec<u8>,
}

#[derive(Debug, uniffi::Record)]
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
#[derive(Debug, uniffi::Record)]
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

#[derive(Debug, uniffi::Enum)]
pub enum Event {
    DesktopGeometry {
        width: u16,
        height: u16,
        can_resize: bool,
        requested: Option<DesktopSize>,
    },
    MediaClock {
        ssrc: u32,
        rtp_timestamp: u32,
        ntp_timestamp: u64,
    },
    MediaStarted {
        width: u16,
        height: u16,
        tiles: u32,
        can_resize: bool,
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
    Bell,
    ResizeRejected,
    Failed {
        failure: Failure,
    },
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
        button: u8,
    },
    Pointer {
        x: u16,
        y: u16,
        buttons: u8,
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
        width: u16,
        height: u16,
    },
    Refresh,
    ReleaseInput,
    Finish,
    ResizeRetina {
        logical_size: DesktopSize,
    },
    PointerControl {
        active: bool,
    },
}

#[derive(Clone, Copy, uniffi::Enum)]
pub enum ScrollPhase {
    Began,
    Changed,
    Ended,
    Cancelled,
}

#[derive(uniffi::Record)]
pub struct Computer {
    pub name: String,
    pub host: String,
    pub port: u16,
}

type EventReceiver = Arc<Mutex<Option<mpsc::Receiver<model::Event>>>>;

/// Returns the receiver on completion or cancellation, without holding a lock
/// across an await. Cancellation cannot orphan the sole event consumer.
struct ReceiverLease {
    owner: EventReceiver,
    receiver: Option<mpsc::Receiver<model::Event>>,
}

impl Drop for ReceiverLease {
    fn drop(&mut self) {
        if let Ok(mut slot) = self.owner.lock() {
            *slot = self.receiver.take();
        }
    }
}

#[derive(uniffi::Object)]
pub struct Connection {
    session: Arc<Session>,
    events: EventReceiver,
    runtime: Option<Runtime>,
}

#[uniffi::export]
impl Connection {
    /// Construct off the main actor; network work starts on the owned runtime.
    #[uniffi::constructor]
    pub fn new(configuration: ConnectionConfig) -> Result<Arc<Self>, Failure> {
        if std::env::var_os("REMOTE_MEDIA_DIAGNOSTICS").is_some() {
            let _ = tracing_subscriber::fmt()
                .with_env_filter("vnc_core=debug")
                .with_ansi(false)
                .try_init();
        }
        let tls = config::tls_config(&configuration.ca_pem)?;
        let config = config::Config {
            host: configuration.host,
            high_performance: configuration.high_performance,
            pixel_format: match configuration.pixel_format {
                PixelFormat::Rgb888 => vnc_core::pixel::PixelFormat::Rgb888,
                PixelFormat::Rgb565 => vnc_core::pixel::PixelFormat::Rgb565,
            },
            port: configuration.port,
            security: match configuration.security {
                Security::Apple => config::Security::Apple,
                Security::VeNCrypt => config::Security::VeNCrypt,
                Security::Tls => config::Security::Tls,
            },
            trusted_server_key: configuration.trusted_server_key,
            credentials: config::Credentials {
                username: configuration.username,
                password: configuration.password.into(),
            },
            tls,
            connect_timeout: Duration::from_millis(u64::from(configuration.connect_timeout_ms)),
            message_timeout: Duration::from_millis(u64::from(configuration.message_timeout_ms)),
        };
        config.validate()?;
        let runtime = Builder::new_multi_thread()
            .worker_threads(2)
            .max_blocking_threads(2)
            .enable_all()
            .thread_name("remote-core")
            .build()
            .map_err(|_| Failure::Worker)?;
        let (session, events) = {
            let _guard = runtime.enter();
            Session::start_with_desktop(
                config,
                configuration.initial_desktop.map(|size| model::Size {
                    width: size.width,
                    height: size.height,
                }),
            )?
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
            Command::Resize { width, height } => {
                model::Command::Resize(model::Size { width, height })
            }
            Command::ResizeRetina { logical_size } => model::Command::ResizeRetina {
                logical_size: model::Size {
                    width: logical_size.width,
                    height: logical_size.height,
                },
            },
            Command::Refresh => model::Command::Refresh,
            Command::ReleaseInput => model::Command::ReleaseInput,
            Command::Finish => model::Command::Finish,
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
        let receiver = self
            .events
            .lock()
            .map_err(|_| Failure::Worker)?
            .take()
            .ok_or(Failure::Busy)?;
        let mut lease = ReceiverLease {
            owner: Arc::clone(&self.events),
            receiver: Some(receiver),
        };
        let event = lease
            .receiver
            .as_mut()
            .ok_or(Failure::Worker)?
            .recv()
            .await
            .ok_or(Failure::Closed)?;
        Ok(match event {
            model::Event::DesktopGeometry {
                size,
                can_resize,
                requested,
            } => Event::DesktopGeometry {
                width: size.width,
                height: size.height,
                can_resize,
                requested: requested.map(|s| DesktopSize {
                    width: s.width,
                    height: s.height,
                }),
            },
            model::Event::MediaClock {
                ssrc,
                rtp_timestamp,
                ntp_timestamp,
            } => Event::MediaClock {
                ssrc,
                rtp_timestamp,
                ntp_timestamp,
            },
            model::Event::MediaStarted {
                size,
                tiles,
                can_resize,
                playback,
            } => Event::MediaStarted {
                width: size.width,
                height: size.height,
                tiles,
                can_resize,
                playback: Arc::new(Playback { inner: playback }),
            },
            model::Event::MediaPackets { kind, packets } => Event::MediaPackets {
                kind: match kind {
                    model::MediaKind::Audio => MediaKind::Audio,
                    model::MediaKind::Video => MediaKind::Video,
                },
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

#[derive(uniffi::Object)]
pub struct Discovery {
    runtime: Option<Runtime>,
}

#[uniffi::export]
impl Discovery {
    #[uniffi::constructor]
    pub fn new() -> Result<Arc<Self>, Failure> {
        let runtime = Builder::new_multi_thread()
            .worker_threads(1)
            .enable_all()
            .thread_name("remote-discovery")
            .build()
            .map_err(|_| Failure::Worker)?;
        Ok(Arc::new(Self {
            runtime: Some(runtime),
        }))
    }

    pub fn start_upnp(self: Arc<Self>) -> Result<Arc<DiscoverySearch>, Failure> {
        let runtime = self.runtime.as_ref().ok_or(Failure::Worker)?;
        // At most 64 discovered endpoints and one terminal error.
        let (tx, rx) = mpsc::channel(65);
        let task = runtime.spawn(async move {
            let result = vnc_core::discovery::search(|c| {
                let _ = tx.try_send(Ok(Computer {
                    name: c.name,
                    host: c.host,
                    port: c.port,
                }));
            })
            .await;
            if let Err(error) = result {
                let _ = tx.send(Err(error.into())).await;
            }
        });
        Ok(Arc::new(DiscoverySearch {
            _discovery: self,
            results: tokio::sync::Mutex::new(rx),
            task,
        }))
    }

    pub async fn discover_upnp(&self) -> Result<Vec<Computer>, Failure> {
        let task = self
            .runtime
            .as_ref()
            .ok_or(Failure::Worker)?
            .spawn(vnc_core::discovery::discover_upnp());
        let computers = tokio_util::task::AbortOnDropHandle::new(task)
            .await
            .map_err(|_| Failure::Worker)??;
        Ok(computers
            .into_iter()
            .map(|computer| Computer {
                name: computer.name,
                host: computer.host,
                port: computer.port,
            })
            .collect())
    }
}

#[derive(uniffi::Object)]
pub struct DiscoverySearch {
    _discovery: Arc<Discovery>,
    results: tokio::sync::Mutex<mpsc::Receiver<Result<Computer, Failure>>>,
    task: tokio::task::JoinHandle<()>,
}

#[uniffi::export]
impl DiscoverySearch {
    pub async fn next_computer(&self) -> Result<Option<Computer>, Failure> {
        self.results.lock().await.recv().await.transpose()
    }
    pub fn cancel(&self) {
        self.task.abort();
    }
}

impl Drop for DiscoverySearch {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Drop for Discovery {
    fn drop(&mut self) {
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
