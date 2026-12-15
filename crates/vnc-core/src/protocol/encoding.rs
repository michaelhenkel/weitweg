//! RFB rectangle and pseudo-encoding IDs. Apple extensions follow the pinned
//! RFBProtocol Encoding and RFBTransport TransportSession in THIRD_PARTY_NOTICES.md.
pub(crate) const RAW: i32 = 0;
pub(crate) const COPY_RECT: i32 = 1;
pub(crate) const ZLIB: i32 = 6;
pub(crate) const ZRLE: i32 = 16;
pub(crate) const PIXELS: [i32; 4] = [ZRLE, ZLIB, COPY_RECT, RAW];
pub(crate) const DESKTOP_SIZE: i32 = -223;
pub(crate) const LAST_RECT: i32 = -224;
pub(crate) const EXTENDED_DESKTOP_SIZE: i32 = -308;
pub(crate) const ENCRYPTION_INFO: i32 = -267;
pub(crate) const MEDIA_OFFER: i32 = 1103;
pub(crate) const LEGACY_MEDIA_OFFER: i32 = -301;
pub(crate) const MEDIA_ANSWER: i32 = -302;
// These Screen Sharing notifications have a 16-bit payload length. The
// viewer consumes the payload without interpreting its undocumented fields.
pub(crate) const MEDIA_NOTIFICATIONS: [i32; 3] = [1107, 1109, 1110];
