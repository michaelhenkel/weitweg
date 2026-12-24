use crate::error::Error;

pub const MAX_PIXELS: usize = 16_777_216;
pub const MAX_TEXT_BYTES: usize = 1024 * 1024;
pub const MAX_COMPRESSED_BYTES: usize = 64 * 1024 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Size {
    pub width: u16,
    pub height: u16,
}

/// The logical workspace, backing density and dynamic range of a single Mac
/// virtual display. Other servers use only the size.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DisplayMode {
    pub logical_size: Size,
    pub retina: bool,
    pub hdr: bool,
}

impl DisplayMode {
    /// Single density and standard dynamic range.
    pub const fn standard(logical_size: Size) -> Self {
        Self {
            logical_size,
            retina: false,
            hdr: false,
        }
    }

    /// Apple displays need even dimensions.
    pub(crate) fn validate_for_mac(self) -> Result<(), Error> {
        self.pixels()?.validate_apple_display()
    }

    pub(crate) fn pixels(self) -> Result<Size, Error> {
        if self.retina {
            self.logical_size.retina_pixels()
        } else {
            self.logical_size.pixel_count()?;
            Ok(self.logical_size)
        }
    }
}

impl Size {
    pub(crate) fn validate_apple_display(self) -> Result<(), Error> {
        if self.width.is_multiple_of(2) && self.height.is_multiple_of(2) {
            Ok(())
        } else {
            Err(Error::Configuration)
        }
    }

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
        let count = usize::from(self.width) * usize::from(self.height);
        if count > MAX_PIXELS {
            return Err(Error::Limit);
        }
        Ok(count)
    }
}

/// What a Mac shows to this viewer. Only a new connection can change it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum DisplaySource {
    /// A display that the Mac creates in the size the viewer asks for.
    #[default]
    Virtual,
    /// The Mac's own display that has the menu bar.
    Main,
    /// One of the Mac's own displays, or the main one while it is gone. The
    /// Mac gives its displays new IDs after each session with a virtual one, so
    /// their place in the desktop identifies them. High Performance always
    /// sends the main display.
    Display(Rect),
    /// All of the Mac's own displays in their arrangement.
    All,
}

/// A display that is part of the Mac's desktop.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MacDisplay {
    pub id: u32,
    /// Position and size in the pixels of the whole desktop.
    pub bounds: Rect,
    pub logical_size: Size,
    pub is_main: bool,
}

/// Tightly packed BGRA8 pixels for a dirty rectangle.
pub struct Patch {
    pub rect: Rect,
    pub pixels: Vec<u8>,
}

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

/// A file or folder that arrived from the Mac.
#[derive(Debug, PartialEq, Eq)]
pub struct Downloaded {
    pub path: std::path::PathBuf,
    /// False when symbolic links inside a folder were left out.
    pub complete: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DownloadFailure {
    /// The Mac could not read the item or does not permit the copy.
    Refused,
    /// This device could not store the item.
    Storage,
    /// The copy ended early or had an invalid layout.
    Incomplete,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UploadFailure {
    /// The Mac could not store an item.
    Refused,
    DiskFull,
    /// The Mac's user may not write to the folder.
    NotPermitted,
    /// This device could not read an item.
    Unreadable,
    /// The Mac did not confirm every item in time.
    Unconfirmed,
    Cancelled,
}

/// An item of a drag that starts on this device.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DraggedItem {
    pub name: String,
    pub is_folder: bool,
}

pub enum Event {
    DesktopGeometry {
        size: Size,
        can_resize: bool,
        requested: Option<DisplayMode>,
    },
    /// The displays of the Mac that this session can show.
    Displays(Vec<MacDisplay>),
    /// HDR video does not arrive in time over this connection. Ask for the
    /// same display without HDR.
    HdrUnsustained,
    MediaClock {
        kind: MediaKind,
        ssrc: u32,
        rtp_timestamp: u32,
        ntp_timestamp: u64,
    },
    MediaStarted {
        size: Size,
        tiles: u32,
        can_resize: bool,
        /// The pictures carry ten bits per color in PQ. The Mac's white is 100 nits.
        hdr: bool,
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
    /// Paths of the files and folders that a drag on the Mac holds. Empty once
    /// the drag ends.
    DraggedFiles(Vec<String>),
    DownloadProgress {
        id: u32,
        received: u64,
        total: u64,
    },
    Downloaded {
        id: u32,
        result: Result<Downloaded, DownloadFailure>,
    },
    /// A drag from this device ended in this folder of the Mac.
    FilesDropped {
        id: u32,
        folder: String,
    },
    UploadProgress {
        id: u32,
        sent: u64,
        total: u64,
    },
    /// The Mac has stored every item, or the upload is over.
    Uploaded {
        id: u32,
        failure: Option<UploadFailure>,
    },
    Bell,
    ResizeRejected,
    Failed(Error),
}

/// Physical mouse buttons. Scrolling has its own ordered command.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum PointerButton {
    Primary,
    Middle,
    Secondary,
}

impl PointerButton {
    pub(crate) fn mask(self) -> u8 {
        match self {
            Self::Primary => 1,
            Self::Middle => 2,
            Self::Secondary => 4,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Default)]
pub struct PointerButtons {
    pub primary: bool,
    pub middle: bool,
    pub secondary: bool,
}
impl PointerButtons {
    pub const RELEASED: Self = Self {
        primary: false,
        middle: false,
        secondary: false,
    };
    pub const PRIMARY: Self = Self {
        primary: true,
        ..Self::RELEASED
    };
    pub(crate) fn mask(self) -> u8 {
        u8::from(self.primary) | (u8::from(self.middle) << 1) | (u8::from(self.secondary) << 2)
    }
}

#[derive(Clone)]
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
        button: PointerButton,
    },
    Pointer {
        x: u16,
        y: u16,
        buttons: PointerButtons,
    },
    Key {
        keysym: u32,
        pressed: bool,
    },
    Clipboard(String),
    InsertText(String),
    Resize(DisplayMode),
    Refresh,
    ReleaseInput,
    Finish,
    PointerControl {
        active: bool,
    },
    /// Copies a file or folder from the Mac into an existing, empty folder of
    /// this device. The caller chooses an ID it has not used in this session.
    Download {
        id: u32,
        path: String,
        folder: std::path::PathBuf,
    },
    CancelDownload {
        id: u32,
    },
    /// Starts a drag on the Mac at its pointer. Hold the primary button before
    /// and until the drop.
    BeginFileDrag {
        id: u32,
        items: Vec<DraggedItem>,
    },
    CancelFileDrag {
        id: u32,
    },
    /// Copies files and folders into a folder of the Mac. The items use
    /// consecutive IDs from `id` on, which the caller has not used before.
    Upload {
        id: u32,
        sources: Vec<std::path::PathBuf>,
        folder: String,
    },
    CancelUpload {
        id: u32,
    },
}

/// Scroll deltas are in points. One discrete wheel tick spans this many points.
pub(crate) const POINTS_PER_WHEEL_TICK: i16 = 16;

#[derive(Clone, Copy, Debug)]
pub enum ScrollPhase {
    Began,
    Changed,
    Ended,
    Cancelled,
}
