//! Text exchange with the Mac's pasteboard on the control stream.
//!
//! The Mac announces a change with a status record. The viewer asks for the
//! flavor names first and for the data only when they include ordinary text.
//! See `THIRD_PARTY_NOTICES.md` for the sources of the record formats.
use std::io::{Read, Write};

use flate2::{Compression, read::ZlibDecoder, write::ZlibEncoder};

use crate::{apple::AppleCommand, error::Error, model::MAX_TEXT_BYTES};

/// Complete control messages, each sent as its own encrypted record.
pub(crate) type Records = Vec<Vec<u8>>;

const UTF8_TEXT: &[u8] = b"public.utf8-plain-text";
const UTF16_TEXT: &[u8] = b"public.utf16-plain-text";
/// Password managers mark a secret with this flavor (nspasteboard.org).
const CONCEALED: &[u8] = b"org.nspasteboard.ConcealedType";
const MAX_COMPRESSED_BYTES: usize = 8 * 1024 * 1024;
const MAX_ARCHIVE_BYTES: usize = 32 * 1024 * 1024;

/// Tracks which flavor list is the latest one requested.
#[derive(Default)]
pub(crate) struct Pasteboard {
    started: bool,
    request: u32,
}

impl Pasteboard {
    /// Begin once per connection, after the Mac has started to send updates.
    pub(crate) fn start(&mut self) -> Option<Records> {
        if std::mem::replace(&mut self.started, true) {
            return None;
        }
        Some(vec![monitor(true), self.request_flavors()])
    }

    pub(crate) fn on_status(&mut self, status: u16) -> Option<Records> {
        const CHANGED: u16 = 2;
        const USER_SESSION_CHANGED: u16 = 11;
        match status {
            CHANGED => Some(vec![self.request_flavors()]),
            // Another user's agent does not know that this viewer is listening.
            USER_SESSION_CHANGED => Some(vec![monitor(true), self.request_flavors()]),
            _ => None,
        }
    }

    fn request_flavors(&mut self) -> Vec<u8> {
        // Zero belongs to requests for data.
        self.request = self.request.checked_add(1).unwrap_or(1);
        fetch(true, self.request)
    }

    pub(crate) fn is_outdated(&self, reply: &Reply) -> bool {
        reply.flavors_only && reply.request != 0 && reply.request != self.request
    }
}

fn monitor(enabled: bool) -> Vec<u8> {
    const START: u8 = 1;
    const STOP: u8 = 2;
    let action = if enabled { START } else { STOP };
    vec![
        AppleCommand::MonitorPasteboard.id(),
        0,
        0,
        action,
        0,
        0,
        0,
        0,
    ]
}

fn fetch(flavors_only: bool, request: u32) -> Vec<u8> {
    let mut message = vec![
        AppleCommand::FetchPasteboard.id(),
        u8::from(flavors_only),
        0,
        0,
    ];
    message.extend_from_slice(&request.to_be_bytes());
    message
}

pub(crate) fn fetch_data() -> Records {
    vec![fetch(false, 0)]
}

/// Replace the Mac's pasteboard. Monitoring pauses so that the Mac does not
/// announce this viewer's own text as a new copy.
pub(crate) fn replace(text: &str) -> Result<Records, Error> {
    if text.len() > MAX_TEXT_BYTES {
        return Err(Error::Limit);
    }
    let mut archive = Vec::with_capacity(text.len() + 64);
    let mut word = |value: usize, data: &[u8]| -> Result<(), Error> {
        let value = u32::try_from(value).map_err(|_| Error::Limit)?;
        archive.extend_from_slice(&value.to_be_bytes());
        archive.extend_from_slice(data);
        Ok(())
    };
    word(1, &[])?;
    word(UTF8_TEXT.len(), UTF8_TEXT)?;
    // A reserved word, then the number of aliases.
    word(0, &[])?;
    word(0, &[])?;
    word(text.len(), text.as_bytes())?;
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(&archive)?;
    let compressed = encoder.finish()?;
    let mut message = vec![0; 8];
    message[0] = AppleCommand::SendPasteboard.id();
    for length in [archive.len(), compressed.len()] {
        let length = u32::try_from(length).map_err(|_| Error::Limit)?;
        message.extend_from_slice(&length.to_be_bytes());
    }
    message.extend_from_slice(&compressed);
    Ok(vec![monitor(false), message, monitor(true)])
}

/// The header of a pasteboard message from the Mac.
pub(crate) struct Reply {
    flavors_only: bool,
    request: u32,
    archive_bytes: usize,
    pub(crate) compressed_bytes: usize,
}

#[derive(Debug, PartialEq)]
pub(crate) enum Contents {
    /// Empty, a picture, a file, a password or too large.
    NoText,
    TextAvailable,
    Text(String),
}

impl Reply {
    /// Header bytes after the message type.
    pub(crate) const HEADER_BYTES: usize = 15;

    pub(crate) fn parse(header: &[u8; Self::HEADER_BYTES]) -> Self {
        let word = |at: usize| {
            u32::from_be_bytes([header[at], header[at + 1], header[at + 2], header[at + 3]])
        };
        Self {
            flavors_only: header[1] & 1 != 0,
            request: word(3),
            archive_bytes: word(7) as usize,
            compressed_bytes: word(11) as usize,
        }
    }

    pub(crate) fn fits(&self) -> bool {
        self.compressed_bytes <= MAX_COMPRESSED_BYTES && self.archive_bytes <= MAX_ARCHIVE_BYTES
    }

    /// The message length is known, so malformed contents cannot desynchronize
    /// the connection. Treat them as a pasteboard without text.
    pub(crate) fn contents(&self, compressed: &[u8]) -> Contents {
        self.text(compressed).unwrap_or(Contents::NoText)
    }

    fn text(&self, compressed: &[u8]) -> Option<Contents> {
        if !self.fits() {
            return None;
        }
        let mut archive = vec![0; self.archive_bytes];
        ZlibDecoder::new(compressed).read_exact(&mut archive).ok()?;
        let flavors = flavors(&archive)?;
        let find = |kind: &[u8]| flavors.iter().find(|(name, _)| *name == kind);
        if find(CONCEALED).is_some() {
            return None;
        }
        if self.flavors_only {
            return find(UTF8_TEXT)
                .or(find(UTF16_TEXT))
                .map(|_| Contents::TextAvailable);
        }
        let text = match find(UTF8_TEXT) {
            Some((_, data)) => String::from_utf8_lossy(data).into_owned(),
            None => utf16(find(UTF16_TEXT)?.1),
        };
        (text.len() <= MAX_TEXT_BYTES).then_some(Contents::Text(text))
    }
}

fn utf16(data: &[u8]) -> String {
    let (data, little_endian) = match data {
        [0xff, 0xfe, rest @ ..] => (rest, true),
        [0xfe, 0xff, rest @ ..] => (rest, false),
        _ => (data, false),
    };
    let units = data.chunks_exact(2).map(|pair| {
        let pair = [pair[0], pair[1]];
        if little_endian {
            u16::from_le_bytes(pair)
        } else {
            u16::from_be_bytes(pair)
        }
    });
    char::decode_utf16(units)
        .map(|unit| unit.unwrap_or(char::REPLACEMENT_CHARACTER))
        .collect()
}

/// Names and data of every flavor. An archive holds items back to back. Each
/// starts with its flavor count. Aliases repeat the type in older notations.
fn flavors(mut archive: &[u8]) -> Option<Vec<(&[u8], &[u8])>> {
    fn word(input: &mut &[u8]) -> Option<u32> {
        let (word, rest) = input.split_first_chunk::<4>()?;
        *input = rest;
        Some(u32::from_be_bytes(*word))
    }
    fn blob<'a>(input: &mut &'a [u8]) -> Option<&'a [u8]> {
        let length = word(input)? as usize;
        let (blob, rest) = input.split_at_checked(length)?;
        *input = rest;
        Some(blob)
    }
    let mut flavors = Vec::new();
    while !archive.is_empty() {
        for _ in 0..word(&mut archive)? {
            let name = blob(&mut archive)?;
            word(&mut archive)?;
            for _ in 0..word(&mut archive)? {
                blob(&mut archive)?;
                blob(&mut archive)?;
            }
            flavors.push((name, blob(&mut archive)?));
        }
    }
    Some(flavors)
}

#[cfg(test)]
pub(crate) mod tests;
