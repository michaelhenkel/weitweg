//! Ordered local input. Only adjacent motion with the same button mask is replaceable.
use std::{collections::VecDeque, sync::Mutex};

use tokio::sync::Notify;

use crate::{error::Error, model::Command};

const CAPACITY: usize = 128;

#[derive(Default)]
pub(crate) struct InputQueue {
    pending: Mutex<VecDeque<Command>>,
    ready: Notify,
}

impl InputQueue {
    pub(crate) fn push(&self, command: Command) -> Result<(), Error> {
        let mut pending = self.pending.lock().map_err(|_| Error::Worker)?;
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
            }
            return if matches!(command, Command::ReleaseInput) {
                Ok(())
            } else {
                Err(Error::Backpressure)
            };
        }
        pending.push_back(command);
        drop(pending);
        self.ready.notify_one();
        Ok(())
    }

    pub(crate) async fn next(&self) -> Result<Command, Error> {
        loop {
            if let Some(command) = self.pending.lock().map_err(|_| Error::Worker)?.pop_front() {
                return Ok(command);
            }
            self.ready.notified().await;
        }
    }

    pub(crate) fn clear(&self) -> Result<(), Error> {
        self.pending.lock().map_err(|_| Error::Worker)?.clear();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn motion_preserves_edges_and_saturation_releases_input() -> Result<(), Error> {
        let queue = InputQueue::default();
        for x in 0..1000 {
            queue.push(Command::Pointer {
                x,
                y: 0,
                buttons: 1,
            })?;
        }
        queue.push(Command::Pointer {
            x: 1000,
            y: 0,
            buttons: 0,
        })?;
        assert!(matches!(
            queue.next().await?,
            Command::Pointer {
                x: 0,
                buttons: 1,
                ..
            }
        ));
        assert!(matches!(
            queue.next().await?,
            Command::Pointer {
                x: 999,
                buttons: 1,
                ..
            }
        ));
        assert!(matches!(
            queue.next().await?,
            Command::Pointer {
                x: 1000,
                buttons: 0,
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
            button: 1,
        })?;
        assert!(matches!(queue.next().await?, Command::Click { .. }));
        Ok(())
    }
}
