//! Messages from RFC 6143 sections 7.5 and 7.6, the community SetDesktopSize
//! extension and the headers of Apple's extensions. `docs/protocol.md` lists
//! every message, including those Weitweg does not use. Apple's commands share
//! the client message-type byte and are listed in `crate::apple::AppleCommand`.
use bytes::{Buf, BufMut};

use crate::model::Size;

/// Standard client-to-server messages.
#[derive(Clone, Copy)]
#[repr(u8)]
pub(crate) enum ClientMessage {
    SetPixelFormat = 0,
    SetEncodings = 2,
    UpdateRequest = 3,
    Key = 4,
    Pointer = 5,
    CutText = 6,
    /// ExtendedDesktopSize layout request (rfbproto, message 251).
    SetDesktopSize = 251,
}

impl ClientMessage {
    pub(crate) const fn id(self) -> u8 {
        self as u8
    }
}

/// Server-to-client messages this viewer reads.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum ServerMessage {
    FramebufferUpdate = 0,
    Bell = 2,
    CutText = 3,
    /// Accepting it in ViewerInfo enables server-originated control traffic even
    /// on a motionless desktop. See iShareScreen, apple_vnc_rfc.md §8.2.1.
    Status = 20,
    /// The folder in which a drag from this viewer ended.
    DropFolder = 30,
    Pasteboard = 31,
    /// The Mac sends this when a drag starts and ends, whether or not ViewerInfo
    /// accepts it. See rootshell-vnc, AppleFileTransferProtocol.swift.
    Drag = 32,
    FileCopy = 34,
}

impl ServerMessage {
    pub(crate) const ALL: [Self; 8] = [
        Self::FramebufferUpdate,
        Self::Bell,
        Self::CutText,
        Self::Status,
        Self::DropFolder,
        Self::Pasteboard,
        Self::Drag,
        Self::FileCopy,
    ];

    pub(crate) fn from_id(id: u8) -> Option<Self> {
        Self::ALL.into_iter().find(|message| *message as u8 == id)
    }
}

/// The event a Mac reports in a status record.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Status {
    /// Someone ended the session at the Mac.
    EndedAtMac,
    PasteboardChanged,
    /// A periodic record. macOS 26.7.3 sends 4. iShareScreen reports 12.
    Alive,
    /// Another user's desktop is now on the Mac's screen.
    UserSwitched,
    /// Display power, permitted control and codes without a known meaning.
    Other,
}

impl Status {
    pub(crate) const PAYLOAD_BYTES: u16 = 4;
    pub(crate) const VERSION: u16 = 1;

    pub(crate) fn from_code(code: u16) -> Self {
        match code {
            1 => Self::EndedAtMac,
            2 => Self::PasteboardChanged,
            4 | 12 => Self::Alive,
            17 => Self::UserSwitched,
            _ => Self::Other,
        }
    }
}

/// The header that pasteboard and drag messages share. A zlib stream with the
/// packed items follows.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct ArchiveHeader {
    /// Only the names of the items are included, not their data.
    pub(crate) names_only: bool,
    /// The request this answers, or the drag it describes.
    pub(crate) id: u32,
    pub(crate) expanded_bytes: u32,
    pub(crate) compressed_bytes: u32,
}

impl ArchiveHeader {
    /// Bytes after the message type.
    pub(crate) const BYTES: usize = 15;

    pub(crate) fn parse(header: &[u8; Self::BYTES]) -> Self {
        let mut fields = &header[..];
        fields.advance(1);
        let names_only = fields.get_u8() & 1 != 0;
        fields.advance(1);
        Self {
            names_only,
            id: fields.get_u32(),
            expanded_bytes: fields.get_u32(),
            compressed_bytes: fields.get_u32(),
        }
    }

    pub(crate) fn encode(&self, message: u8) -> Vec<u8> {
        let mut data = Vec::with_capacity(1 + Self::BYTES);
        data.put_slice(&[message, 0, u8::from(self.names_only), 0]);
        data.put_u32(self.id);
        data.put_u32(self.expanded_bytes);
        data.put_u32(self.compressed_bytes);
        data
    }
}

/// The header of the Mac's answer to a drop. The folder's path follows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct DropFolderHeader {
    /// The ID of the drag.
    pub(crate) id: u32,
    pub(crate) path_bytes: u32,
}

impl DropFolderHeader {
    /// Bytes after the message type.
    pub(crate) const BYTES: usize = 11;
    pub(crate) const MAX_PATH_BYTES: u32 = 64 * 1024;

    pub(crate) fn parse(header: &[u8; Self::BYTES]) -> Self {
        let mut fields = &header[3..];
        Self {
            id: fields.get_u32(),
            path_bytes: fields.get_u32(),
        }
    }
}

/// The header of a file copy message in either direction. One record follows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FileCopyHeader {
    pub(crate) payload_bytes: u32,
}

impl FileCopyHeader {
    /// Bytes after the message type.
    pub(crate) const BYTES: usize = 5;
    pub(crate) const MAX_PAYLOAD_BYTES: u32 = 1024 * 1024;

    pub(crate) fn parse(header: &[u8; Self::BYTES]) -> Self {
        let mut fields = &header[1..];
        Self {
            payload_bytes: fields.get_u32(),
        }
    }

    pub(crate) fn encode(&self, message: u8) -> Vec<u8> {
        let mut data = vec![message, 0];
        data.put_u32(self.payload_bytes);
        data
    }
}

/// FramebufferUpdateRequest for the whole desktop.
pub(crate) struct UpdateRequest {
    pub(crate) size: Size,
    pub(crate) incremental: bool,
}

impl UpdateRequest {
    pub(crate) fn encode(&self) -> Vec<u8> {
        const ORIGIN: u16 = 0;
        let mut data = Vec::with_capacity(10);
        data.put_u8(ClientMessage::UpdateRequest.id());
        data.put_u8(u8::from(self.incremental));
        data.put_u16(ORIGIN);
        data.put_u16(ORIGIN);
        data.put_u16(self.size.width);
        data.put_u16(self.size.height);
        data
    }
}

pub(crate) struct KeyEvent {
    /// X11 key symbol.
    pub(crate) keysym: u32,
    pub(crate) pressed: bool,
}

impl KeyEvent {
    pub(crate) fn encode(&self) -> Vec<u8> {
        let mut data = Vec::with_capacity(8);
        data.put_u8(ClientMessage::Key.id());
        data.put_u8(u8::from(self.pressed));
        data.put_bytes(0, 2);
        data.put_u32(self.keysym);
        data
    }
}

pub(crate) struct PointerEvent {
    /// Position in framebuffer pixels.
    pub(crate) point: (u16, u16),
    /// RFB button mask.
    pub(crate) buttons: u8,
}

impl PointerEvent {
    pub(crate) fn encode(&self) -> Vec<u8> {
        let mut data = Vec::with_capacity(6);
        data.put_u8(ClientMessage::Pointer.id());
        data.put_u8(self.buttons);
        data.put_u16(self.point.0);
        data.put_u16(self.point.1);
        data
    }
}

/// ClientCutText header. The Latin-1 text follows.
pub(crate) struct CutTextHeader {
    pub(crate) text_bytes: u32,
}

impl CutTextHeader {
    pub(crate) fn encode(&self) -> Vec<u8> {
        let mut data = Vec::with_capacity(8);
        data.put_u8(ClientMessage::CutText.id());
        data.put_bytes(0, 3);
        data.put_u32(self.text_bytes);
        data
    }
}

/// SetDesktopSize with the single screen the server announced.
pub(crate) struct DesktopSizeRequest {
    pub(crate) size: Size,
    pub(crate) screen_id: u32,
    pub(crate) screen_flags: u32,
}

impl DesktopSizeRequest {
    pub(crate) fn encode(&self) -> Vec<u8> {
        const SCREEN_COUNT: u8 = 1;
        const ORIGIN: u16 = 0;
        let mut data = Vec::with_capacity(24);
        data.put_u8(ClientMessage::SetDesktopSize.id());
        data.put_u8(0);
        data.put_u16(self.size.width);
        data.put_u16(self.size.height);
        data.put_u8(SCREEN_COUNT);
        data.put_u8(0);
        data.put_u32(self.screen_id);
        data.put_u16(ORIGIN);
        data.put_u16(ORIGIN);
        data.put_u16(self.size.width);
        data.put_u16(self.size.height);
        data.put_u32(self.screen_flags);
        data
    }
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
            let request = UpdateRequest {
                size,
                incremental: pressed,
            };
            assert_eq!(
                request.encode(),
                [3, flag, 0, 0, 0, 0, 0x12, 0x34, 0x56, 0x78]
            );
            let key = KeyEvent {
                keysym: 0x0102_0304,
                pressed,
            };
            assert_eq!(key.encode(), [4, flag, 0, 0, 1, 2, 3, 4]);
        }
        let pointer = PointerEvent {
            point: (0x1234, 0x5678),
            buttons: 0x81,
        };
        assert_eq!(pointer.encode(), [5, 0x81, 0x12, 0x34, 0x56, 0x78]);
        let text = CutTextHeader {
            text_bytes: 0x0102_0304,
        };
        assert_eq!(text.encode(), [6, 0, 0, 0, 1, 2, 3, 4]);
        let desktop = DesktopSizeRequest {
            size,
            screen_id: 0x0102_0304,
            screen_flags: 0x89ab_cdef,
        };
        assert_eq!(
            desktop.encode(),
            [
                251, 0, 0x12, 0x34, 0x56, 0x78, 1, 0, 1, 2, 3, 4, 0, 0, 0, 0, 0x12, 0x34, 0x56,
                0x78, 0x89, 0xab, 0xcd, 0xef,
            ]
        );
    }

    #[test]
    fn archive_headers_survive_a_round_trip() {
        let header = ArchiveHeader {
            names_only: true,
            id: 0x0102_0304,
            expanded_bytes: 0x0506_0708,
            compressed_bytes: 0x090a_0b0c,
        };
        let wire = header.encode(32);
        assert_eq!(wire, [32, 0, 1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
        assert_eq!(
            wire[1..].first_chunk().map(ArchiveHeader::parse),
            Some(header)
        );
    }
}
