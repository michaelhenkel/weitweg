//! Apple screen-video rate feedback, sent on the authenticated video socket.
use tokio::time::{Duration, Instant};

use super::profile::{PathSample, PathWindow};
use crate::model::MediaKind;

pub(super) const INTERVAL: Duration = Duration::from_millis(50);

struct Picture {
    source: u32,
    timestamp: u32,
    arrived: Instant,
    count_before: u16,
    following_bytes: u32,
}

pub(super) struct VideoFeedback {
    origin: Instant,
    path: PathWindow,
    picture: Option<Picture>,
    packets: u16,
    capacity_kbps: f64,
    ceiling_kbps: f64,
    received_kbps: f64,
    interval_bytes: u64,
    last_report: Instant,
    last_change: Instant,
    last_loss: Option<Instant>,
    queue_seconds: f64,
}

impl VideoFeedback {
    pub(super) fn new() -> Self {
        let now = Instant::now();
        Self {
            origin: now,
            path: PathWindow::new(now),
            picture: None,
            packets: 0,
            capacity_kbps: 0.0,
            ceiling_kbps: 12_000.0,
            received_kbps: 0.0,
            interval_bytes: 0,
            last_report: now,
            last_change: now,
            last_loss: None,
            queue_seconds: 0.0,
        }
    }

    pub(super) fn packet(
        &mut self,
        source: u32,
        timestamp: u32,
        bytes: usize,
        marker: bool,
        now: Instant,
    ) {
        if self
            .picture
            .as_ref()
            .is_some_and(|picture| picture.source != source)
        {
            self.picture = None;
            self.packets = 0;
            self.queue_seconds = 0.0;
            self.path = PathWindow::new(now);
            self.interval_bytes = 0;
        }
        let count_before = self.packets;
        self.interval_bytes = self.interval_bytes.saturating_add(bytes as u64);
        self.packets = self.packets.wrapping_add(1);
        if let Some(frame) = &mut self.picture {
            let ticks = timestamp.wrapping_sub(frame.timestamp) as i32;
            // A repaired older picture counts toward throughput only.
            if ticks < 0 {
                return;
            }
            let elapsed = (now - frame.arrived).as_secs_f64();
            if ticks == 0 {
                frame.following_bytes = frame.following_bytes.saturating_add(bytes as u32);
                // The first datagram anchors the train. Use the dispersion of
                // subsequent bytes, ignoring sub-millisecond socket batches.
                if marker {
                    self.path.record_train(frame.following_bytes, elapsed);
                }
                if marker && elapsed >= 0.001 && frame.following_bytes >= 1200 {
                    let sample = (f64::from(frame.following_bytes) * 0.008 / elapsed).min(60_000.0);
                    if self.capacity_kbps == 0.0 {
                        self.capacity_kbps = sample;
                    } else {
                        self.capacity_kbps += (sample - self.capacity_kbps) / 8.0;
                    }
                }
                return;
            }
            let source_interval = f64::from(ticks) / f64::from(MediaKind::Video.clock_rate_hz());
            self.queue_seconds = if elapsed < 1.0 && source_interval < 1.0 {
                (self.queue_seconds * 0.98 + elapsed - source_interval).clamp(0.0, 1.0)
            } else {
                0.0
            };
        }
        self.picture = Some(Picture {
            source,
            timestamp,
            arrived: now,
            count_before,
            following_bytes: 0,
        });
    }

    pub(super) fn active(&self, now: Instant) -> bool {
        self.picture
            .as_ref()
            .is_some_and(|p| now - p.arrived < Duration::from_secs(1))
    }

    fn update_capacity_limit(&mut self, burst: u16, now: Instant) {
        let elapsed = (now - self.last_report).as_secs_f64();
        if elapsed > 0.0 {
            let delivered = self.interval_bytes as f64 * 0.008 / elapsed;
            // Average a quarter second of actual delivery across feedback ticks.
            self.received_kbps += (delivered - self.received_kbps) * (elapsed / 0.25).min(1.0);
        }
        self.interval_bytes = 0;
        self.last_report = now;
        let age = now - self.last_change;
        if burst > 0 {
            self.last_loss = Some(now);
            if age >= Duration::from_millis(300) {
                let cut = (self.received_kbps * 0.9)
                    .clamp(self.ceiling_kbps * 0.5, self.ceiling_kbps * 0.8);
                self.ceiling_kbps = cut.max(750.0);
                self.last_change = now;
            }
        } else if age >= Duration::from_secs(1)
            && self
                .last_loss
                .is_none_or(|last| now - last >= Duration::from_secs(1))
            && self.received_kbps >= self.ceiling_kbps * 0.7
        {
            self.ceiling_kbps = (self.ceiling_kbps * 1.125).min(60_000.0);
            self.last_change = now;
        }
    }

    pub(super) fn path_sample(&mut self, burst: u16, now: Instant) -> Option<PathSample> {
        self.path
            .report(now, self.interval_bytes, burst, self.queue_seconds)
    }

    pub(super) fn report(&mut self, local_ssrc: u32, burst: u16, now: Instant) -> Option<[u8; 32]> {
        self.update_capacity_limit(burst, now);
        let picture = self.picture.as_ref()?;
        let mut message = [0; 32];
        message[..4].copy_from_slice(&[0x80, 204, 0, 7]);
        message[4..8].copy_from_slice(&local_ssrc.to_be_bytes());
        message[8..12].copy_from_slice(b"RCTL");
        // Version 2 with base and rate-control fields. Audio and queue target
        // fields are zero in the screen receiver profile.
        message[12..16].copy_from_slice(&[0x85, 0, 0, 4]);
        let hold_ms = (now - picture.arrived)
            .as_millis()
            .min(u128::from(u16::MAX)) as u16;
        let time_q10 = ((now - self.origin).as_micros() * 1024 / 1_000_000) as u16;
        let words = [
            (picture.timestamp >> 8) as u16,
            0,
            0,
            hold_ms,
            time_q10,
            (self.queue_seconds * 8192.0).round() as u16,
            (burst.min(15) << 12) | (picture.count_before & 0x0fff),
            (self
                .capacity_kbps
                .max(self.received_kbps)
                .min(self.ceiling_kbps) as u16)
                & !7,
        ];
        for (field, word) in message[16..].chunks_exact_mut(2).zip(words) {
            field.copy_from_slice(&word.to_be_bytes());
        }
        Some(message)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rate_limit_falls_on_loss_and_only_recovers_with_active_traffic() {
        let mut state = VideoFeedback::new();
        let now = state.origin;
        state.interval_bytes = 500_000;
        state.update_capacity_limit(4, now + Duration::from_millis(400));
        let reduced = state.ceiling_kbps;
        assert!(reduced < 12_000.0);
        state.update_capacity_limit(0, now + Duration::from_secs(2));
        assert_eq!(state.ceiling_kbps, reduced);
        state.interval_bytes = 1_500_000;
        state.update_capacity_limit(0, now + Duration::from_secs(3));
        assert!(state.ceiling_kbps > reduced);
    }
    #[test]
    fn measured_packet_arrival_spacing_changes_the_negotiated_range_in_both_directions() {
        use super::super::profile::{ProfileSelection, ScreenMode};

        let mut feedback = VideoFeedback::new();
        let start = feedback.origin;
        let mut selection = ProfileSelection::new(start);
        let mut changes = Vec::new();
        // Identical 4.8 Mb/s pictures. Only the path changes: first a quick
        // burst per picture, then a 6 Mb/s bottleneck occupying 80% of each frame.
        for frame in 0..200u32 {
            let first = start + Duration::from_millis(u64::from(frame) * 20);
            let spacing_us = if frame < 100 { 200 } else { 1600 };
            for packet in 0..10 {
                feedback.packet(
                    7,
                    frame * 480,
                    1200,
                    packet == 9,
                    first + Duration::from_micros(packet * spacing_us),
                );
            }
            if (frame + 1).is_multiple_of(5) {
                let now = first + Duration::from_millis(20);
                if let Some(sample) = feedback.path_sample(0, now)
                    && let Some(mode) = selection.observe(sample)
                {
                    assert_eq!(selection.begin_offer(now), mode);
                    changes.push(mode);
                }
                feedback.report(9, 0, now);
            }
        }
        assert_eq!(changes, [ScreenMode::Full, ScreenMode::Constrained]);
    }

    #[test]
    fn reports_measured_train_capacity_and_echoes_the_first_packet_of_the_picture() {
        let mut state = VideoFeedback::new();
        let now = state.origin;
        assert!(state.report(3, 0, now).is_none());
        state.packet(7, 0x123400, 1200, false, now);
        state.packet(7, 0x123400, 1200, true, now + Duration::from_millis(2));
        state.packet(7, 0x123590, 1200, false, now + Duration::from_millis(17));
        state.packet(7, 0x123400, 1200, false, now + Duration::from_millis(18));
        let at = now + Duration::from_millis(25);
        let report = state.report(3, 17, at);
        assert!(state.active(at));
        assert!(!state.active(at + Duration::from_secs(1)));
        let Some(report) = report else {
            panic!("expected feedback after receiving video")
        };
        assert_eq!(
            &report[..18],
            &[
                128, 204, 0, 7, 0, 0, 0, 3, 82, 67, 84, 76, 133, 0, 0, 4, 0x12, 0x35
            ]
        );
        assert_eq!(&report[22..26], &[0, 8, 0, 25]);
        assert_eq!(&report[28..], &[0xf0, 2, 0x12, 0xc0]); // 4,800 kb/s.
    }
}
