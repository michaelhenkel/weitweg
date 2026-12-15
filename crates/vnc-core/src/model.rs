use crate::error::Error;

pub const MAX_PIXELS: usize = 16_777_216;
pub const MAX_TEXT_BYTES: usize = 1024 * 1024;
pub const MAX_COMPRESSED_BYTES: usize = 64 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Size {
    pub width: u16,
    pub height: u16,
}

impl Size {
    pub(crate) fn retina_pixels(self) -> Result<Self, Error> {
        let pixels = Self {
            width: self.width.checked_mul(2).ok_or(Error::Limit)?,
            height: self.height.checked_mul(2).ok_or(Error::Limit)?,
        };
        pixels.pixel_count()?;
        Ok(pixels)
    }

    pub fn pixel_count(self) -> Result<usize, Error> {
        let count = usize::from(self.width) * usize::from(self.height);
        if count == 0 || count > MAX_PIXELS {
            return Err(Error::Limit);
        }
        Ok(count)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Rect {
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
}

impl Rect {
    pub fn validate(self, size: Size) -> Result<usize, Error> {
        if u32::from(self.x) + u32::from(self.width) > u32::from(size.width)
            || u32::from(self.y) + u32::from(self.height) > u32::from(size.height)
        {
            return Err(Error::InvalidMessage);
        }
        Size {
            width: self.width,
            height: self.height,
        }
        .pixel_count()
    }
}

/// Tightly packed BGRA8 pixels for a dirty rectangle.
#[derive(Debug)]
pub struct Patch {
    pub rect: Rect,
    pub pixels: Vec<u8>,
}

#[derive(Debug)]
pub struct Frame {
    pub size: Size,
    pub patches: Vec<Patch>,
    pub can_resize: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionState {
    Connecting,
    Connected,
    Reconnecting,
    Disconnected,
    WaitingForMedia,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MediaKind {
    Audio,
    Video,
}

impl MediaKind {
    /// RTP clock used by the negotiated Apple Screen Sharing profile.
    pub const fn clock_rate_hz(self) -> u32 {
        match self {
            Self::Audio => 48_000,
            Self::Video => 24_000,
        }
    }
}

#[derive(Debug)]
pub enum Event {
    DesktopGeometry {
        size: Size,
        can_resize: bool,
        requested: Option<Size>,
    },
    MediaClock {
        ssrc: u32,
        rtp_timestamp: u32,
        ntp_timestamp: u64,
    },
    MediaStarted {
        size: Size,
        tiles: u32,
        can_resize: bool,
        playback: std::sync::Arc<crate::playback::Playback>,
    },
    MediaPackets {
        kind: MediaKind,
        packets: Vec<bytes::Bytes>,
    },
    TrustRequired {
        fingerprint: String,
    },
    State(ConnectionState),
    Frame(Frame),
    Clipboard(String),
    Bell,
    ResizeRejected,
    Failed(Error),
}

/// RFB pointer buttons use bits 0..7; wheel events are press/release pairs.
#[derive(Clone, Debug)]
pub enum Command {
    Scroll {
        x: u16,
        y: u16,
        delta_x: i16,
        delta_y: i16,
        phase: ScrollPhase,
    },
    Click {
        x: u16,
        y: u16,
        button: u8,
    },
    Pointer {
        x: u16,
        y: u16,
        buttons: u8,
    },
    Key {
        keysym: u32,
        pressed: bool,
    },
    Clipboard(String),
    InsertText(String),
    Resize(Size),
    ResizeRetina {
        logical_size: Size,
    },
    Refresh,
    ReleaseInput,
    Finish,
    PointerControl {
        active: bool,
    },
}

#[derive(Clone, Copy, Debug)]
pub enum ScrollPhase {
    Began,
    Changed,
    Ended,
    Cancelled,
}
