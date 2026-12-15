//! Bounded reorder window before handing HEVC fragments to VideoToolbox.
use bytes::Bytes;
use std::{collections::BTreeMap, time::Duration};
use tokio::time::Instant;

const WINDOW: usize = 2048;
const MAX_BYTES: usize = 4 * 1024 * 1024;
const MAX_GAP_WAIT: Duration = Duration::from_millis(250);
const INITIAL_GAP_WAIT: Duration = Duration::from_millis(65);
const NACK_INTERVAL: Duration = Duration::from_millis(25);

#[derive(Default)]
pub(super) struct Reorder {
    interactive: bool,
    next: Option<u16>,
    pending: BTreeMap<u16, (Instant, Bytes)>,
    bytes: usize,
    since: Option<Instant>,
    last_nack: Option<Instant>,
    // Match an authenticated repair to its first NACK, including a late repair.
    repair_probe: Option<(u16, Instant)>,
    repair_duration: Option<Duration>,
    largest_loss: u16,
}

impl Reorder {
    pub(super) fn set_interactive(&mut self, interactive: bool) {
        self.interactive = interactive;
    }

    fn gap_wait(&self) -> Duration {
        let budget = self.repair_duration.map_or(INITIAL_GAP_WAIT, |rtt| {
            (rtt * 2 + NACK_INTERVAL).min(MAX_GAP_WAIT)
        });
        if self.interactive {
            budget.min(Duration::from_millis(40))
        } else {
            budget
        }
    }
    pub(super) fn take_burst_loss(&mut self) -> u16 {
        std::mem::take(&mut self.largest_loss)
    }
    pub(super) fn deadline(&self) -> Option<Instant> {
        let start = self.since?;
        let retry = self.last_nack.map_or(start, |last| last + NACK_INTERVAL);
        Some(retry.min(start + self.gap_wait()))
    }

    /// RFC 4585 packet ID and bitmask entries. Only ask for holes between
    /// authenticated packets, in sequence order even across a rollover.
    pub(super) fn retransmission(&mut self, now: Instant) -> Vec<(u16, u16)> {
        let Some(first) = self.next else {
            return Vec::new();
        };
        if self.pending.is_empty()
            || self
                .last_nack
                .is_some_and(|last| now - last < NACK_INTERVAL)
        {
            return Vec::new();
        }
        let mut received = [false; WINDOW];
        let mut end = 0;
        for seq in self.pending.keys() {
            let offset = usize::from(seq.wrapping_sub(first));
            end = end.max(offset.min(WINDOW));
            if let Some(slot) = received.get_mut(offset) {
                *slot = true;
            }
        }
        let mut entries: Vec<(u16, u16)> = Vec::new();
        for (offset, present) in received[..end].iter().enumerate() {
            if *present {
                continue;
            }
            let seq = first.wrapping_add(offset as u16);
            if let Some((base, mask)) = entries.last_mut() {
                let distance = seq.wrapping_sub(*base);
                if distance <= 16 {
                    *mask |= 1 << (distance - 1);
                    continue;
                }
            }
            entries.push((seq, 0));
        }
        if !entries.is_empty() {
            self.last_nack = Some(now);
            if self
                .repair_probe
                .is_none_or(|(_, at)| now.duration_since(at) > MAX_GAP_WAIT)
            {
                self.repair_probe = Some((first, now));
            }
        }
        entries
    }

    /// Returns true only when a missing packet had to be skipped.
    pub(super) fn push(
        &mut self,
        seq: u16,
        packet: Bytes,
        now: Instant,
        ready: &mut Vec<Bytes>,
    ) -> bool {
        if let Some((missing, sent)) = self.repair_probe
            && missing == seq
        {
            self.repair_probe = None;
            let sample = now.saturating_duration_since(sent);
            if sample <= MAX_GAP_WAIT {
                self.repair_duration = Some(self.repair_duration.map_or(sample, |prior| {
                    if sample > prior {
                        sample
                    } else {
                        (prior * 3 + sample) / 4
                    }
                }));
            }
        }
        let next = *self.next.get_or_insert(seq);
        let distance = seq.wrapping_sub(next);
        if distance == 0 {
            ready.push(packet);
            self.next = Some(next.wrapping_add(1));
            self.drain(ready);
            return false;
        }
        if distance >= 0x8000 || self.pending.contains_key(&seq) {
            return false;
        }
        self.bytes += packet.len();
        self.pending.insert(seq, (now, packet));
        self.since.get_or_insert(now);
        let mut skipped = false;
        while self.bytes > MAX_BYTES
            || self.pending.len() >= WINDOW
            || self.next.is_some_and(|next| {
                self.pending.contains_key(&seq) && usize::from(seq.wrapping_sub(next)) >= WINDOW
            })
        {
            skipped |= self.skip_gap(ready);
        }
        skipped
    }

    pub(super) fn flush_due(&mut self, now: Instant, ready: &mut Vec<Bytes>) -> bool {
        let mut skipped = false;
        while self
            .since
            .is_some_and(|start| now >= start + self.gap_wait())
        {
            skipped |= self.skip_gap(ready);
        }
        skipped
    }

    fn nearest(&self, next: u16) -> Option<(&u16, &(Instant, Bytes))> {
        self.pending
            .range(next..)
            .next()
            .or_else(|| self.pending.first_key_value())
    }

    fn skip_gap(&mut self, ready: &mut Vec<Bytes>) -> bool {
        let Some(next) = self.next else { return false };
        self.next = self.nearest(next).map(|(&seq, _)| seq);
        if let Some(resumed) = self.next {
            self.largest_loss = self.largest_loss.max(resumed.wrapping_sub(next));
        }
        self.drain(ready);
        true
    }

    fn drain(&mut self, ready: &mut Vec<Bytes>) {
        while let Some(seq) = self.next {
            let Some((_, packet)) = self.pending.remove(&seq) else {
                break;
            };
            self.bytes -= packet.len();
            ready.push(packet);
            self.next = Some(seq.wrapping_add(1));
        }
        self.since = self
            .next
            .and_then(|next| self.nearest(next))
            .map(|(_, (arrival, _))| *arrival);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn repair_budget_uses_observed_nack_turnaround_even_when_the_packet_is_late() {
        let mut buffer = Reorder::default();
        let now = Instant::now();
        let mut ready = Vec::new();
        buffer.push(0, Bytes::new(), now, &mut ready);
        buffer.push(2, Bytes::new(), now, &mut ready);
        assert_eq!(buffer.retransmission(now), [(1, 0)]);
        assert!(buffer.flush_due(now + INITIAL_GAP_WAIT, &mut ready));
        assert!(!buffer.push(1, Bytes::new(), now + Duration::from_millis(85), &mut ready));
        assert_eq!(buffer.gap_wait(), Duration::from_millis(195));
        buffer.set_interactive(true);
        assert_eq!(buffer.gap_wait(), Duration::from_millis(40));
    }

    #[test]
    fn input_shortens_an_existing_gap() {
        let mut order = Reorder::default();
        let mut ready = Vec::new();
        let t = Instant::now();
        order.push(3, Bytes::new(), t, &mut ready);
        order.push(5, Bytes::new(), t, &mut ready);
        assert!(!order.flush_due(t + Duration::from_millis(40), &mut ready));
        order.set_interactive(true);
        assert!(order.flush_due(t + Duration::from_millis(40), &mut ready));
        assert_eq!(ready.len(), 2);
    }
    #[test]
    fn reorders_across_wrap_and_releases_a_gap_when_the_source_goes_idle() {
        let mut buffer = Reorder::default();
        let now = Instant::now();
        let mut ready = Vec::new();
        for (seq, byte) in [(65534, 1), (0, 3), (65535, 2), (2, 5)] {
            assert!(!buffer.push(seq, Bytes::from(vec![byte]), now, &mut ready));
        }
        assert_eq!(
            ready.iter().map(|p| p[0]).collect::<Vec<_>>(),
            vec![1, 2, 3]
        );
        assert!(buffer.flush_due(now + MAX_GAP_WAIT, &mut ready));
        assert_eq!(ready.last().map(|p| p[0]), Some(5));
        assert!(!buffer.push(1, Bytes::from_static(&[4]), now, &mut ready));
        assert_eq!(ready.len(), 4);
        assert!(buffer.deadline().is_none());
    }

    #[test]
    fn a_burst_with_several_holes_expires_on_one_deadline() {
        let mut buffer = Reorder::default();
        let start = Instant::now();
        let mut ready = Vec::new();
        for seq in [1, 4, 6, 8, 12] {
            assert!(!buffer.push(seq, Bytes::new(), start, &mut ready));
        }
        assert!(buffer.flush_due(start + MAX_GAP_WAIT, &mut ready));
        assert_eq!(ready.len(), 5);
        assert_eq!(buffer.take_burst_loss(), 3);
        assert_eq!(buffer.bytes, 0);
        assert!(buffer.deadline().is_none());
    }

    #[test]
    fn requests_only_missing_fragments_and_releases_the_repaired_picture() {
        let mut buffer = Reorder::default();
        let now = Instant::now();
        let mut ready = Vec::new();
        for seq in [65533, 0, 2, 18] {
            assert!(!buffer.push(seq, Bytes::new(), now, &mut ready));
        }
        assert_eq!(buffer.retransmission(now), [(65534, 0xfff5), (15, 3)]);
        assert!(buffer.retransmission(now).is_empty());
        assert_eq!(buffer.deadline(), Some(now + NACK_INTERVAL));
        assert!(!buffer.flush_due(now + NACK_INTERVAL, &mut ready));
        assert_eq!(
            buffer.retransmission(now + NACK_INTERVAL),
            [(65534, 0xfff5), (15, 3)]
        );
        for seq in (65534..=65535).chain(1..18) {
            assert!(!buffer.push(seq, Bytes::new(), now, &mut ready));
        }
        assert_eq!(ready.len(), 22);
        assert!(buffer.retransmission(now + NACK_INTERVAL).is_empty());
        assert!(buffer.deadline().is_none());
    }
}
