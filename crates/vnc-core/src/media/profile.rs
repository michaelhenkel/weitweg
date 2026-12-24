//! Selection of the Mac's negotiated HEVC bitrate range from received video.
use tokio::time::{Duration, Instant};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ScreenMode {
    Constrained = 5,
    Full = 7,
}

const FULL_FLOOR_KBPS: f64 = 20_000.0;
const SAMPLE_PERIOD: Duration = Duration::from_secs(1);

#[derive(Debug)]
pub(super) struct PathSample {
    at: Instant,
    delivered_kbps: f64,
    train_kbps: f64,
    congested: bool,
}

impl PathSample {
    pub(super) fn is_recent(&self, now: Instant) -> bool {
        now - self.at <= SAMPLE_PERIOD
    }
}

pub(super) struct PathWindow {
    start: Instant,
    bytes: u64,
    train_bytes: u64,
    train_seconds: f64,
    trains: u32,
    delayed_reports: u32,
    reports: u32,
    loss: bool,
}

impl PathWindow {
    pub(super) fn new(start: Instant) -> Self {
        Self {
            start,
            bytes: 0,
            train_bytes: 0,
            train_seconds: 0.0,
            trains: 0,
            delayed_reports: 0,
            reports: 0,
            loss: false,
        }
    }

    pub(super) fn record_train(&mut self, bytes: u32, seconds: f64) {
        // Short socket batches have imprecise arrival times. Large batches still
        // establish a conservative lower bound at one millisecond resolution.
        if bytes >= 1200 && (seconds >= 0.001 || bytes >= 4800) {
            self.train_bytes += u64::from(bytes);
            self.train_seconds += seconds.max(0.001);
            self.trains += 1;
        }
    }

    pub(super) fn report(
        &mut self,
        now: Instant,
        bytes: u64,
        burst: u16,
        queue_seconds: f64,
    ) -> Option<PathSample> {
        self.bytes += bytes;
        self.loss |= burst != 0;
        self.delayed_reports += u32::from(bytes != 0 && queue_seconds >= 0.080);
        self.reports += 1;
        let elapsed = now - self.start;
        if elapsed < SAMPLE_PERIOD {
            return None;
        }
        let window = std::mem::replace(self, Self::new(now));
        // Sparse reports after a pause carry no sustained delivery evidence.
        if elapsed > SAMPLE_PERIOD * 2 || window.reports < 8 {
            return None;
        }
        Some(PathSample {
            at: now,
            delivered_kbps: window.bytes as f64 * 0.008 / elapsed.as_secs_f64(),
            train_kbps: if window.trains >= 3 {
                window.train_bytes as f64 * 0.008 / window.train_seconds
            } else {
                0.0
            },
            congested: window.loss || window.delayed_reports * 2 >= window.reports,
        })
    }
}

pub(super) struct ProfileSelection {
    current: ScreenMode,
    pending: Option<ScreenMode>,
    previous_sample: Option<Instant>,
    evidence: u8,
    saturated: u8,
    next_probe: Instant,
    probe_delay: Duration,
}

impl ProfileSelection {
    pub(super) fn new(now: Instant) -> Self {
        Self {
            current: ScreenMode::Constrained,
            pending: None,
            previous_sample: None,
            evidence: 0,
            saturated: 0,
            next_probe: now,
            probe_delay: Duration::from_secs(15),
        }
    }

    pub(super) fn current(&self) -> ScreenMode {
        self.current
    }

    /// Commit the selected range at a media generation boundary.
    pub(super) fn begin_offer(&mut self, now: Instant) -> ScreenMode {
        if let Some(mode) = self.pending.take() {
            if mode == ScreenMode::Constrained {
                self.next_probe = now + self.probe_delay;
                self.probe_delay = (self.probe_delay * 2).min(Duration::from_secs(120));
            }
            self.current = mode;
        }
        self.previous_sample = None;
        self.evidence = 0;
        self.saturated = 0;
        self.current
    }

    /// Ignore a slower range that was wanted before. New measurements decide again.
    pub(super) fn begin_full_offer(&mut self) -> ScreenMode {
        self.pending = None;
        self.previous_sample = None;
        self.evidence = 0;
        self.saturated = 0;
        self.current = ScreenMode::Full;
        self.current
    }

    pub(super) fn rejected(&mut self, now: Instant) {
        self.pending = None;
        self.previous_sample = None;
        self.next_probe = now + self.probe_delay;
        self.probe_delay = (self.probe_delay * 2).min(Duration::from_secs(120));
    }

    pub(super) fn observe(&mut self, sample: PathSample) -> Option<ScreenMode> {
        let now = sample.at;
        // Answers have no transaction number. Keep a single outstanding key
        // set, even if the reliable control stream is delayed.
        if self.pending.is_some() || now < self.next_probe {
            return None;
        }
        if self
            .previous_sample
            .replace(now)
            .is_none_or(|last| now - last > SAMPLE_PERIOD * 2)
        {
            self.evidence = 0;
            self.saturated = 0;
        }
        tracing::debug!(
            event = "vnc_video_path",
            mode = ?self.current,
            delivered_kbps = sample.delivered_kbps as u32,
            train_kbps = sample.train_kbps as u32,
            congested = sample.congested,
        );
        let delivered = sample.delivered_kbps;
        let capacity = sample.train_kbps.max(delivered);
        let target = match self.current {
            ScreenMode::Full => {
                let limited = sample.train_kbps > 0.0
                    && capacity < FULL_FLOOR_KBPS * 0.9
                    && delivered >= capacity * 0.65;
                let slow = limited || (sample.congested && delivered < FULL_FLOOR_KBPS * 1.1);
                self.evidence = if slow {
                    self.evidence.saturating_add(1)
                } else {
                    0
                };
                (self.evidence >= 2).then_some(ScreenMode::Constrained)
            }
            ScreenMode::Constrained => {
                let healthy = !sample.congested;
                let headroom = delivered >= 1000.0 && capacity >= FULL_FLOOR_KBPS * 1.3;
                self.evidence = if healthy && headroom {
                    self.evidence.saturating_add(1)
                } else {
                    0
                };
                // A sender paced at the 6 Mb/s profile ceiling can hide a much
                // faster path. Try the full range after sustained utilization.
                self.saturated = if healthy && delivered >= 4800.0 {
                    self.saturated.saturating_add(1)
                } else {
                    0
                };
                (self.evidence >= 2 || self.saturated >= 8).then_some(ScreenMode::Full)
            }
        }?;
        self.pending = Some(target);
        self.evidence = 0;
        self.saturated = 0;
        Some(target)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(
        start: Instant,
        second: u32,
        delivery: u32,
        train: u32,
        congested: bool,
    ) -> PathSample {
        PathSample {
            at: start + SAMPLE_PERIOD * second,
            delivered_kbps: f64::from(delivery),
            train_kbps: f64::from(train),
            congested,
        }
    }

    #[test]
    fn changes_range_in_both_directions_and_preserves_it_across_resizes() {
        let start = Instant::now();
        let mut selection = ProfileSelection::new(start);
        assert_eq!(selection.begin_offer(start), ScreenMode::Constrained);
        assert_eq!(
            selection.observe(sample(start, 1, 3000, 36_000, false)),
            None
        );
        assert_eq!(
            selection.observe(sample(start, 2, 3000, 36_000, false)),
            Some(ScreenMode::Full)
        );
        assert_eq!(
            selection.observe(sample(start, 3, 3000, 36_000, false)),
            None
        );
        assert_eq!(
            selection.begin_offer(start + SAMPLE_PERIOD * 3),
            ScreenMode::Full
        );
        assert_eq!(
            selection.begin_offer(start + SAMPLE_PERIOD * 4),
            ScreenMode::Full
        );
        assert_eq!(selection.observe(sample(start, 5, 6000, 8000, false)), None);
        assert_eq!(
            selection.observe(sample(start, 6, 6000, 8000, false)),
            Some(ScreenMode::Constrained)
        );
        assert_eq!(
            selection.begin_offer(start + SAMPLE_PERIOD * 6),
            ScreenMode::Constrained
        );
        for second in 7..22 {
            assert_eq!(
                selection.observe(sample(start, second, 4000, 38_000, false)),
                None
            );
        }
        assert_eq!(
            selection.observe(sample(start, 22, 4000, 38_000, false)),
            Some(ScreenMode::Full)
        );
    }

    #[test]
    fn probes_a_sender_limited_by_its_profile_then_backs_off_on_congestion() {
        let now = Instant::now();
        let mut selection = ProfileSelection::new(now);
        for second in 1..8 {
            assert_eq!(
                selection.observe(sample(now, second, 5300, 6000, false)),
                None
            );
        }
        assert_eq!(
            selection.observe(sample(now, 8, 5300, 6000, false)),
            Some(ScreenMode::Full)
        );
        selection.begin_offer(now + SAMPLE_PERIOD * 8);
        assert_eq!(selection.observe(sample(now, 9, 2000, 30_000, true)), None);
        assert_eq!(
            selection.observe(sample(now, 10, 2000, 30_000, true)),
            Some(ScreenMode::Constrained)
        );
    }

    #[test]
    fn ignores_idle_video_transient_loss_and_stale_evidence() {
        let now = Instant::now();
        let mut selection = ProfileSelection::new(now);
        assert_eq!(selection.observe(sample(now, 1, 4000, 40_000, false)), None);
        assert_eq!(selection.observe(sample(now, 8, 4000, 40_000, false)), None);
        for second in 9..25 {
            assert_eq!(
                selection.observe(sample(now, second, 12, 50_000, false)),
                None
            );
        }
        selection.observe(sample(now, 25, 5000, 30_000, false));
        selection.observe(sample(now, 26, 5000, 30_000, false));
        assert_eq!(
            selection.begin_offer(now + SAMPLE_PERIOD * 26),
            ScreenMode::Full
        );
        for second in 27..34 {
            assert_eq!(
                selection.observe(sample(now, second, 100, 1350, second == 30)),
                None
            );
        }
    }

    #[test]
    fn a_late_answer_cannot_be_mistaken_for_a_second_key_exchange() {
        let now = Instant::now();
        let mut selection = ProfileSelection::new(now);
        for second in 1..=13 {
            let request = selection.observe(sample(now, second, 5000, 40_000, false));
            assert_eq!(request, (second == 2).then_some(ScreenMode::Full));
        }
        assert!(!sample(now, 1, 5000, 40_000, false).is_recent(now + SAMPLE_PERIOD * 3));
    }

    #[test]
    fn a_rejected_upgrade_keeps_the_active_range_and_requires_fresh_evidence() {
        let start = Instant::now();
        let mut selection = ProfileSelection::new(start);
        selection.observe(sample(start, 1, 6000, 40_000, false));
        assert_eq!(
            selection.observe(sample(start, 2, 6000, 40_000, false)),
            Some(ScreenMode::Full)
        );
        selection.rejected(start + SAMPLE_PERIOD * 3);
        assert_eq!(
            selection.begin_offer(start + SAMPLE_PERIOD * 4),
            ScreenMode::Constrained
        );
        for second in 4..19 {
            assert_eq!(
                selection.observe(sample(start, second, 6000, 40_000, false)),
                None
            );
        }
        assert_eq!(
            selection.observe(sample(start, 19, 6000, 40_000, false)),
            Some(ScreenMode::Full)
        );
    }

    #[test]
    fn hdr_starts_in_the_full_range_and_a_slow_path_still_asks_for_less() {
        let start = Instant::now();
        let mut selection = ProfileSelection::new(start);
        assert_eq!(selection.begin_full_offer(), ScreenMode::Full);
        assert_eq!(selection.observe(sample(start, 1, 6000, 8000, false)), None);
        assert_eq!(
            selection.observe(sample(start, 2, 6000, 8000, false)),
            Some(ScreenMode::Constrained)
        );
        // The standard display that replaces it starts in the lower range.
        assert_eq!(
            selection.begin_offer(start + SAMPLE_PERIOD * 3),
            ScreenMode::Constrained
        );
    }

    #[test]
    fn measures_batched_packet_trains_and_persistent_queue_growth()
    -> Result<(), crate::error::Error> {
        let now = Instant::now();
        let mut window = PathWindow::new(now);
        for tick in 1..=20 {
            window.record_train(10_000, 0.002);
            let result = window.report(now + Duration::from_millis(50 * tick), 30_000, 0, 0.100);
            if tick == 20 {
                let sample = result.ok_or(crate::error::Error::InvalidMessage)?;
                assert_eq!(sample.delivered_kbps, 4800.0);
                assert!((sample.train_kbps - 40_000.0).abs() < 1.0);
                assert!(sample.congested);
            } else {
                assert!(result.is_none());
            }
        }
        assert!(
            window
                .report(now + Duration::from_secs(8), 1200, 0, 0.0)
                .is_none()
        );
        Ok(())
    }
}
