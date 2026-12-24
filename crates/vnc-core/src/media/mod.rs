//! Native macOS High Performance media on the authenticated control peer.
//! Wire-format references and the pinned upstream revision are in THIRD_PARTY_NOTICES.md.
mod feedback;
mod offer;
mod profile;
mod receiver;
mod reception;
mod reorder;

use std::{net::SocketAddr, sync::Arc, time::Duration};

use bytes::BufMut;
use socket2::{Domain, Protocol, Socket, Type};
use tokio::{net::UdpSocket, sync::mpsc, task::JoinSet, time};
use zeroize::Zeroizing;

use crate::{
    error::Error,
    model::{ConnectionState, Event, MediaKind, Size},
    protocol::message::{ServerMessage, Status, UpdateRequest},
};
use offer::{MediaKeys, Offer};
use profile::{PathSample, ProfileSelection};

use receiver::{Handoff, MediaSocket, Receiver};

// Empty RTCP Receiver Report (version 2, PT 201, length one, SSRC zero).
const KEEPALIVE: [u8; 8] = [128, 201, 0, 1, 0, 0, 0, 0];

/// Command 33 names the viewer and the server messages it accepts.
pub(crate) struct ViewerInfo;

impl ViewerInfo {
    const VERSION: u16 = 1;
    const APPLICATION_ID: u32 = 2;
    /// Major, minor and patch.
    const APPLICATION_VERSION: [u32; 3] = [1, 0, 0];
    const OS_VERSION: [u32; 3] = [27, 0, 0];

    pub(crate) fn encode(&self) -> Vec<u8> {
        const PAYLOAD_BYTES: u16 = 62;
        // One bit for each message type, most significant bit first.
        let mut accepted = [0_u8; 32];
        for message in ServerMessage::ALL {
            let bit = usize::from(message as u8);
            accepted[bit / 8] |= 0x80 >> (bit % 8);
        }
        let mut data = Vec::with_capacity(4 + usize::from(PAYLOAD_BYTES));
        data.put_u8(crate::apple::AppleCommand::ViewerInfo.id());
        data.put_u8(0);
        data.put_u16(PAYLOAD_BYTES);
        data.put_u16(Self::VERSION);
        data.put_u32(Self::APPLICATION_ID);
        for part in Self::APPLICATION_VERSION
            .into_iter()
            .chain(Self::OS_VERSION)
        {
            data.put_u32(part);
        }
        data.put_slice(&accepted);
        data
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Presentation {
    AwaitingPicture,
    RestartRequested,
    Playing,
}

/// An acknowledgement may arrive before the first port announcement. Keep
/// that distinction when deciding whether a repeated port offer is a retry.
#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum Negotiation {
    #[default]
    AwaitingPorts,
    Occupied,
    Renewing,
    Offered([u16; 2]),
    Acknowledged(Option<[u16; 2]>),
}

impl Negotiation {
    fn ports(self) -> Option<[u16; 2]> {
        match self {
            Self::AwaitingPorts | Self::Occupied | Self::Renewing => None,
            Self::Offered(ports) => Some(ports),
            Self::Acknowledged(ports) => ports,
        }
    }

    fn answered(self) -> bool {
        matches!(self, Self::Acknowledged(_))
    }

    fn waiting(self) -> bool {
        matches!(self, Self::Occupied | Self::Renewing)
    }
}

/// What the session has to do for its media.
pub(crate) enum MediaRequest {
    Send(Zeroizing<Vec<u8>>),
    /// The path cannot carry HDR, for which the Mac has no lower range.
    StopHdr,
}

/// High dynamic range of the current video stream.
#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum Hdr {
    #[default]
    Off,
    On,
    /// The viewer has to ask for a standard display. Report this only once.
    Unsustained,
}

pub(crate) struct Media {
    visibility: tokio::sync::watch::Receiver<bool>,
    peer: SocketAddr,
    tasks: JoinSet<Result<(MediaKind, MediaSocket), Error>>,
    handoff: Handoff,
    pending_offer: Option<Offer>,
    negotiation: Negotiation,
    renewals: u8,
    selection: ProfileSelection,
    path: Option<mpsc::Receiver<PathSample>>,
    startup_timeout: Duration,
    deadline: time::Instant,
    display: tokio::sync::watch::Receiver<bool>,
    recovery_at: time::Instant,
    presentation: Presentation,
    can_resize: bool,
    hdr: Hdr,
}

impl Media {
    pub(crate) fn new(
        peer: SocketAddr,
        startup_timeout: Duration,
        visibility: tokio::sync::watch::Receiver<bool>,
    ) -> Self {
        Self {
            visibility,
            peer,
            tasks: JoinSet::new(),
            handoff: Handoff::default(),
            pending_offer: None,
            negotiation: Negotiation::AwaitingPorts,
            renewals: 0,
            selection: ProfileSelection::new(time::Instant::now()),
            path: None,
            startup_timeout,
            deadline: time::Instant::now() + startup_timeout,
            display: tokio::sync::watch::channel(false).1,
            recovery_at: time::Instant::now(),
            presentation: Presentation::AwaitingPicture,
            can_resize: false,
            hdr: Hdr::Off,
        }
    }

    pub(crate) fn set_resize_capability(&mut self, supported: bool) {
        self.can_resize = supported;
    }

    pub(crate) fn waiting_for_media(&self) -> bool {
        self.negotiation.waiting()
    }

    /// The Mac sends periodic status over the encrypted TCP stream. A status
    /// gives us an opportunity to ask again, never permission to use a stream.
    /// Only one request may be outstanding as replies have no transaction ID.
    pub(crate) fn on_status(
        &mut self,
        status: Status,
        size: Size,
    ) -> Result<Option<Zeroizing<Vec<u8>>>, Error> {
        if status != Status::Alive
            || self.negotiation != Negotiation::Occupied
            || !*self.visibility.borrow()
        {
            return Ok(None);
        }
        let mut request = crate::protocol::media_encodings()?;
        let update = UpdateRequest {
            size,
            incremental: false,
        };
        request.extend_from_slice(&update.encode());
        self.negotiation = Negotiation::Renewing;
        self.deadline = time::Instant::now() + self.startup_timeout;
        self.renewals += 1;
        tracing::debug!(event = "vnc_media_requested_again", attempt = self.renewals);
        Ok(Some(Zeroizing::new(request)))
    }

    pub(crate) async fn negotiate(
        &mut self,
        body: &[u8],
        size: Size,
        events: &mpsc::Sender<Event>,
    ) -> Result<Option<Zeroizing<Vec<u8>>>, Error> {
        let word = |offset| {
            body.get(offset..offset + 2)
                .and_then(|s| <[u8; 2]>::try_from(s).ok())
                .map(u16::from_be_bytes)
                .ok_or(Error::InvalidMessage)
        };
        // A Mac can reply to the first media request with a refusal instead of
        // a port offer. Both records carry a 1 in the second header word.
        const REFUSAL: u16 = 3;
        const PORT_OFFER: u16 = 1;
        const CONFIGURATION_ANSWER: u16 = 2;
        if word(0)? == REFUSAL {
            if word(2)? != PORT_OFFER {
                return Err(Error::Unsupported);
            }
            if body.len() != 16 {
                return Err(Error::InvalidMessage);
            }
            if body[8..12] == 1_u32.to_be_bytes() && body[12..16] == 1_u32.to_be_bytes() {
                // Bound work even if a peer sends a continuous sequence of
                // statuses and refusals. Never infer release from this count.
                const MAX_RENEWALS: u8 = 90;
                if self.renewals >= MAX_RENEWALS || self.negotiation.ports().is_some() {
                    return Err(Error::MediaInUse);
                }
                if !self.negotiation.waiting() {
                    events
                        .send(Event::State(ConnectionState::WaitingForMedia))
                        .await
                        .map_err(|_| Error::Closed)?;
                    tracing::info!(event = "vnc_waiting_for_media");
                }
                if self.negotiation != Negotiation::Occupied {
                    self.deadline = time::Instant::now() + self.startup_timeout;
                    self.negotiation = Negotiation::Occupied;
                }
                return Ok(None);
            }
            return Err(Error::MediaUnavailable);
        }
        let kind = word(2)?;
        tracing::debug!(event = "vnc_media_negotiation", kind);
        match kind {
            CONFIGURATION_ANSWER => {
                if self.negotiation.waiting() {
                    return Err(Error::InvalidMessage);
                }
                if word(8)? == 0 || word(10)? == 0 {
                    if self.pending_offer.take().is_some() {
                        self.handoff.staging.send_replace(false);
                        self.selection.rejected(time::Instant::now());
                        tracing::info!(event = "vnc_media_profile_declined");
                        return Ok(None);
                    }
                    return Err(Error::Unsupported);
                }
                if let Some(offer) = self.pending_offer.take() {
                    let ports = self.negotiation.ports().ok_or(Error::InvalidMessage)?;
                    let mode = self.selection.begin_offer(time::Instant::now());
                    self.start_streams(ports, size, events, offer.keys).await?;
                    tracing::info!(event = "vnc_media_profile_accepted", ?mode);
                }
                self.negotiation = Negotiation::Acknowledged(self.negotiation.ports());
                Ok(Some(Zeroizing::new(ViewerInfo.encode())))
            }
            PORT_OFFER => {
                let ports = [word(8)?, word(14)?];
                if self.negotiation == Negotiation::Offered(ports) {
                    return Ok(None);
                }
                self.pending_offer = None;
                self.handoff.staging.send_replace(false);
                if ports[0] < 1024 || ports[1] < 1024 || ports[0] == ports[1] {
                    return Err(Error::InvalidMessage);
                }
                // The renderer accepts a complete HEVC picture. Advertise one
                // source, including when connecting to a large physical screen.
                let tiles = 1;
                // The flags of the video stream follow its port. An older Mac
                // leaves them out.
                const HDR: u16 = 2;
                self.hdr = if word(18).is_ok_and(|flags| flags & HDR != 0) {
                    Hdr::On
                } else {
                    Hdr::Off
                };
                let now = time::Instant::now();
                let mode = if self.hdr == Hdr::On {
                    // The Mac leaves an HDR offer in the lower range unanswered.
                    self.selection.begin_full_offer()
                } else {
                    self.selection.begin_offer(now)
                };
                let offer = Offer::new(tiles, mode, self.hdr == Hdr::On)?;
                tracing::debug!(
                    event = "vnc_media_offer",
                    ?mode,
                    hdr = self.hdr == Hdr::On,
                    audio_port = ports[0],
                    video_port = ports[1]
                );
                self.negotiation = Negotiation::Offered(ports);
                self.start_streams(ports, size, events, offer.keys).await?;
                Ok(Some(offer.message))
            }
            _ => Err(Error::Unsupported),
        }
    }

    async fn start_streams(
        &mut self,
        ports: [u16; 2],
        size: Size,
        events: &mpsc::Sender<Event>,
        keys: MediaKeys,
    ) -> Result<(), Error> {
        self.handoff.accepted.cancel();
        let mut previous = [None, None];
        while let Some(result) = self.tasks.join_next().await {
            let (kind, input) = match result.map_err(|_| Error::Worker)? {
                Ok(stream) => stream,
                Err(error) => {
                    tracing::debug!(event = "retired_media_receiver", category = %error);
                    continue;
                }
            };
            let index = usize::from(kind == MediaKind::Video);
            if input
                .socket
                .peer_addr()
                .is_ok_and(|addr| addr.port() == ports[index])
            {
                previous[index] = Some(input);
            }
        }
        self.handoff = Handoff::default();
        self.display = self.handoff.playback.displayed.subscribe();
        events
            .send(Event::MediaStarted {
                size,
                tiles: 1,
                can_resize: self.can_resize,
                hdr: self.hdr == Hdr::On,
                playback: Arc::clone(&self.handoff.playback),
            })
            .await
            .map_err(|_| Error::Closed)?;
        if self.presentation == Presentation::Playing {
            self.presentation = Presentation::AwaitingPicture;
        }
        self.deadline = time::Instant::now() + self.startup_timeout;
        self.recovery_at = time::Instant::now() + Duration::from_secs(1);
        let (path_tx, path_rx) = mpsc::channel(1);
        self.path = Some(path_rx);
        for ((previous, port), (keys, kind)) in previous.into_iter().zip(ports).zip([
            (keys.audio, MediaKind::Audio),
            (keys.video, MediaKind::Video),
        ]) {
            let input = match previous {
                Some(input) => input,
                None => MediaSocket::new(self.socket(port).await?)?,
            };
            let stream = Receiver::new(input, keys, kind)?;
            let path = (kind == MediaKind::Video).then(|| path_tx.clone());
            self.tasks.spawn(stream.run(
                events.clone(),
                path,
                self.handoff.clone(),
                self.visibility.clone(),
            ));
        }
        Ok(())
    }

    /// The next video cannot be HDR. The session replaces the display.
    fn stop_hdr(&mut self) -> MediaRequest {
        self.hdr = Hdr::Unsustained;
        self.deadline = time::Instant::now() + self.startup_timeout;
        tracing::info!(event = "vnc_hdr_unsustained");
        MediaRequest::StopHdr
    }

    pub(crate) async fn next_request(&mut self) -> Result<MediaRequest, Error> {
        loop {
            let started = self.path.is_some();
            let visible = *self.visibility.borrow();
            let sample = async {
                match &mut self.path {
                    Some(rx) => rx.recv().await,
                    None => std::future::pending().await,
                }
            };
            tokio::select! {
                biased;
                changed = self.visibility.changed() => {
                    changed.map_err(|_| Error::Closed)?;
                    if *self.visibility.borrow_and_update() {
                        let now = time::Instant::now();
                        self.deadline = now + self.startup_timeout;
                        self.recovery_at = now + Duration::from_secs(1);
                        self.presentation = Presentation::AwaitingPicture;
                        if started {
                            self.handoff.playback.request_keyframe();
                        }
                    }
                }
                value = sample, if visible && self.presentation == Presentation::Playing && self.negotiation.answered() => {
                    let value = value.ok_or(Error::Worker)?;
                    if value.is_recent(time::Instant::now()) && let Some(mode) = self.selection.observe(value) {
                        if self.hdr == Hdr::On {
                            return Ok(self.stop_hdr());
                        }
                        tracing::info!(event = "vnc_media_profile_requested", ?mode);

                        // Answers carry no transaction ID. Retain exactly one key set until
                        // the answer or a replacement server offer arrives. A late quality
                        // change must not tear down working video or the input connection.
                        return self.configuration_offer(mode).map(MediaRequest::Send);
                    }
                }
                () = time::sleep_until(self.deadline), if visible && self.presentation != Presentation::Playing => {
                    if self.negotiation.waiting() {
                        return Err(Error::MediaInUse);
                    }
                    if self.hdr == Hdr::On {
                        return Ok(self.stop_hdr());
                    }
                    if self.presentation == Presentation::RestartRequested || !self.negotiation.answered() {
                        return Err(Error::MediaUnavailable);
                    }
                    self.presentation = Presentation::RestartRequested;
                    self.deadline = time::Instant::now() + self.startup_timeout;
                    tracing::info!(event = "vnc_media_restart_requested");
                    // SetEncryption would rotate the TCP record cipher. Renegotiate
                    // only the two UDP streams. Reuse an outstanding offer verbatim
                    // because the answer has no transaction identifier.
                    return self
                        .configuration_offer(self.selection.current())
                        .map(MediaRequest::Send);
                }
                result = self.display.changed(), if started => {
                    result.map_err(|_| Error::Closed)?;
                    if *self.display.borrow_and_update() {
                        self.presentation = Presentation::Playing;
                    } else {
                        if self.presentation == Presentation::Playing {
                            self.presentation = Presentation::AwaitingPicture;
                        }
                        self.deadline = time::Instant::now() + self.startup_timeout;
                        self.recovery_at = time::Instant::now() + Duration::from_secs(1);
                    }
                }
                () = time::sleep_until(self.recovery_at), if visible && self.presentation != Presentation::Playing && started => {
                    self.handoff.playback.recovery.notify_one();
                    self.recovery_at = time::Instant::now() + Duration::from_secs(1);
                }
                result = self.tasks.join_next(), if !self.tasks.is_empty() => {
                    return Err(match result {
                        Some(Ok(Err(error))) => error,
                        _ => Error::Worker,
                    });
                }
            }
        }
    }

    fn configuration_offer(
        &mut self,
        mode: profile::ScreenMode,
    ) -> Result<Zeroizing<Vec<u8>>, Error> {
        if self.pending_offer.is_none() {
            self.pending_offer = Some(Offer::new(1, mode, self.hdr != Hdr::Off)?);
            self.handoff.staging.send_replace(true);
        }
        self.pending_offer
            .as_ref()
            .map(|offer| offer.message.clone())
            .ok_or(Error::Worker)
    }

    async fn socket(&self, port: u16) -> Result<UdpSocket, Error> {
        let mut peer = self.peer;
        peer.set_port(port);
        let domain = Domain::for_address(peer);
        let raw = Socket::new(domain, Type::DGRAM, Some(Protocol::UDP))?;
        raw.set_nonblocking(true)?;
        raw.set_reuse_address(true)?;
        #[cfg(unix)]
        raw.set_reuse_port(true)?;
        raw.set_recv_buffer_size(4 * 1024 * 1024)
            .or_else(|_| raw.set_recv_buffer_size(1024 * 1024))?;
        let local = SocketAddr::new(
            if peer.is_ipv4() {
                std::net::Ipv4Addr::UNSPECIFIED.into()
            } else {
                std::net::Ipv6Addr::UNSPECIFIED.into()
            },
            port,
        );
        raw.bind(&local.into())?;
        let socket = UdpSocket::from_std(raw.into())?;
        socket.connect(peer).await?;
        socket.send(&KEEPALIVE).await?;
        Ok(socket)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn unanswered_quality_offer_keeps_the_active_stream_and_late_answer_keys()
    -> Result<(), Error> {
        let (_visibility, visible) = tokio::sync::watch::channel(true);
        let mut media = Media::new(
            SocketAddr::from(([127, 0, 0, 1], 5900)),
            Duration::ZERO,
            visible,
        );
        let (_samples, path) = mpsc::channel(1);
        media.path = Some(path);
        media.display = media.handoff.playback.displayed.subscribe();
        media.presentation = Presentation::Playing;
        media.negotiation = Negotiation::Acknowledged(None);
        media.configuration_offer(profile::ScreenMode::Full)?;
        assert!(
            time::timeout(Duration::from_millis(10), media.next_request())
                .await
                .is_err()
        );
        assert!(media.pending_offer.is_some());
        Ok(())
    }

    #[tokio::test]
    async fn background_time_does_not_exhaust_the_media_startup_budget()
    -> Result<(), Box<dyn std::error::Error>> {
        let (visibility, visible) = tokio::sync::watch::channel(false);
        let budget = Duration::from_millis(30);
        let mut media = Media::new(SocketAddr::from(([127, 0, 0, 1], 5900)), budget, visible);
        media.negotiation = Negotiation::Acknowledged(None);
        assert!(
            time::timeout(budget * 2, media.next_request())
                .await
                .is_err()
        );
        visibility.send_replace(true);
        assert!(
            time::timeout(Duration::from_millis(5), media.next_request())
                .await
                .is_err()
        );
        assert!(matches!(
            time::timeout(budget * 4, media.next_request()).await??,
            MediaRequest::Send(offer) if offer[0] == 28
        ));
        Ok(())
    }

    #[tokio::test]
    async fn missing_video_requests_one_new_stream_on_the_same_connection() -> Result<(), Error> {
        let (_visibility, visible) = tokio::sync::watch::channel(true);
        let mut media = Media::new(
            SocketAddr::from(([127, 0, 0, 1], 5900)),
            Duration::ZERO,
            visible,
        );
        media.negotiation = Negotiation::Acknowledged(None);
        let outstanding = media.configuration_offer(profile::ScreenMode::Full)?;
        assert_eq!(outstanding[0], 28);
        assert!(matches!(
            media.next_request().await?,
            MediaRequest::Send(recovery) if recovery == outstanding
        ));
        assert!(matches!(
            media.next_request().await,
            Err(Error::MediaUnavailable)
        ));
        Ok(())
    }

    #[tokio::test]
    async fn hdr_without_pictures_is_given_up_once_before_the_stream_restarts() -> Result<(), Error>
    {
        let (_visibility, visible) = tokio::sync::watch::channel(true);
        let mut media = Media::new(
            SocketAddr::from(([127, 0, 0, 1], 5900)),
            Duration::ZERO,
            visible,
        );
        media.negotiation = Negotiation::Acknowledged(None);
        media.hdr = Hdr::On;
        assert!(matches!(media.next_request().await?, MediaRequest::StopHdr));
        assert!(matches!(media.next_request().await?, MediaRequest::Send(_)));
        assert!(matches!(
            media.next_request().await,
            Err(Error::MediaUnavailable)
        ));
        Ok(())
    }

    #[tokio::test]
    async fn media_refusals_do_not_open_ports_or_start_playback() -> Result<(), Error> {
        let (_visibility, visible) = tokio::sync::watch::channel(true);
        let mut media = Media::new(
            SocketAddr::from(([127, 0, 0, 1], 5900)),
            Duration::from_secs(5),
            visible,
        );
        let (events, mut output) = mpsc::channel(2);
        let size = Size {
            width: 632,
            height: 430,
        };
        let mut refusal = [0, 3, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1];
        assert!(media.negotiate(&refusal, size, &events).await?.is_none());
        assert!(matches!(
            output.try_recv(),
            Ok(Event::State(ConnectionState::WaitingForMedia))
        ));
        refusal[15] = 2;
        assert!(matches!(
            media.negotiate(&refusal, size, &events).await,
            Err(Error::MediaUnavailable)
        ));
        assert!(matches!(
            media.negotiate(&refusal[..15], size, &events).await,
            Err(Error::InvalidMessage)
        ));
        assert!(media.tasks.is_empty());
        assert!(media.negotiation == Negotiation::Occupied);
        assert!(matches!(
            output.try_recv(),
            Err(mpsc::error::TryRecvError::Empty)
        ));
        Ok(())
    }

    #[tokio::test]
    async fn status_only_renews_one_visible_occupied_request_at_a_time() -> Result<(), Error> {
        let (visibility, visible) = tokio::sync::watch::channel(true);
        let mut media = Media::new(
            SocketAddr::from(([127, 0, 0, 1], 5900)),
            Duration::from_secs(5),
            visible,
        );
        let (events, mut output) = mpsc::channel(2);
        let size = Size {
            width: 1300,
            height: 920,
        };
        let busy = [0, 3, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1];
        assert!(media.on_status(Status::from_code(4), size)?.is_none());
        assert!(media.negotiate(&busy, size, &events).await?.is_none());
        assert!(matches!(
            output.try_recv(),
            Ok(Event::State(ConnectionState::WaitingForMedia))
        ));
        visibility.send_replace(false);
        assert!(media.on_status(Status::from_code(12), size)?.is_none());
        visibility.send_replace(true);
        for code in [2, 17, u16::MAX] {
            let status = Status::from_code(code);
            assert!(media.on_status(status, size)?.is_none());
        }
        for _ in 1..90 {
            assert!(media.on_status(Status::from_code(4), size)?.is_some());
            assert!(media.on_status(Status::from_code(4), size)?.is_none());
            assert!(media.negotiate(&busy, size, &events).await?.is_none());
        }
        assert!(media.on_status(Status::from_code(12), size)?.is_some());
        assert!(matches!(
            media.negotiate(&busy, size, &events).await,
            Err(Error::MediaInUse)
        ));
        assert!(output.is_empty());
        assert!(media.tasks.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn no_status_does_not_create_another_login_or_assume_availability() -> Result<(), Error> {
        let (_visibility, visible) = tokio::sync::watch::channel(true);
        let mut media = Media::new(
            SocketAddr::from(([127, 0, 0, 1], 5900)),
            Duration::ZERO,
            visible,
        );
        media.negotiation = Negotiation::Occupied;
        assert!(matches!(media.next_request().await, Err(Error::MediaInUse)));
        assert!(media.tasks.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn rejects_invalid_or_shared_media_ports_before_opening_sockets() -> Result<(), Error> {
        let (_visibility, visible) = tokio::sync::watch::channel(true);
        let mut media = Media::new(
            SocketAddr::from(([127, 0, 0, 1], 5900)),
            Duration::from_secs(5),
            visible,
        );
        let (tx, _rx) = mpsc::channel(2);
        let size = Size {
            width: 1024,
            height: 768,
        };
        for body in [
            &[0, 0, 0, 1][..],
            &[0, 0, 0, 1, 0, 0, 0, 0, 0, 80, 0, 0, 0, 0, 0, 80],
            &[0, 0, 0, 2],
        ] {
            assert!(media.negotiate(body, size, &tx).await.is_err());
        }
        assert!(media.tasks.is_empty());
        Ok(())
    }
}
