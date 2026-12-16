use std::{collections::VecDeque, time::Duration};
use tokio_util::sync::CancellationToken;

use bytes::Bytes;
use tokio::{
    net::UdpSocket,
    sync::{mpsc, watch},
    time::{self, MissedTickBehavior},
};
use webrtc_srtp::{
    context::Context,
    option::{srtcp_replay_protection, srtp_replay_protection},
    protection_profile::ProtectionProfile,
};
use zeroize::Zeroizing;

use super::{
    KEEPALIVE, feedback, offer::StreamKeys, profile::PathSample, reception::Reception,
    reorder::Reorder,
};
use crate::{
    error::Error,
    model::{Event, MediaKind},
};

const MAX_BATCH: usize = 32;

fn context(key: &[u8; 46]) -> Result<Context, Error> {
    Context::new(
        &key[..32],
        &key[32..],
        ProtectionProfile::Aes256CmHmacSha1_80,
        Some(srtp_replay_protection(4096)),
        Some(srtcp_replay_protection(128)),
    )
    .map_err(|_| Error::Security)
}

/// Keep the UDP binding and early encrypted datagrams across a media answer.
/// The Mac can send the new HEVC parameter sets before its TCP answer arrives.
pub(super) struct MediaSocket {
    pub(super) socket: UdpSocket,
    buffered: VecDeque<(Bytes, Option<time::Instant>)>,
    #[cfg(unix)]
    ancillary: Vec<u8>,
    last_video_packet: Option<time::Instant>,
}

impl MediaSocket {
    pub(super) fn new(socket: UdpSocket) -> std::io::Result<Self> {
        #[cfg(unix)]
        nix::sys::socket::setsockopt(&socket, nix::sys::socket::sockopt::ReceiveTimestamp, &true)?;
        Ok(Self {
            socket,
            buffered: VecDeque::new(),
            #[cfg(unix)]
            ancillary: nix::cmsg_space!(nix::sys::time::TimeVal),
            last_video_packet: None,
        })
    }

    fn copy_buffered(&mut self, dst: &mut [u8]) -> Option<(usize, Option<time::Instant>)> {
        let (packet, arrival) = self.buffered.pop_front()?;
        dst[..packet.len()].copy_from_slice(&packet);
        Some((packet.len(), arrival))
    }

    #[cfg(unix)]
    fn datagram(
        socket: &UdpSocket,
        ancillary: &mut [u8],
        dst: &mut [u8],
    ) -> std::io::Result<(usize, Option<time::Instant>)> {
        use nix::sys::{
            socket::{ControlMessageOwned, MsgFlags, recvmsg},
            time::TimeValLike,
        };
        use std::{
            io::IoSliceMut,
            os::fd::AsRawFd,
            time::{SystemTime, UNIX_EPOCH},
        };
        let mut slices = [IoSliceMut::new(dst)];
        let msg = recvmsg::<()>(
            socket.as_raw_fd(),
            &mut slices,
            Some(ancillary),
            MsgFlags::MSG_DONTWAIT,
        )?;
        let now = time::Instant::now();
        let wall = SystemTime::now();
        let arrival = msg.cmsgs()?.find_map(|item| {
            let ControlMessageOwned::ScmTimestamp(tv) = item else {
                return None;
            };
            let micros = u64::try_from(tv.num_microseconds()).ok()?;
            let age = wall
                .duration_since(UNIX_EPOCH.checked_add(Duration::from_micros(micros))?)
                .ok()?;
            (age < Duration::from_secs(5))
                .then(|| now.checked_sub(age))
                .flatten()
        });
        Ok((msg.bytes, arrival))
    }

    async fn recv(&mut self, dst: &mut [u8]) -> std::io::Result<(usize, Option<time::Instant>)> {
        if let Some(packet) = self.copy_buffered(dst) {
            return Ok(packet);
        }
        #[cfg(unix)]
        return self
            .socket
            .async_io(tokio::io::Interest::READABLE, || {
                Self::datagram(&self.socket, &mut self.ancillary, dst)
            })
            .await;
        #[cfg(not(unix))]
        Ok((self.socket.recv(dst).await?, None))
    }

    fn try_recv(&mut self, dst: &mut [u8]) -> std::io::Result<(usize, Option<time::Instant>)> {
        if let Some(packet) = self.copy_buffered(dst) {
            return Ok(packet);
        }
        #[cfg(unix)]
        return self.socket.try_io(tokio::io::Interest::READABLE, || {
            Self::datagram(&self.socket, &mut self.ancillary, dst)
        });
        #[cfg(not(unix))]
        Ok((self.socket.try_recv(dst)?, None))
    }
}

#[derive(Clone, Default)]
pub(super) struct Handoff {
    pub(super) playback: std::sync::Arc<crate::playback::Playback>,
    pub(super) staging: watch::Sender<bool>,
    pub(super) accepted: CancellationToken,
}

pub(super) struct Receiver {
    input: MediaSocket,
    early: VecDeque<(Bytes, Option<time::Instant>)>,
    early_bytes: usize,
    previous_generation_arrival: Option<time::Instant>,
    receive_key: Zeroizing<[u8; 46]>,
    outbound: Context,
    local_ssrc: u32,
    kind: MediaKind,
    sources: Vec<Source>,
    video_feedback: Option<feedback::VideoFeedback>,
}

struct Source {
    inbound: Context,
    ssrc: u32,
    reception: Reception,
    reorder: Reorder,
    recovery_needed: bool,
    last_recovery: Option<time::Instant>,
    fir_sequence: u8,
}

impl Receiver {
    pub(super) fn new(
        input: MediaSocket,
        keys: StreamKeys,
        kind: MediaKind,
    ) -> Result<Self, Error> {
        Ok(Self {
            previous_generation_arrival: input.last_video_packet,
            input,
            early: VecDeque::new(),
            early_bytes: 0,
            receive_key: keys.receive,
            outbound: context(&keys.send)?,
            local_ssrc: keys.ssrc,
            kind,
            sources: Vec::new(),
            video_feedback: (kind == MediaKind::Video).then(feedback::VideoFeedback::new),
        })
    }

    fn receive(
        &mut self,
        data: &[u8],
        clock: &mut Option<Event>,
        arrival: Option<time::Instant>,
    ) -> Option<Bytes> {
        if data.len() < 22 || data[0] >> 6 != 2 {
            return None;
        }
        let control = (192..=223).contains(&data[1]);
        let source_offset = if control { 4 } else { 8 };
        let ssrc = u32::from_be_bytes(data[source_offset..source_offset + 4].try_into().ok()?);
        // Isolate unauthenticated SSRCs. The SRTP library creates rollover
        // state before checking the MAC. Never allocate that state indefinitely.
        let decrypt = |cipher: &mut Context| {
            if control {
                cipher.decrypt_rtcp(data).ok()
            } else {
                cipher.decrypt_rtp(data).ok()
            }
        };
        let (source, packet) = match self.sources.iter().position(|s| s.ssrc == ssrc) {
            Some(index) => {
                let source = &mut self.sources[index];
                let packet = decrypt(&mut source.inbound)?;
                (source, packet)
            }
            None if self.sources.len() < 8 => {
                let mut cipher = context(&self.receive_key).ok()?;
                let packet = decrypt(&mut cipher)?;
                self.sources.push(Source {
                    ssrc,
                    inbound: cipher,
                    reception: Reception::default(),
                    reorder: Reorder::default(),
                    // A new decoder has no references, including after a live rekey.
                    recovery_needed: self.kind == MediaKind::Video,
                    last_recovery: None,
                    fir_sequence: 0,
                });
                (self.sources.last_mut()?, packet)
            }
            None => return None,
        };
        if control {
            if packet.get(1) == Some(&200) && packet.len() >= 20 {
                let ntp_timestamp = u64::from_be_bytes(packet[8..16].try_into().ok()?);
                let rtp_timestamp = u32::from_be_bytes(packet[16..20].try_into().ok()?);
                source
                    .reception
                    .sender_report(ntp_timestamp, time::Instant::now());
                *clock = Some(Event::MediaClock {
                    kind: self.kind,
                    ssrc,
                    rtp_timestamp,
                    ntp_timestamp,
                });
            }
            return None;
        }
        let sequence = u16::from_be_bytes([packet[2], packet[3]]);
        let timestamp = u32::from_be_bytes(packet[4..8].try_into().ok()?);
        let now = time::Instant::now();
        if let (Some(feedback), Some(arrival)) = (&mut self.video_feedback, arrival) {
            if let Some(previous) = self.previous_generation_arrival.take() {
                tracing::debug!(
                    event = "vnc_video_rekey_gap",
                    wire_gap_ms = arrival.saturating_duration_since(previous).as_millis() as u64,
                    reader_lag_ms = now.saturating_duration_since(arrival).as_millis() as u64,
                );
            }
            self.input.last_video_packet = Some(arrival);
            feedback.packet(ssrc, timestamp, data.len(), packet[1] & 0x80 != 0, arrival);
        }
        source.reception.packet(
            sequence,
            timestamp,
            self.kind.clock_rate_hz(),
            arrival.unwrap_or(now),
        );
        Some(packet)
    }

    async fn report(&mut self) -> Result<(), Error> {
        if self.sources.is_empty() {
            match self.input.socket.send(&KEEPALIVE).await {
                Err(e) if e.kind() != std::io::ErrorKind::ConnectionRefused => return Err(e.into()),
                _ => {}
            }
            // The UDP primer opens the route. Send the authenticated receiver
            // report below even when a silent sender has supplied no SSRC yet.
        }
        let mut rr = vec![
            128 + self.sources.len() as u8,
            201,
            0,
            (1 + 6 * self.sources.len()) as u8,
        ];
        rr.extend_from_slice(&self.local_ssrc.to_be_bytes());
        for source in &mut self.sources {
            source
                .reception
                .write_report(&mut rr, source.ssrc, time::Instant::now());
        }
        rr.extend_from_slice(&[129, 202, 0, 4]);
        rr.extend_from_slice(&self.local_ssrc.to_be_bytes());
        rr.extend_from_slice(&[1, 6, b'R', b'e', b'm', b'o', b't', b'e', 0, 0, 0, 0]);
        self.send_control(&rr).await
    }

    async fn send_control(&mut self, plaintext: &[u8]) -> Result<(), Error> {
        let packet = self
            .outbound
            .encrypt_rtcp(plaintext)
            .map_err(|_| Error::Security)?;
        match self.input.socket.send(&packet).await {
            Err(error) if error.kind() != std::io::ErrorKind::ConnectionRefused => {
                Err(error.into())
            }
            _ => Ok(()),
        }
    }

    async fn request_recovery(&mut self, now: time::Instant) -> Result<(), Error> {
        if self.kind != MediaKind::Video {
            return Ok(());
        }
        for index in 0..self.sources.len() {
            let source = &mut self.sources[index];
            let missing = source.reorder.retransmission(now);
            if !missing.is_empty() {
                let mut nack = Vec::with_capacity(12 + 4 * missing.len());
                nack.extend_from_slice(&[0x81, 205]);
                // Entries are bounded by the sequence window.
                nack.extend_from_slice(&(2 + missing.len() as u16).to_be_bytes());
                nack.extend_from_slice(&self.local_ssrc.to_be_bytes());
                nack.extend_from_slice(&source.ssrc.to_be_bytes());
                for (id, mask) in missing {
                    nack.extend_from_slice(&id.to_be_bytes());
                    nack.extend_from_slice(&mask.to_be_bytes());
                }
                self.send_control(&nack).await?;
            }
            let source = &mut self.sources[index];
            if !source.recovery_needed
                || source
                    .last_recovery
                    .is_some_and(|last| now - last < Duration::from_millis(350))
            {
                continue;
            }
            source.recovery_needed = false;
            source.last_recovery = Some(now);
            source.fir_sequence = source.fir_sequence.wrapping_add(1);
            // Reduced-size RTCP Full Intra Request (RFC 5104, section 4.3.1).
            let mut fir = [0; 20];
            fir[..4].copy_from_slice(&[132, 206, 0, 4]);
            fir[4..8].copy_from_slice(&self.local_ssrc.to_be_bytes());
            fir[12..16].copy_from_slice(&source.ssrc.to_be_bytes());
            fir[16] = source.fir_sequence;
            self.send_control(&fir).await?;
        }
        Ok(())
    }

    pub(super) async fn run(
        mut self,
        events: mpsc::Sender<Event>,
        path: Option<mpsc::Sender<PathSample>>,
        handoff: Handoff,
        visibility: watch::Receiver<bool>,
    ) -> Result<(MediaKind, MediaSocket), Error> {
        let mut staging = handoff.staging.subscribe();
        tokio::select! {
            biased;
            () = handoff.accepted.cancelled() => {
                if !staging.has_changed().unwrap_or(true) && *staging.borrow() {
                    self.input.buffered = self.early;
                } else {
                    self.input.buffered.clear();
                }
                Ok((self.kind, self.input))
            }
            result = self.receive_loop(events, &handoff.playback, path, &mut staging, &visibility) => {
                result?;
                Err(Error::Worker)
            }
        }
    }

    async fn receive_loop(
        &mut self,
        events: mpsc::Sender<Event>,
        playback: &crate::playback::Playback,
        path: Option<mpsc::Sender<PathSample>>,
        staging: &mut watch::Receiver<bool>,
        visibility: &watch::Receiver<bool>,
    ) -> Result<(), Error> {
        let mut buf = vec![0; 65_536];
        let mut report = time::interval(Duration::from_secs(1));
        report.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut rate_report = time::interval(feedback::INTERVAL);
        rate_report.set_missed_tick_behavior(MissedTickBehavior::Skip);
        loop {
            let interactive = self.kind == MediaKind::Video && playback.interactive();
            for source in &mut self.sources {
                source.reorder.set_interactive(interactive);
            }
            let gap = self
                .sources
                .iter()
                .filter_map(|s| s.reorder.deadline())
                .min();
            let gap_expired = async {
                match gap {
                    Some(at) => time::sleep_until(at).await,
                    None => std::future::pending().await,
                }
            };
            let first = tokio::select! {
                () = playback.interaction.notified(), if self.kind == MediaKind::Video => continue,
                () = playback.recovery.notified(), if self.kind == MediaKind::Video => {
                    for source in &mut self.sources { source.recovery_needed = true; }
                    self.request_recovery(time::Instant::now()).await?;
                    continue;
                }
                _ = rate_report.tick(), if self.video_feedback.as_ref().is_some_and(|feedback| feedback.active(time::Instant::now())) => {
                    let burst = self.sources.iter_mut().map(|s| s.reorder.take_burst_loss()).max().unwrap_or(0);
                    let now = time::Instant::now();
                    if let Some(feedback) = &mut self.video_feedback {
                        if let Some(path) = &path && let Some(sample) = feedback.path_sample(burst, now) {
                            // Never stall media for a superseded bandwidth observation.
                            let _ = path.try_send(sample);
                        }
                        if let Some(message) = feedback.report(self.local_ssrc, burst, now) {
                            self.send_control(&message).await?;
                        }
                    }
                    continue;
                }
                () = gap_expired => {
                    let now = time::Instant::now();
                    let mut packets = Vec::new();
                    for source in &mut self.sources {
                        source.recovery_needed |= source.reorder.flush_due(now, &mut packets);
                    }
                    self.request_recovery(now).await?;
                    if *visibility.borrow() && !packets.is_empty() {
                        events.send(Event::MediaPackets { kind: self.kind, packets })
                            .await.map_err(|_| Error::Closed)?;
                    }
                    continue;
                }
                _ = report.tick() => {
                    self.report().await?;
                    continue;
                }
                result = self.input.recv(&mut buf) => result,
            };
            let first = match first {
                Err(error) if error.kind() == std::io::ErrorKind::ConnectionRefused => {
                    continue;
                }
                result => result?,
            };
            let (packets, clock) = self.collect_batch(&mut buf, first, staging)?;
            self.request_recovery(time::Instant::now()).await?;
            if let Some(clock) = clock {
                events.send(clock).await.map_err(|_| Error::Closed)?;
            }
            // A hidden viewer draws nothing but can keep playing the Mac's sound.
            if self.kind == MediaKind::Video && !*visibility.borrow() {
                continue;
            }
            if self.kind == MediaKind::Video && packets.iter().any(|p| p[1] & 0x80 != 0) {
                playback.picture_received(time::Instant::now());
            }
            if !packets.is_empty() {
                events
                    .send(Event::MediaPackets {
                        kind: self.kind,
                        packets,
                    })
                    .await
                    .map_err(|_| Error::Closed)?;
            }
        }
    }

    fn collect_batch(
        &mut self,
        buffer: &mut [u8],
        first: (usize, Option<time::Instant>),
        staging: &mut watch::Receiver<bool>,
    ) -> Result<(Vec<Bytes>, Option<Event>), Error> {
        let mut packets = Vec::new();
        let mut clock = None;
        let capture = {
            let state = staging.borrow_and_update();
            if state.has_changed() {
                self.early.clear();
                self.early_bytes = 0;
            }
            *state
        };
        let (mut length, mut arrival) = first;
        for index in 0..MAX_BATCH {
            if let Some(packet) = self.receive(&buffer[..length], &mut clock, arrival) {
                if self.kind == MediaKind::Audio {
                    packets.push(packet);
                } else {
                    let seq = u16::from_be_bytes([packet[2], packet[3]]);
                    let id = u32::from_be_bytes(
                        packet[8..12]
                            .try_into()
                            .map_err(|_| Error::InvalidMessage)?,
                    );
                    if let Some(source) = self.sources.iter_mut().find(|s| s.ssrc == id) {
                        source.recovery_needed |=
                            source
                                .reorder
                                .push(seq, packet, time::Instant::now(), &mut packets);
                    }
                }
            } else if capture
                && self.early.len() < 2048
                && self.early_bytes + length <= 4 * 1024 * 1024
            {
                self.early
                    .push_back((Bytes::copy_from_slice(&buffer[..length]), arrival));
                self.early_bytes += length;
            }
            if index + 1 == MAX_BATCH {
                break;
            }
            match self.input.try_recv(buffer) {
                Ok(packet) => (length, arrival) = packet,
                Err(error)
                    if matches!(
                        error.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::ConnectionRefused
                    ) =>
                {
                    break;
                }
                Err(error) => return Err(error.into()),
            }
        }
        Ok((packets, clock))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    #[tokio::test]
    async fn queued_datagrams_keep_their_kernel_arrival_time()
    -> Result<(), Box<dyn std::error::Error>> {
        let server = UdpSocket::bind("127.0.0.1:0").await?;
        let client = UdpSocket::bind("127.0.0.1:0").await?;
        client.connect(server.local_addr()?).await?;
        let mut input = MediaSocket::new(client)?;
        server
            .send_to(b"timing", input.socket.local_addr()?)
            .await?;
        input.socket.readable().await?;
        let arrived_by = time::Instant::now();
        // Intentionally hold the consumer behind a ready socket.
        time::sleep(Duration::from_millis(20)).await;
        let mut packet = [0; 32];
        let (bytes, arrival) = input.recv(&mut packet).await?;
        assert_eq!(&packet[..bytes], b"timing");
        assert!(arrival.is_some_and(|t| t <= arrived_by + Duration::from_millis(1)));
        Ok(())
    }

    #[tokio::test]
    async fn silent_sender_receives_an_authenticated_empty_receiver_report()
    -> Result<(), Box<dyn std::error::Error>> {
        let peer = UdpSocket::bind("127.0.0.1:0").await?;
        let socket = UdpSocket::bind("127.0.0.1:0").await?;
        socket.connect(peer.local_addr()?).await?;
        peer.connect(socket.local_addr()?).await?;
        let keys = StreamKeys {
            ssrc: 42,
            send: Zeroizing::new([9; 46]),
            receive: Zeroizing::new([10; 46]),
        };
        let mut control = context(&keys.send)?;
        let mut receiver = Receiver::new(MediaSocket::new(socket)?, keys, MediaKind::Audio)?;
        receiver.report().await?;
        let mut packet = [0; 256];
        let primer = time::timeout(Duration::from_secs(1), peer.recv(&mut packet)).await??;
        assert_eq!(&packet[..primer], &KEEPALIVE[..]);
        let n = time::timeout(Duration::from_secs(1), peer.recv(&mut packet)).await??;
        let report = control.decrypt_rtcp(&packet[..n])?;
        assert_eq!(
            &report[..12],
            &[128, 201, 0, 1, 0, 0, 0, 42, 129, 202, 0, 4]
        );
        Ok(())
    }

    #[tokio::test]
    async fn hidden_viewer_keeps_receiving_sound_but_no_video()
    -> Result<(), Box<dyn std::error::Error>> {
        for kind in [MediaKind::Audio, MediaKind::Video] {
            let peer = UdpSocket::bind("127.0.0.1:0").await?;
            let socket = UdpSocket::bind("127.0.0.1:0").await?;
            socket.connect(peer.local_addr()?).await?;
            peer.connect(socket.local_addr()?).await?;
            let keys = StreamKeys {
                ssrc: 42,
                send: Zeroizing::new([9; 46]),
                receive: Zeroizing::new([10; 46]),
            };
            let mut sender = context(&keys.receive)?;
            let receiver = Receiver::new(MediaSocket::new(socket)?, keys, kind)?;
            let (send, mut events) = mpsc::channel(8);
            let (_visible, visibility) = watch::channel(false);
            let task = tokio::spawn(receiver.run(send, None, Handoff::default(), visibility));
            peer.send(&sender.encrypt_rtp(&[128, 96, 0, 1, 0, 0, 0, 9, 0, 0, 0, 8, 1])?)
                .await?;
            let received = time::timeout(Duration::from_millis(200), async {
                while let Some(event) = events.recv().await {
                    if matches!(event, Event::MediaPackets { .. }) {
                        return true;
                    }
                }
                false
            })
            .await
            .unwrap_or(false);
            assert_eq!(received, kind == MediaKind::Audio);
            task.abort();
        }
        Ok(())
    }

    #[tokio::test]
    async fn retransmission_repairs_an_encrypted_video_gap_before_decoder_delivery()
    -> Result<(), Box<dyn std::error::Error>> {
        let peer = UdpSocket::bind("127.0.0.1:0").await?;
        let socket = UdpSocket::bind("127.0.0.1:0").await?;
        socket.connect(peer.local_addr()?).await?;
        peer.connect(socket.local_addr()?).await?;
        let keys = StreamKeys {
            ssrc: 42,
            send: Zeroizing::new([9; 46]),
            receive: Zeroizing::new([10; 46]),
        };
        let mut sender = context(&keys.receive)?;
        let mut control = context(&keys.send)?;
        let receiver = Receiver::new(MediaSocket::new(socket)?, keys, MediaKind::Video)?;
        let (send, mut events) = mpsc::channel(8);
        let task =
            tokio::spawn(receiver.run(send, None, Handoff::default(), watch::channel(true).1));
        let result = time::timeout(Duration::from_secs(1), async {
            let mut packets = Vec::new();
            for seq in 1..=3 {
                packets.push(sender.encrypt_rtp(&[128, 96, 0, seq, 0, 0, 0, 9, 0, 0, 0, 8, seq])?);
            }
            peer.send(&packets[0]).await?;
            peer.send(&packets[2]).await?;
            let mut buf = [0; 256];
            loop {
                let len = peer.recv(&mut buf).await?;
                if len >= 22
                    && let Ok(nack) = control.decrypt_rtcp(&buf[..len])
                    && nack.get(1) == Some(&205)
                {
                    assert_eq!(
                        &nack[..],
                        &[129, 205, 0, 3, 0, 0, 0, 42, 0, 0, 0, 8, 0, 2, 0, 0]
                    );
                    break;
                }
            }
            peer.send(&packets[1]).await?;
            let mut delivered = Vec::new();
            while delivered.len() < 3 {
                let Some(Event::MediaPackets { packets, .. }) = events.recv().await else {
                    return Err(Error::Closed.into());
                };
                delivered.extend(packets.iter().map(|packet| packet[3]));
            }
            assert_eq!(delivered, [1, 2, 3]);
            Ok::<_, Box<dyn std::error::Error>>(())
        })
        .await;
        task.abort();
        result?
    }

    #[tokio::test]
    async fn early_packets_cross_the_answer_on_the_original_socket_and_require_the_new_key()
    -> Result<(), Box<dyn std::error::Error>> {
        let peer = UdpSocket::bind("127.0.0.1:0").await?;
        let socket = UdpSocket::bind("127.0.0.1:0").await?;
        let local = socket.local_addr()?;
        socket.connect(peer.local_addr()?).await?;
        peer.connect(local).await?;
        let keys = |byte| StreamKeys {
            ssrc: 42,
            send: Zeroizing::new([7; 46]),
            receive: Zeroizing::new([byte; 46]),
        };
        let mut old = Receiver::new(MediaSocket::new(socket)?, keys(8), MediaKind::Video)?;
        let mut sender = context(&keys(9).receive)?;
        let first = [128, 96, 0, 1, 0, 0, 0, 9, 0, 0, 0, 8, 0x42];
        let encrypted = sender.encrypt_rtp(&first)?;
        let mut forged = encrypted.to_vec();
        *forged.last_mut().ok_or(Error::InvalidMessage)? ^= 1;
        let handoff = Handoff::default();
        let mut staging = handoff.staging.subscribe();
        handoff.staging.send_replace(true);
        peer.send(&forged).await?;
        peer.send(&encrypted).await?;
        let mut buffer = vec![0; 65536];
        while old.early.len() < 2 {
            let n = time::timeout(Duration::from_secs(1), old.input.recv(&mut buffer)).await??;
            let (packets, _) = old.collect_batch(&mut buffer, n, &mut staging)?;
            assert!(packets.is_empty());
        }
        let (events, mut received) = mpsc::channel(2);
        handoff.accepted.cancel();
        let (_, input) = old
            .run(events.clone(), None, handoff, watch::channel(true).1)
            .await?;
        assert_eq!(input.socket.local_addr()?, local);
        let next = Receiver::new(input, keys(9), MediaKind::Video)?;
        let handoff = Handoff::default();
        let task = tokio::spawn(next.run(events, None, handoff.clone(), watch::channel(true).1));
        let event = time::timeout(Duration::from_secs(1), received.recv()).await?;
        let Some(Event::MediaPackets { packets, .. }) = event else {
            return Err(Error::InvalidMessage.into());
        };
        assert_eq!(packets.as_slice(), &[Bytes::copy_from_slice(&first)]);
        handoff.accepted.cancel();
        task.await??;
        Ok(())
    }

    #[tokio::test]
    async fn authenticates_before_retaining_sources_and_rejects_replays()
    -> Result<(), Box<dyn std::error::Error>> {
        let keys = StreamKeys {
            ssrc: 42,
            send: Zeroizing::new([9; 46]),
            receive: Zeroizing::new([10; 46]),
        };
        let mut sender = context(&keys.receive)?;
        let mut receiver = Receiver::new(
            MediaSocket::new(UdpSocket::bind("127.0.0.1:0").await?)?,
            keys,
            MediaKind::Audio,
        )?;
        let plaintext = [128, 101, 0, 7, 0, 0, 0, 1, 0, 0, 0, 8, 1, 2, 3];
        let packet = sender.encrypt_rtp(&plaintext)?;
        for i in 10..30 {
            let mut forged = packet.to_vec();
            forged[11] = i;
            assert!(receiver.receive(&forged, &mut None, None).is_none());
        }
        assert!(receiver.sources.is_empty());
        assert_eq!(
            receiver.receive(&packet, &mut None, None).as_deref(),
            Some(&plaintext[..])
        );
        assert!(receiver.receive(&packet, &mut None, None).is_none());
        Ok(())
    }
}
