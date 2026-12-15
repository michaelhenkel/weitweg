//! RFC 3550 receiver report counters for one authenticated RTP source.
use tokio::time::Instant;

#[derive(Default)]
pub(super) struct Reception {
    first: Option<u32>,
    highest: u32,
    received: u32,
    prior_expected: u32,
    prior_received: u32,
    last_arrival: Option<(Instant, u32)>,
    last_report_arrival: Option<(Instant, u32)>,
    jitter: f64,
    sender_report: Option<(Instant, u32)>,
}

impl Reception {
    pub(super) fn packet(&mut self, sequence: u16, timestamp: u32, rate: u32, arrival: Instant) {
        if self.first.is_none() {
            self.highest = u32::from(sequence);
            self.first = Some(self.highest);
        } else {
            let distance = sequence.wrapping_sub(self.highest as u16) as i16;
            if distance > 0 {
                self.highest = self.highest.wrapping_add(distance as u32);
            }
        }
        self.received = self.received.wrapping_add(1);
        if let Some((previous, rtp)) = self.last_arrival {
            let elapsed = arrival.duration_since(previous).as_secs_f64() * f64::from(rate);
            let delta = f64::from(timestamp.wrapping_sub(rtp) as i32);
            self.jitter += ((elapsed - delta).abs() - self.jitter) / 16.;
        }
        self.last_arrival = Some((arrival, timestamp));
    }

    pub(super) fn sender_report(&mut self, ntp: u64, arrival: Instant) {
        self.sender_report = Some((arrival, (ntp >> 16) as u32));
    }

    pub(super) fn write_report(&mut self, body: &mut Vec<u8>, ssrc: u32, now: Instant) {
        let expected = self
            .first
            .map_or(0, |start| self.highest.wrapping_sub(start).wrapping_add(1));
        let interval = expected.wrapping_sub(self.prior_expected);
        let losses = interval.saturating_sub(self.received.wrapping_sub(self.prior_received));
        let fraction = (u64::from(losses) * 256)
            .checked_div(u64::from(interval))
            .unwrap_or(0)
            .min(255) as u8;
        let cumulative =
            (i64::from(expected) - i64::from(self.received)).clamp(-8_388_608, 8_388_607) as i32;
        let observed_clock_hz = self.last_report_arrival.zip(self.last_arrival).and_then(
            |((start, first), (end, last))| {
                let seconds = end.duration_since(start).as_secs_f64();
                (seconds >= 0.25).then(|| (f64::from(last.wrapping_sub(first)) / seconds) as u32)
            },
        );
        self.last_report_arrival = self.last_arrival;
        tracing::debug!(
            event = "vnc_rtp_interval",
            packets = interval,
            missing = losses,
            cumulative_loss = cumulative,
            observed_clock_hz,
        );
        self.prior_expected = expected;
        self.prior_received = self.received;
        body.extend_from_slice(&ssrc.to_be_bytes());
        body.push(fraction);
        body.extend_from_slice(&cumulative.to_be_bytes()[1..]);
        body.extend_from_slice(&self.highest.to_be_bytes());
        body.extend_from_slice(&(self.jitter as u32).to_be_bytes());
        let (lsr, delay) = self.sender_report.map_or((0, 0), |(received, lsr)| {
            (
                lsr,
                (now.duration_since(received).as_secs_f64() * 65536.) as u32,
            )
        });
        body.extend_from_slice(&lsr.to_be_bytes());
        body.extend_from_slice(&delay.to_be_bytes());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    #[test]
    fn reports_loss_across_rollover_and_corrects_for_late_arrivals() {
        let mut stats = Reception::default();
        let now = Instant::now();
        stats.packet(65535, 960, 48000, now);
        stats.packet(1, 1920, 48000, now + Duration::from_millis(20));
        stats.sender_report(0x0123_4567_89ab_cdef, now);
        let mut block = Vec::new();
        stats.write_report(&mut block, 7, now + Duration::from_secs(1));
        assert_eq!(&block[4..8], &[85, 0, 0, 1]);
        assert_eq!(&block[8..12], &65537u32.to_be_bytes());
        assert_eq!(&block[16..24], &[0x45, 0x67, 0x89, 0xab, 0, 1, 0, 0]);
        stats.packet(0, 1440, 48000, now + Duration::from_millis(25));
        block.clear();
        stats.write_report(&mut block, 7, now + Duration::from_secs(2));
        assert_eq!(&block[4..8], &[0; 4]);
    }
}
