//! Display feedback scoped to one authenticated media generation.
use std::{sync::Mutex, time::Duration};

use tokio::{
    sync::{Notify, watch},
    time::Instant,
};

#[derive(Debug, Default)]
pub struct Playback {
    pub(crate) displayed: watch::Sender<bool>,
    pub(crate) recovery: Notify,
    pub(crate) interaction: Notify,
    interactive_until: Mutex<Option<Instant>>,
    waiting_since: Mutex<Option<(Instant, Instant)>>,
}

impl Playback {
    /// A drawable carrying a picture from this generation reached the display.
    pub fn presented(&self) {
        if let Ok(mut pending) = self.waiting_since.lock() {
            *pending = None;
        }
        self.displayed.send_if_modified(|shown| {
            let changed = !*shown;
            *shown = true;
            changed
        });
    }

    /// A still desktop is healthy indefinitely. Arm recovery only when the Mac
    /// keeps sending complete pictures and the display makes no progress.
    pub(crate) fn picture_received(&self, now: Instant) {
        if !*self.displayed.borrow() {
            return;
        }
        let stalled = self.waiting_since.lock().is_ok_and(|mut pending| {
            let (since, previous) = pending.unwrap_or((now, now));
            let continuous = now.saturating_duration_since(previous) < Duration::from_millis(500);
            let start = if continuous { since } else { now };
            *pending = Some((start, now));
            now.saturating_duration_since(start) >= Duration::from_secs(1)
        });
        if stalled {
            self.request_keyframe();
        }
    }

    pub fn request_keyframe(&self) {
        self.displayed.send_if_modified(|shown| {
            let changed = *shown;
            *shown = false;
            changed
        });
        self.recovery.notify_one();
    }

    pub fn prioritize_input(&self) {
        if let Ok(mut until) = self.interactive_until.lock() {
            let now = Instant::now();
            let starting = until.is_none_or(|t| t <= now);
            *until = Some(now + Duration::from_millis(250));
            if starting {
                self.interaction.notify_one();
            }
        }
    }

    pub(crate) fn interactive(&self) -> bool {
        self.interactive_until
            .lock()
            .is_ok_and(|until| until.is_some_and(|t| t > Instant::now()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recovery_requires_new_video_and_accepts_a_presented_replacement() {
        let playback = Playback::default();
        let start = Instant::now();
        playback.picture_received(start);
        assert!(!*playback.displayed.borrow());
        playback.presented();
        playback.picture_received(start + Duration::from_secs(60));
        assert!(*playback.displayed.borrow());
        for step in 1..=10 {
            playback.picture_received(start + Duration::from_millis(60_000 + step * 100));
        }
        assert!(!*playback.displayed.borrow());
        playback.presented();
        assert!(*playback.displayed.borrow());
    }
}
