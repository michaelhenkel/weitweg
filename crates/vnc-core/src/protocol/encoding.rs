//! RFB rectangle and pseudo-encoding IDs. Apple extensions follow the pinned
//! RFBProtocol Encoding and RFBTransport TransportSession in THIRD_PARTY_NOTICES.md.

/// What a rectangle in a framebuffer update carries.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(i32)]
pub(crate) enum Encoding {
    Raw = 0,
    CopyRect = 1,
    Zlib = 6,
    Zrle = 16,
    DesktopSize = -223,
    LastRect = -224,
    ExtendedDesktopSize = -308,
    /// A refusal, a port offer or an answer for native audio and video.
    MediaNegotiation = 1010,
    MediaAnswer = -302,
    /// The key and initial vector of the encrypted stream.
    StreamKey = 1103,
    LegacyStreamKey = -301,
    EncryptionInfo = -267,
    /// The Mac sends either layout only to a viewer that lists this older one.
    LegacyDisplayInfo = 1101,
    DisplayInfo = 1105,
    VendorKeysyms = 1107,
    KeyboardLayout = 1109,
    DeviceInfo = 1110,
}

impl Encoding {
    const ALL: [Self; 17] = [
        Self::Raw,
        Self::CopyRect,
        Self::Zlib,
        Self::Zrle,
        Self::DesktopSize,
        Self::LastRect,
        Self::ExtendedDesktopSize,
        Self::MediaNegotiation,
        Self::MediaAnswer,
        Self::StreamKey,
        Self::LegacyStreamKey,
        Self::EncryptionInfo,
        Self::LegacyDisplayInfo,
        Self::DisplayInfo,
        Self::VendorKeysyms,
        Self::KeyboardLayout,
        Self::DeviceInfo,
    ];
    pub(crate) const PIXELS: [Self; 4] = [Self::Zrle, Self::Zlib, Self::CopyRect, Self::Raw];
    /// Screen Sharing notices with a 16-bit payload length. The viewer reads
    /// past the payload without interpreting its undocumented fields.
    pub(crate) const NOTICES: [Self; 3] =
        [Self::VendorKeysyms, Self::KeyboardLayout, Self::DeviceInfo];

    /// A Mac sends the newer layout to a viewer that lists both.
    pub(crate) const LAYOUTS: [Self; 2] = [Self::DisplayInfo, Self::LegacyDisplayInfo];

    pub(crate) fn from_id(id: i32) -> Option<Self> {
        Self::ALL.into_iter().find(|encoding| encoding.id() == id)
    }

    pub(crate) const fn id(self) -> i32 {
        self as i32
    }
}
