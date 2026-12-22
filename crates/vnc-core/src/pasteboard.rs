//! Text exchange with the Mac's pasteboard on the control stream.
//!
//! The Mac announces a change with a status record. The viewer asks for the
//! flavor names first and for the data only when they include ordinary text.
//! See `THIRD_PARTY_NOTICES.md` for the sources of the record formats.
use std::io::{Read, Write};

use flate2::{Compression, read::ZlibDecoder, write::ZlibEncoder};

use bytes::BufMut;

use crate::{
    apple::AppleCommand,
    error::Error,
    model::MAX_TEXT_BYTES,
    protocol::message::{ArchiveHeader, Status},
};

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

    pub(crate) fn on_status(&mut self, status: Status) -> Option<Records> {
        match status {
            Status::PasteboardChanged => Some(vec![self.request_flavors()]),
            // Another user's agent does not know that this viewer is listening.
            Status::UserSwitched => Some(vec![monitor(true), self.request_flavors()]),
            Status::EndedAtMac | Status::Alive | Status::Other => None,
        }
    }

    fn request_flavors(&mut self) -> Vec<u8> {
        // Zero belongs to requests for data.
        self.request = self.request.checked_add(1).unwrap_or(1);
        fetch(true, self.request)
    }

    pub(crate) fn is_outdated(&self, reply: &Reply) -> bool {
        reply.0.names_only && reply.0.id != 0 && reply.0.id != self.request
    }
}

fn monitor(enabled: bool) -> Vec<u8> {
    const START: u8 = 1;
    const STOP: u8 = 2;
    let mut message = vec![AppleCommand::MonitorPasteboard.id(), 0, 0];
    message.put_u8(if enabled { START } else { STOP });
    message.put_bytes(0, 4);
    message
}

fn fetch(flavors_only: bool, request: u32) -> Vec<u8> {
    let mut message = vec![AppleCommand::FetchPasteboard.id()];
    message.put_u8(u8::from(flavors_only));
    message.put_bytes(0, 2);
    message.put_u32(request);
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
    pack(&mut archive, UTF8_TEXT, &[], text.as_bytes())?;
    let message = message(AppleCommand::SendPasteboard.id(), 0, &archive)?;
    Ok(vec![monitor(false), message, monitor(true)])
}

/// Adds an item with one flavor to an archive. Aliases repeat its type in
/// older notations.
pub(crate) fn pack(
    archive: &mut Vec<u8>,
    flavor: &[u8],
    aliases: &[(&[u8], &[u8])],
    data: &[u8],
) -> Result<(), Error> {
    const FLAVORS: u32 = 1;
    const FLAGS: u32 = 0;
    let blob = |archive: &mut Vec<u8>, data: &[u8]| -> Result<(), Error> {
        archive.put_u32(length(data)?);
        archive.put_slice(data);
        Ok(())
    };
    archive.put_u32(FLAVORS);
    blob(archive, flavor)?;
    archive.put_u32(FLAGS);
    archive.put_u32(u32::try_from(aliases.len()).map_err(|_| Error::Limit)?);
    for (notation, name) in aliases {
        blob(archive, notation)?;
        blob(archive, name)?;
    }
    blob(archive, data)
}

/// A complete message with a compressed archive.
pub(crate) fn message(kind: u8, id: u32, archive: &[u8]) -> Result<Vec<u8>, Error> {
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(archive)?;
    let compressed = encoder.finish()?;
    let header = ArchiveHeader {
        names_only: false,
        id,
        expanded_bytes: length(archive)?,
        compressed_bytes: length(&compressed)?,
    };
    let mut message = header.encode(kind);
    message.extend_from_slice(&compressed);
    Ok(message)
}

fn length(data: &[u8]) -> Result<u32, Error> {
    u32::try_from(data.len()).map_err(|_| Error::Limit)
}

/// A pasteboard message from the Mac.
pub(crate) struct Reply(pub(crate) ArchiveHeader);

#[derive(Debug, PartialEq)]
pub(crate) enum Contents {
    /// Empty, a picture, a file, a password or too large.
    NoText,
    TextAvailable,
    Text(String),
}

impl Reply {
    /// The message length is known, so malformed contents cannot desynchronize
    /// the connection. Treat them as a pasteboard without text.
    pub(crate) fn contents(&self, compressed: &[u8]) -> Contents {
        self.text(compressed).unwrap_or(Contents::NoText)
    }

    fn text(&self, compressed: &[u8]) -> Option<Contents> {
        let archive = unpack(&self.0, compressed)?;
        let flavors = flavors(&archive)?;
        let find = |kind: &[u8]| flavors.iter().find(|(name, _)| *name == kind);
        if find(CONCEALED).is_some() {
            return None;
        }
        if self.0.names_only {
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

/// Whether an archive is small enough to keep.
pub(crate) fn fits(header: &ArchiveHeader) -> bool {
    header.compressed_bytes as usize <= MAX_COMPRESSED_BYTES
        && header.expanded_bytes as usize <= MAX_ARCHIVE_BYTES
}

pub(crate) fn unpack(header: &ArchiveHeader, compressed: &[u8]) -> Option<Vec<u8>> {
    if !fits(header) {
        return None;
    }
    let mut archive = vec![0; header.expanded_bytes as usize];
    ZlibDecoder::new(compressed).read_exact(&mut archive).ok()?;
    Some(archive)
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
pub(crate) fn flavors(mut archive: &[u8]) -> Option<Vec<(&[u8], &[u8])>> {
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
