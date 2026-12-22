use thiserror::Error;

/// Stable failure categories. Messages never include peer-provided text.
#[derive(Debug, Error)]
pub enum Error {
    #[error("Verify the computer's public key before connecting.")]
    TrustRequired { fingerprint: String },
    #[error("The computer's public key has changed.")]
    HostKeyChanged,
    #[error("The connection settings are invalid.")]
    Configuration,
    #[error("The command cannot be applied.")]
    InvalidCommand,
    #[error("This computer does not offer supported authenticated encryption.")]
    Security,
    #[error("The computer's certificate could not be verified.")]
    Certificate,
    #[error("The computer rejected the credentials.")]
    Authentication,
    #[error("The computer uses an unsupported RFB version or encoding.")]
    Unsupported,
    #[error("The Mac requires console selection in High Performance mode.")]
    ConsoleSelectionRequired,
    #[error("The computer sent an invalid remote desktop message.")]
    InvalidMessage,
    #[error("The remote desktop exceeds the configured resource limit.")]
    Limit,
    #[error("The Mac media stream did not start.")]
    MediaUnavailable,
    #[error("Another Screen Sharing session is using High Performance mode.")]
    MediaInUse,
    #[error("The session was ended at the Mac.")]
    EndedAtMac,
    #[error("The connection timed out.")]
    Timeout,
    #[error("The connection closed.")]
    Closed,
    #[error("The input queue is full.")]
    Backpressure,
    #[error("The remote desktop worker stopped.")]
    Worker,
    #[error("The network operation failed.")]
    Network(#[source] std::io::Error),
}

impl From<std::io::Error> for Error {
    fn from(error: std::io::Error) -> Self {
        if error.kind() == std::io::ErrorKind::InvalidData {
            Self::InvalidMessage
        } else {
            Self::Network(error)
        }
    }
}

impl Error {
    pub(crate) fn retryable(&self) -> bool {
        match self {
            Self::Network(error) => !matches!(
                error.kind(),
                std::io::ErrorKind::InvalidData | std::io::ErrorKind::PermissionDenied
            ),
            Self::Timeout | Self::Closed => true,
            Self::TrustRequired { .. }
            | Self::HostKeyChanged
            | Self::InvalidCommand
            | Self::Configuration
            | Self::Security
            | Self::Certificate
            | Self::Authentication
            | Self::ConsoleSelectionRequired
            | Self::Unsupported
            | Self::InvalidMessage
            | Self::Limit
            | Self::MediaUnavailable
            | Self::MediaInUse
            | Self::EndedAtMac
            | Self::Backpressure
            | Self::Worker => false,
        }
    }
}
