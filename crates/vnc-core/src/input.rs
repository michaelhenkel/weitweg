//! Ordered local input. Only adjacent motion with the same button mask is replaceable.
use std::{
    collections::{BTreeSet, VecDeque},
    sync::Mutex,
};

use tokio::sync::Notify;

use crate::{error::Error, model::Command};

const CAPACITY: usize = 128;

#[derive(Default)]
pub(crate) struct InputQueue {
    state: Mutex<InputState>,
    ready: Notify,
}

#[derive(Default)]
struct InputState {
    native_display: bool,
    pending: VecDeque<Command>,
    held_keys: BTreeSet<u32>,
}

// Leave headroom for the wheel writer's residual of up to 15 units.
fn merge_scroll(previous: i16, next: i16) -> Option<i16> {
    if previous != 0 && next != 0 && previous.signum() != next.signum() {
        return None;
    }
    previous
        .checked_add(next)
        .filter(|total| total.unsigned_abs() <= 113)
}

impl InputQueue {
    pub(crate) fn push(&self, command: Command) -> Result<(), Error> {
        let mut state = self.state.lock().map_err(|_| Error::Worker)?;
        if state.native_display
            && let Command::Resize(mode) = &command
        {
            mode.validate_for_mac().map_err(|_| Error::InvalidCommand)?;
        }
        let InputState {
            pending, held_keys, ..
        } = &mut *state;
        if let Command::Scroll {
            x,
            y,
            delta_x,
            delta_y,
            phase: crate::model::ScrollPhase::Changed,
        } = &command
            && let Some(Command::Scroll {
                x: px,
                y: py,
                delta_x: dx,
                delta_y: dy,
                phase: crate::model::ScrollPhase::Changed,
            }) = pending.back_mut()
            && (x, y) == (&*px, &*py)
            && let (Some(horizontal), Some(vertical)) =
                (merge_scroll(*dx, *delta_x), merge_scroll(*dy, *delta_y))
        {
            *dx = horizontal;
            *dy = vertical;
            return Ok(());
        }
        // The first point in a drag is the button-down location. Preserve both
        // ends of a same-mask run and replace only intermediate motion.
        if let Command::Pointer { buttons, .. } = &command
            && pending.len() >= 2
            && pending.iter().rev().take(2).all(|previous| {
                matches!(previous, Command::Pointer { buttons: mask, .. } if mask == buttons)
            })
        {
            pending.pop_back();
        }
        if pending.len() >= CAPACITY {
            // Reserve space for releasing held input and orderly close even at saturation.
            if matches!(command, Command::Finish) {
                if !matches!(pending.back(), Some(Command::Finish)) {
                    pending.push_back(command);
                }
                return Ok(());
            }
            if !matches!(
                pending.back(),
                Some(Command::ReleaseInput | Command::Finish)
            ) {
                pending.push_back(Command::ReleaseInput);
                held_keys.clear();
            }
            return if matches!(command, Command::ReleaseInput) {
                Ok(())
            } else {
                Err(Error::Backpressure)
            };
        }
        match &command {
            Command::Key {
                keysym,
                pressed: true,
            } => {
                if held_keys.len() >= 256 && !held_keys.contains(keysym) {
                    return Err(Error::Backpressure);
                }
                held_keys.insert(*keysym);
            }
            Command::Key {
                keysym,
                pressed: false,
            } => {
                held_keys.remove(keysym);
            }
            Command::ReleaseInput | Command::Finish => held_keys.clear(),
            _ => {}
        }
        pending.push_back(command);
        drop(state);
        self.ready.notify_one();
        Ok(())
    }

    pub(crate) async fn next(&self) -> Result<Command, Error> {
        loop {
            if let Some(command) = self
                .state
                .lock()
                .map_err(|_| Error::Worker)?
                .pending
                .pop_front()
            {
                return Ok(command);
            }
            self.ready.notified().await;
        }
    }

    /// Input edges belong to the old desktop. Keep the latest requested mode.
    /// Initialization itself requests a full refresh. A pending finish wins.
    pub(crate) fn begin_connection(&self, native_display: bool) -> Result<bool, Error> {
        let mut state = self.state.lock().map_err(|_| Error::Worker)?;
        let pending = std::mem::take(&mut state.pending);
        state.native_display = native_display;
        state.held_keys.clear();
        if pending.iter().any(|cmd| matches!(cmd, Command::Finish)) {
            return Ok(false);
        }
        if let Some(mode) = pending
            .into_iter()
            .rev()
            .find(|cmd| matches!(cmd, Command::Resize(_)))
        {
            // A replacement server can change the negotiated resize mechanism.
            if !matches!(&mode, Command::Resize(mode) if native_display && mode.validate_for_mac().is_err())
            {
                state.pending.push_back(mode);
            }
        }
        Ok(true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn reconnect_discards_old_keys_and_keeps_the_latest_mode_or_finish() -> Result<(), Error>
    {
        use crate::model::{DisplayMode, Size};
        let queue = InputQueue::default();
        queue.push(Command::Key {
            keysym: 65,
            pressed: true,
        })?;
        queue.push(Command::Resize(DisplayMode::standard(Size {
            width: 800,
            height: 600,
        })))?;
        let requested = DisplayMode::standard(Size {
            width: 601,
            height: 801,
        });
        queue.push(Command::Resize(requested))?;
        assert!(queue.begin_connection(false)?);
        assert!(matches!(queue.next().await?, Command::Resize(mode) if mode == requested));
        assert!(queue.begin_connection(true)?);
        assert!(matches!(
            queue.push(Command::Resize(requested)),
            Err(Error::InvalidCommand)
        ));
        queue.push(Command::Finish)?;
        assert!(!queue.begin_connection(true)?);
        Ok(())
    }

    #[test]
    fn scroll_merge_preserves_wheel_limits_and_direction_changes() {
        assert_eq!(merge_scroll(64, 32), Some(96));
        assert_eq!(merge_scroll(64, 64), None);
        assert_eq!(merge_scroll(16, -8), None);
        assert_eq!(merge_scroll(i16::MIN, -1), None);
    }

    #[tokio::test]
    async fn motion_preserves_edges_and_saturation_releases_input() -> Result<(), Error> {
        let queue = InputQueue::default();
        for x in 0..1000 {
            queue.push(Command::Pointer {
                x,
                y: 0,
                buttons: crate::model::PointerButtons::PRIMARY,
            })?;
        }
        queue.push(Command::Pointer {
            x: 1000,
            y: 0,
            buttons: crate::model::PointerButtons::RELEASED,
        })?;
        assert!(matches!(
            queue.next().await?,
            Command::Pointer {
                x: 0,
                buttons: crate::model::PointerButtons::PRIMARY,
                ..
            }
        ));
        assert!(matches!(
            queue.next().await?,
            Command::Pointer {
                x: 999,
                buttons: crate::model::PointerButtons::PRIMARY,
                ..
            }
        ));
        assert!(matches!(
            queue.next().await?,
            Command::Pointer {
                x: 1000,
                buttons: crate::model::PointerButtons::RELEASED,
                ..
            }
        ));
        for _ in 0..CAPACITY {
            queue.push(Command::Key {
                keysym: 65,
                pressed: true,
            })?;
        }
        assert!(matches!(
            queue.push(Command::Key {
                keysym: 65,
                pressed: false
            }),
            Err(Error::Backpressure)
        ));
        for _ in 0..CAPACITY {
            assert!(matches!(queue.next().await?, Command::Key { .. }));
        }
        assert!(matches!(queue.next().await?, Command::ReleaseInput));
        queue.push(Command::Click {
            x: 0,
            y: 0,
            button: crate::model::PointerButton::Primary,
        })?;
        assert!(matches!(queue.next().await?, Command::Click { .. }));
        Ok(())
    }
}
