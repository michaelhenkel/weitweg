//! RFB message types from RFC 6143 sections 7.5 and 7.6, plus the community
//! SetDesktopSize extension. Apple's commands share the client message-type
//! byte and are listed in `crate::apple::AppleCommand`.
use crate::model::Size;

/// Client-to-server message types.
pub(crate) mod client {
    pub(crate) const SET_PIXEL_FORMAT: u8 = 0;
    pub(crate) const SET_ENCODINGS: u8 = 2;
    pub(crate) const FRAMEBUFFER_UPDATE_REQUEST: u8 = 3;
    pub(crate) const KEY_EVENT: u8 = 4;
    pub(crate) const POINTER_EVENT: u8 = 5;
    pub(crate) const CLIENT_CUT_TEXT: u8 = 6;
    /// ExtendedDesktopSize layout request (rfbproto, message 251).
    pub(crate) const SET_DESKTOP_SIZE: u8 = 251;
}

/// Server-to-client message types this viewer reads.
pub(crate) mod server {
    pub(crate) const FRAMEBUFFER_UPDATE: u8 = 0;
    pub(crate) const BELL: u8 = 2;
    pub(crate) const SERVER_CUT_TEXT: u8 = 3;
    /// ViewerInfo bit 20 enables server-originated control traffic even on
    /// a motionless desktop. See iShareScreen, apple_vnc_rfc.md §8.2.1.
    pub(crate) const APPLE_STATUS: u8 = 20;
    pub(crate) const APPLE_PASTEBOARD: u8 = crate::apple::AppleCommand::SendPasteboard.id();
    /// The Mac sends this when a drag starts and ends, even though ViewerInfo
    /// does not accept it. See rootshell-vnc, AppleFileTransferProtocol.swift.
    pub(crate) const APPLE_DRAG: u8 = 32;
    pub(crate) const ACCEPTED: [u8; 5] = [
        FRAMEBUFFER_UPDATE,
        BELL,
        SERVER_CUT_TEXT,
        APPLE_STATUS,
        APPLE_PASTEBOARD,
    ];
}

/// FramebufferUpdateRequest for the whole desktop.
pub(crate) fn framebuffer_update_request(size: Size, incremental: bool) -> [u8; 10] {
    let mut message = [0; 10];
    message[0] = client::FRAMEBUFFER_UPDATE_REQUEST;
    message[1] = u8::from(incremental);
    // The x and y position at bytes 2..6 stay at the desktop origin.
    message[6..8].copy_from_slice(&size.width.to_be_bytes());
    message[8..10].copy_from_slice(&size.height.to_be_bytes());
    message
}

/// KeyEvent: down flag, two bytes of padding and an X11 keysym.
pub(crate) fn key_event(keysym: u32, pressed: bool) -> [u8; 8] {
    let mut message = [0; 8];
    message[0] = client::KEY_EVENT;
    message[1] = u8::from(pressed);
    message[4..8].copy_from_slice(&keysym.to_be_bytes());
    message
}

/// PointerEvent: RFB button mask and position in framebuffer pixels.
pub(crate) fn pointer_event(point: (u16, u16), buttons: u8) -> [u8; 6] {
    let mut message = [0; 6];
    message[0] = client::POINTER_EVENT;
    message[1] = buttons;
    message[2..4].copy_from_slice(&point.0.to_be_bytes());
    message[4..6].copy_from_slice(&point.1.to_be_bytes());
    message
}

/// ClientCutText header: three bytes of padding and the Latin-1 text length.
pub(crate) fn client_cut_text_header(length: u32) -> [u8; 8] {
    let mut message = [0; 8];
    message[0] = client::CLIENT_CUT_TEXT;
    message[4..8].copy_from_slice(&length.to_be_bytes());
    message
}

/// SetDesktopSize with the single screen the server announced. Each screen
/// record holds its ID, x, y, width, height and flags.
pub(crate) fn set_desktop_size(size: Size, screen_id: u32, screen_flags: u32) -> [u8; 24] {
    const SCREEN_COUNT: u8 = 1;
    let mut message = [0; 24];
    message[0] = client::SET_DESKTOP_SIZE;
    message[2..4].copy_from_slice(&size.width.to_be_bytes());
    message[4..6].copy_from_slice(&size.height.to_be_bytes());
    message[6] = SCREEN_COUNT;
    message[8..12].copy_from_slice(&screen_id.to_be_bytes());
    // The screen origin at bytes 12..16 stays at zero.
    message[16..18].copy_from_slice(&size.width.to_be_bytes());
    message[18..20].copy_from_slice(&size.height.to_be_bytes());
    message[20..24].copy_from_slice(&screen_flags.to_be_bytes());
    message
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_packets_preserve_network_order_padding_and_flags() {
        let size = Size {
            width: 0x1234,
            height: 0x5678,
        };
        for (pressed, flag) in [(false, 0), (true, 1)] {
            assert_eq!(
                framebuffer_update_request(size, pressed),
                [3, flag, 0, 0, 0, 0, 0x12, 0x34, 0x56, 0x78]
            );
            assert_eq!(key_event(0x0102_0304, pressed), [4, flag, 0, 0, 1, 2, 3, 4]);
        }
        assert_eq!(
            pointer_event((0x1234, 0x5678), 0x81),
            [5, 0x81, 0x12, 0x34, 0x56, 0x78]
        );
        assert_eq!(
            client_cut_text_header(0x0102_0304),
            [6, 0, 0, 0, 1, 2, 3, 4]
        );
        assert_eq!(
            set_desktop_size(size, 0x0102_0304, 0x89ab_cdef),
            [
                251, 0, 0x12, 0x34, 0x56, 0x78, 1, 0, 1, 2, 3, 4, 0, 0, 0, 0, 0x12, 0x34, 0x56,
                0x78, 0x89, 0xab, 0xcd, 0xef,
            ]
        );
    }
}
