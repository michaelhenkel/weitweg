use std::{sync::Arc, time::Duration};

use tokio::{
    sync::{mpsc, watch},
    time::{sleep, timeout},
};
use tokio_util::sync::CancellationToken;

use crate::{
    config::Config,
    error::Error,
    model::{Command, ConnectionState, DisplayMode, Event},
    protocol::{self, WriteCommand},
    transport,
};

/// A session owns the socket tasks. Dropping the handle cancels the connection.
pub struct Session {
    visible: watch::Sender<bool>,
    commands: mpsc::Sender<WriteCommand>,
    input: Arc<crate::input::InputQueue>,
    cancellation: CancellationToken,
}

impl Session {
    /// Call from a Tokio runtime. Event capacity bounds native rendering lag.
    pub fn start(config: Config) -> Result<(Self, mpsc::Receiver<Event>), Error> {
        Self::start_with_desktop(config, None)
    }

    /// Request the initial pane size when the Mac advertises a native virtual display.
    pub fn start_with_desktop(
        config: Config,
        initial: Option<crate::model::Size>,
    ) -> Result<(Self, mpsc::Receiver<Event>), Error> {
        Self::start_with_mode(
            config,
            initial.map(|logical_size| DisplayMode {
                logical_size,
                retina: false,
            }),
        )
    }

    /// Configure logical size and backing density before subscribing to native media.
    pub fn start_with_mode(
        config: Config,
        initial: Option<DisplayMode>,
    ) -> Result<(Self, mpsc::Receiver<Event>), Error> {
        if let Some(mode) = initial {
            mode.pixels()?;
        }
        let config = crate::config::ValidatedConfig::try_from(config)?;
        let runtime = tokio::runtime::Handle::try_current().map_err(|_| Error::Worker)?;
        if config.high_performance
            && let Some(mode) = initial
        {
            mode.logical_size.validate_apple_display()?;
        }
        let (commands, receiver) = mpsc::channel(128);
        let (events, updates) = mpsc::channel(2);
        let cancellation = CancellationToken::new();
        let token = cancellation.clone();
        let writer = commands.clone();
        let input = Arc::new(crate::input::InputQueue::default());
        let queued = input.clone();
        let (visible, visibility) = watch::channel(true);
        runtime.spawn(async move {
            tokio::select! {
                biased;
                () = token.cancelled() => {},
                result = run(config, receiver, writer, &events, &queued, initial, visibility) => {
                    if let Err(error) = result {
                        tracing::warn!(event = "vnc_connection_failed", category = %error, retryable = error.retryable());
                        let event = if let Error::TrustRequired { fingerprint } = error {
                            Event::TrustRequired { fingerprint }
                        } else {
                            Event::Failed(error)
                        };
                        tokio::select! {
                            () = token.cancelled() => {},
                            _ = events.send(event) => {},
                        }
                    }
                }
            }
            let disconnected = Event::State(ConnectionState::Disconnected);
            if token.is_cancelled() {
                let _ = events.try_send(disconnected);
            } else {
                tokio::select! {
                    () = token.cancelled() => {},
                    _ = events.send(disconnected) => {},
                }
            }
        });
        Ok((
            Self {
                visible,
                commands,
                input,
                cancellation,
            },
            updates,
        ))
    }

    /// Pause presentation feedback while preserving the authenticated transport.
    pub fn set_viewer_visible(&self, visible: bool) {
        self.visible
            .send_if_modified(|current| std::mem::replace(current, visible) != visible);
    }

    pub fn send(&self, command: Command) -> Result<(), Error> {
        match &command {
            Command::InsertText(text) if text.len() > 16 * 1024 => return Err(Error::Limit),
            Command::Clipboard(text) if text.len() > crate::model::MAX_TEXT_BYTES => {
                return Err(Error::Limit);
            }
            Command::Clipboard(text) if text.chars().any(|ch| u32::from(ch) > 255) => {
                return Err(Error::InvalidCommand);
            }
            Command::Resize(size) => {
                size.pixel_count()?;
            }
            Command::ResizeRetina { logical_size } => {
                logical_size.retina_pixels()?;
            }
            _ => {}
        }
        if self.commands.is_closed() || self.cancellation.is_cancelled() {
            return Err(Error::Closed);
        }
        self.input.push(command)
    }

    /// Flush delivered keys and buttons before explicitly closing the transport.
    pub async fn release_and_disconnect(&self) {
        let (done, flushed) = tokio::sync::oneshot::channel();
        let _ = timeout(Duration::from_millis(500), async {
            self.commands.send(WriteCommand::Close(done)).await.ok()?;
            flushed.await.ok()
        })
        .await;
        self.disconnect();
    }

    pub fn disconnect(&self) {
        self.cancellation.cancel();
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        self.disconnect();
    }
}

/// Consecutive recoverable outages share a retry budget until a session is stable.
#[derive(Default)]
struct RetryBudget {
    attempts: u32,
    media_attempts: usize,
}

impl RetryBudget {
    fn record_session(&mut self, connected: Duration) {
        if connected >= Duration::from_secs(30) {
            *self = Self::default();
        }
    }

    fn next(&mut self) -> Option<u32> {
        if self.attempts >= 3 {
            return None;
        }
        self.attempts += 1;
        Some(self.attempts)
    }

    fn next_media_delay(&mut self) -> Option<Duration> {
        // A previous viewer can still own the stream after its route disappears.
        // Give the host three minutes of backoff to release it.
        const DELAYS_SECS: [u64; 9] = [2, 4, 8, 16, 30, 30, 30, 30, 30];
        let seconds = *DELAYS_SECS.get(self.media_attempts)?;
        self.media_attempts += 1;
        Some(Duration::from_secs(seconds))
    }
}

async fn run(
    config: crate::config::ValidatedConfig,
    mut receiver: mpsc::Receiver<WriteCommand>,
    commands: mpsc::Sender<WriteCommand>,
    events: &mpsc::Sender<Event>,
    input: &crate::input::InputQueue,
    initial_desktop: Option<DisplayMode>,
    mut visibility: watch::Receiver<bool>,
) -> Result<(), Error> {
    events
        .send(Event::State(ConnectionState::Connecting))
        .await
        .map_err(|_| Error::Closed)?;
    let mut retries = RetryBudget::default();
    loop {
        visibility
            .wait_for(|visible| *visible)
            .await
            .map_err(|_| Error::Closed)?;
        let attempt = async {
            let mut connection = transport::connect(&config).await?;
            let apple = connection.apple.as_ref();
            let apple_capture = apple.is_some();
            let virtual_display = apple.is_some_and(|viewer| viewer.capabilities.virtual_display);
            let media_peer = apple.and_then(|viewer| viewer.capabilities.media_peer);
            let auto_updates = apple.is_some_and(|viewer| viewer.capabilities.auto_updates);
            let requested = initial_desktop.filter(|mode| {
                virtual_display
                    && media_peer.is_some()
                    && (mode.retina || Some(mode.logical_size) != connection.initial_size)
            });
            let size = timeout(config.message_timeout, async {
                if media_peer.is_some() {
                    let initial = connection.initial_size.ok_or(Error::InvalidMessage)?;
                    protocol::initialize_media(&mut connection.stream, initial, requested).await
                } else {
                    protocol::initialize(
                        &mut connection.stream,
                        connection.initial_size,
                        virtual_display,
                        config.pixel_format,
                    )
                    .await
                }
            })
            .await
            .map_err(|_| Error::Timeout)??;
            // Wire replies belong to the old socket. Honor a close queued during setup.
            while let Ok(command) = receiver.try_recv() {
                if let WriteCommand::Close(done) = command {
                    let _ = done.send(());
                    return Ok(());
                }
            }
            if !input.begin_connection(virtual_display)? {
                return Ok(());
            }
            events
                .send(Event::State(ConnectionState::Connected))
                .await
                .map_err(|_| Error::Closed)?;
            if media_peer.is_some() {
                events
                    .send(Event::DesktopGeometry {
                        size,
                        can_resize: virtual_display,
                        requested,
                    })
                    .await
                    .map_err(|_| Error::Closed)?;
            }
            tracing::info!(event = "vnc_connected");
            let (reader, writer) = tokio::io::split(connection.stream);
            let viewer = protocol::Viewer {
                visibility: visibility.clone(),
                pixel_format: config.pixel_format,
                apple: apple_capture,
                media_peer,
                virtual_display,
                auto_updates,
                finishing: CancellationToken::new(),
            };
            let connected_at = tokio::time::Instant::now();
            let read = protocol::read_loop(
                reader,
                size,
                commands.clone(),
                events,
                config.message_timeout,
                &viewer,
            );
            let write = protocol::write_loop(
                writer,
                &mut receiver,
                size,
                protocol::MessageDeadline::new(config.message_timeout, visibility.clone()),
                connection.apple,
                &viewer.finishing,
                input,
            );
            let result = tokio::select! {
                result = read => result,
                result = write => result,
            };
            if !matches!(result, Err(Error::MediaInUse)) {
                retries.record_session(connected_at.elapsed());
            }
            if viewer.finishing.is_cancelled() {
                Ok(())
            } else {
                result
            }
        }
        .await;
        match attempt {
            Err(Error::MediaInUse) => {
                let delay = retries.next_media_delay().ok_or(Error::MediaInUse)?;
                events
                    .send(Event::State(ConnectionState::WaitingForMedia))
                    .await
                    .map_err(|_| Error::Closed)?;
                tracing::info!(event = "vnc_waiting_for_media", ?delay);
                sleep(delay).await;
            }
            Err(error) if error.retryable() => {
                let Some(attempt) = retries.next() else {
                    return Err(error);
                };
                if let Error::Network(e) = &error {
                    tracing::debug!(event="vnc_retry_io",kind=?e.kind());
                }
                events
                    .send(Event::State(ConnectionState::Reconnecting))
                    .await
                    .map_err(|_| Error::Closed)?;
                tracing::info!(event = "vnc_reconnect_attempted", attempt, reason = %error);
                sleep(Duration::from_millis(250 * (1 << attempt))).await;
            }
            result => return result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn occupied_stream_retries_outlast_host_probes_and_remain_bounded() {
        let mut retries = RetryBudget::default();
        let delays: Vec<_> = std::iter::from_fn(|| retries.next_media_delay()).collect();
        assert_eq!(delays.len(), 9);
        assert_eq!(
            delays.into_iter().sum::<Duration>(),
            Duration::from_secs(180)
        );
        assert_eq!(retries.next(), Some(1));
        retries.record_session(Duration::from_secs(30));
        assert_eq!(retries.next_media_delay(), Some(Duration::from_secs(2)));
    }

    #[test]
    fn sustained_service_replenishes_retries_but_rapid_disconnects_do_not() {
        let mut retries = RetryBudget::default();
        for attempt in 1..=3 {
            assert_eq!(retries.next(), Some(attempt));
            retries.record_session(Duration::from_secs(1));
        }
        assert_eq!(retries.next(), None);
        retries.record_session(Duration::from_secs(30));
        assert_eq!(retries.next(), Some(1));
    }
}
