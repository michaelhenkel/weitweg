use crate::error::Error;
use std::time::Duration;
use tokio::sync::watch;

/// An authenticated message can span suspension. Keep its parser or writer
/// alive and give the peer a fresh I/O deadline when the viewer returns.
pub(crate) struct MessageDeadline {
    duration: Duration,
    visibility: watch::Receiver<bool>,
}

impl MessageDeadline {
    pub(crate) fn new(duration: Duration, visibility: watch::Receiver<bool>) -> Self {
        Self {
            duration,
            visibility,
        }
    }

    pub(super) async fn run<T>(
        &mut self,
        operation: impl Future<Output = Result<T, Error>>,
    ) -> Result<T, Error> {
        self.budget().run(operation).await
    }

    pub(super) fn budget(&mut self) -> PeerBudget<'_> {
        PeerBudget {
            remaining: self.duration,
            deadline: self,
        }
    }
}

/// Only time spent awaiting peer I/O is charged to the current message.
pub(super) struct PeerBudget<'a> {
    remaining: Duration,
    deadline: &'a mut MessageDeadline,
}

impl PeerBudget<'_> {
    /// A long transfer needs steady progress rather than a fixed total time.
    pub(super) fn renew(&mut self) {
        self.remaining = self.deadline.duration;
    }

    pub(super) async fn read<T>(
        &mut self,
        operation: impl Future<Output = std::io::Result<T>>,
    ) -> Result<T, Error> {
        self.run(async { Ok(operation.await?) }).await
    }

    async fn run<T>(
        &mut self,
        operation: impl Future<Output = Result<T, Error>>,
    ) -> Result<T, Error> {
        tokio::pin!(operation);
        loop {
            let visibility = &mut self.deadline.visibility;
            let observed = visibility.has_changed();
            if matches!(observed, Ok(true)) {
                self.remaining = self.deadline.duration;
            }
            let visible = *visibility.borrow_and_update();
            if !visible && observed.is_err() {
                return Err(Error::Closed);
            }
            let start = tokio::time::Instant::now();
            tokio::select! {
                biased;
                result = &mut operation => {
                    if visible { self.remaining = self.remaining.saturating_sub(start.elapsed()); }
                    return result;
                }
                changed = visibility.changed(), if observed.is_ok() => {
                    if changed.is_err() && !visible { return Err(Error::Closed); }
                    self.remaining = self.deadline.duration;
                }
                () = tokio::time::sleep(self.remaining), if visible => return Err(Error::Timeout),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    #[tokio::test]
    async fn local_consumer_delay_does_not_exhaust_the_message_budget() -> Result<(), Error> {
        let (_sender, visible) = watch::channel(true);
        let mut deadline = MessageDeadline::new(Duration::from_millis(10), visible);
        let mut message = deadline.budget();
        message.read(async { Ok(()) }).await?;
        tokio::time::sleep(Duration::from_millis(25)).await;
        let (mut peer, mut reader) = tokio::io::duplex(1);
        let (result, sent) = tokio::join!(message.read(reader.read_u8()), peer.write_u8(1));
        sent?;
        assert_eq!(result?, 1);
        assert!(matches!(
            message.read(reader.read_u8()).await,
            Err(Error::Timeout)
        ));
        Ok(())
    }

    #[tokio::test]
    async fn suspended_partial_message_resumes_at_the_original_byte() -> Result<(), Error> {
        let (visible, visibility) = watch::channel(true);
        let mut deadline = MessageDeadline::new(Duration::ZERO, visibility);
        let (mut writer, mut reader) = tokio::io::duplex(2);
        writer.write_u8(0xab).await?;
        let read = deadline.run(async { Ok(reader.read_u16().await?) });
        tokio::pin!(read);
        assert!(futures_util::poll!(&mut read).is_pending());
        visible.send_replace(false);
        // The read timeout expires with the second byte still missing.
        tokio::time::sleep(Duration::from_millis(2)).await;
        assert!(futures_util::poll!(&mut read).is_pending());
        visible.send_replace(true);
        writer.write_u8(0xcd).await?;
        assert_eq!(read.await?, 0xabcd);
        Ok(())
    }

    #[tokio::test]
    async fn resumed_stalled_message_has_a_deadline() {
        let (visible, visibility) = watch::channel(false);
        let mut deadline = MessageDeadline::new(Duration::ZERO, visibility);
        let read = deadline.run(std::future::pending::<Result<(), Error>>());
        tokio::pin!(read);
        assert!(futures_util::poll!(&mut read).is_pending());
        visible.send_replace(true);
        assert!(matches!(read.await, Err(Error::Timeout)));
    }
}
