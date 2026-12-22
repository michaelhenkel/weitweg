//! Files that the user drags between the Mac and this device.
//!
//! The Mac announces the items of its own drags. The viewer then asks for one
//! copy per item. In the other direction the viewer starts a drag that holds
//! names only. The Mac answers a drop with the folder that receives the items.
//! In both directions a copy is a summary, a header for every file or folder
//! with its data, and an end record. The Mac confirms each item it received.
//! See `THIRD_PARTY_NOTICES.md` for the record layouts.
use std::{
    path::PathBuf,
    sync::Mutex,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

use bytes::{Buf, BufMut};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

use crate::{
    apple::AppleCommand,
    error::Error,
    model::{DraggedItem, Event},
    pasteboard,
    protocol::message::{ArchiveHeader, FileCopyHeader},
};

mod download;
mod upload;

pub(crate) use download::Downloads;
pub(crate) use upload::Upload;

const FILE_URL: &[u8] = b"public.file-url";
/// The Mac reads at most this many bytes of a path.
pub(crate) const MAX_PATH_BYTES: usize = 1279;
/// Items in one drag from this device.
pub(crate) const MAX_ITEMS: usize = 1000;
const VERSION: u16 = 1;

/// Absolute paths of the files and folders in a drag. Text, pictures and other
/// items without a file have none.
pub(crate) fn dragged_paths(header: &ArchiveHeader, compressed: &[u8]) -> Vec<String> {
    let Some(archive) = pasteboard::unpack(header, compressed) else {
        return Vec::new();
    };
    pasteboard::flavors(&archive)
        .unwrap_or_default()
        .into_iter()
        .filter(|(kind, _)| *kind == FILE_URL)
        .filter_map(|(_, url)| file_path(url))
        .collect()
}

pub(crate) fn is_valid(item: &DraggedItem) -> bool {
    const MAX_NAME_BYTES: usize = 1023;
    let name = &item.name;
    !(name.is_empty()
        || name == "."
        || name == ".."
        || name.contains(['/', '\0'])
        || name.len() > MAX_NAME_BYTES)
}

/// Starts a drag on the Mac at its pointer. The files follow after the drop, so
/// only the names in the URLs matter.
pub(crate) fn begin_drag(id: u32, items: &[DraggedItem]) -> Result<Vec<u8>, Error> {
    const ALIASES: &[(&[u8], &[u8])] = &[(b"com.apple.ostype", b"furl")];
    let mut archive = Vec::new();
    for (index, item) in items.iter().enumerate() {
        let url = file_url(index, item);
        pasteboard::pack(&mut archive, FILE_URL, ALIASES, url.as_bytes())?;
    }
    pasteboard::message(AppleCommand::DragFiles.id(), id, &archive)
}

/// Ends a drag that `begin_drag` started, without a drop.
pub(crate) fn cancel_drag(id: u32) -> Vec<u8> {
    let header = ArchiveHeader {
        id,
        ..ArchiveHeader::default()
    };
    header.encode(AppleCommand::DragFiles.id())
}

fn file_url(index: usize, item: &DraggedItem) -> String {
    let mut url = format!("file:///Weitweg/{index}/");
    for &byte in item.name.as_bytes() {
        if byte.is_ascii_alphanumeric() || b"-._~".contains(&byte) {
            url.push(char::from(byte));
        } else {
            url.push_str(&format!("%{byte:02X}"));
        }
    }
    if item.is_folder {
        url.push('/');
    }
    url
}

fn file_path(url: &[u8]) -> Option<String> {
    let rest = url.strip_prefix(b"file://")?;
    let mut rest = rest.strip_prefix(b"localhost").unwrap_or(rest);
    let mut path = Vec::with_capacity(rest.len());
    while let Some((&byte, tail)) = rest.split_first() {
        rest = tail;
        path.push(if byte == b'%' {
            let (digits, tail) = rest.split_first_chunk::<2>()?;
            rest = tail;
            u8::from_str_radix(std::str::from_utf8(digits).ok()?, 16).ok()?
        } else {
            byte
        });
    }
    let path = String::from_utf8(path).ok()?;
    let path = path.trim_end_matches('/');
    let usable = path.starts_with('/') && !path.contains('\0') && path.len() <= MAX_PATH_BYTES;
    usable.then(|| path.to_owned())
}

/// Records inside a file copy message.
#[derive(Clone, Copy)]
#[repr(u16)]
enum CopyCommand {
    StartDownload = 1,
    StartUpload = 2,
    Stop = 5,
    Summary = 100,
    Item = 101,
    Data = 102,
    CompressedData = 103,
    End = 104,
    /// The Mac has stored an uploaded item or could not.
    Stored = 200,
}

/// Asks the Mac to send one file or folder. The ID names this copy in every
/// record that follows.
pub(crate) fn start_download(id: u32, path: &str) -> Result<Vec<u8>, Error> {
    const START_NOW: u32 = 1;
    if path.len() > MAX_PATH_BYTES {
        return Err(Error::Limit);
    }
    let length = u32::try_from(path.len()).map_err(|_| Error::Limit)?;
    let mut body = Vec::with_capacity(path.len() + 11);
    body.put_u32(START_NOW);
    body.put_u16(0);
    body.put_u32(length);
    body.put_slice(path.as_bytes());
    body.put_u8(0);
    record(CopyCommand::StartDownload, id, &body)
}

pub(crate) fn stop(id: u32) -> Result<Vec<u8>, Error> {
    record(CopyCommand::Stop, id, &[])
}

fn record(command: CopyCommand, id: u32, body: &[u8]) -> Result<Vec<u8>, Error> {
    let mut payload = Vec::with_capacity(body.len() + 8);
    payload.put_u16(VERSION);
    payload.put_u16(command as u16);
    payload.put_u32(id);
    payload.put_slice(body);
    let header = FileCopyHeader {
        payload_bytes: u32::try_from(payload.len()).map_err(|_| Error::Limit)?,
    };
    let mut message = header.encode(AppleCommand::CopyFiles.id());
    message.append(&mut payload);
    Ok(message)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ItemKind {
    File,
    Folder,
    /// A symbolic link or another entry that this device cannot keep.
    Other,
}

struct Item {
    kind: ItemKind,
    name: String,
    /// Folders above this item inside the copy.
    level: usize,
    data_bytes: u64,
    resource_bytes: u64,
    modified: Option<SystemTime>,
}

impl Item {
    fn parse(mut body: &[u8]) -> Option<Self> {
        const FINDER_INFO_BYTES: usize = 32;
        const DATE_BYTES: usize = 8;
        let kind = match body.try_get_u8().ok()? {
            1 => ItemKind::File,
            2 => ItemKind::Folder,
            _ => ItemKind::Other,
        };
        skip(&mut body, 1 + FINDER_INFO_BYTES)?;
        let resource_bytes = body.try_get_u64().ok()?;
        let data_bytes = body.try_get_u64().ok()?;
        // Creation, modification, and three dates and a flags word without use here.
        skip(&mut body, DATE_BYTES)?;
        let modified = mac_date(&mut body)?;
        skip(&mut body, 3 * DATE_BYTES + 2)?;
        let level = usize::from(body.try_get_u16().ok()?);
        // The Unix mode and a reserved word.
        skip(&mut body, 6)?;
        let name_bytes = usize::from(body.try_get_u16().ok()?);
        // The length of a link target.
        skip(&mut body, 2)?;
        let name = body.get(..name_bytes)?;
        // The Mac's catalog spells a colon in a name as a slash.
        let name = String::from_utf8_lossy(name).replace('/', ":");
        if name.is_empty() || name == "." || name == ".." || name.contains('\0') {
            return None;
        }
        Some(Self {
            kind,
            name,
            level,
            data_bytes,
            resource_bytes,
            modified,
        })
    }
}

impl Item {
    fn encode(&self) -> Result<Vec<u8>, Error> {
        const FINDER_INFO_BYTES: usize = 32;
        const FOLDER_FLAG: u16 = 0x10;
        let (kind, flags, mode) = match self.kind {
            ItemKind::Folder => (2, FOLDER_FLAG, 0o040_755),
            ItemKind::File | ItemKind::Other => (1, 0, 0o100_644),
        };
        let name = self.name.replace(':', "/");
        let short = |value: usize| u16::try_from(value).map_err(|_| Error::Limit);
        let mut body = Vec::with_capacity(105 + name.len());
        body.put_u8(kind);
        body.put_bytes(0, 1 + FINDER_INFO_BYTES);
        body.put_u64(self.resource_bytes);
        body.put_u64(self.data_bytes);
        // Creation, modification, attribute change and access, then no backup.
        let modified = self.modified.map_or(0, to_mac_date);
        for _ in 0..4 {
            body.put_u64(modified);
        }
        body.put_u64(0);
        body.put_u16(flags);
        body.put_u16(short(self.level)?);
        body.put_u16(mode);
        body.put_u32(0);
        body.put_u16(short(name.len())?);
        body.put_u16(0);
        body.put_slice(name.as_bytes());
        body.put_u8(0);
        Ok(body)
    }
}

fn skip(fields: &mut &[u8], bytes: usize) -> Option<()> {
    *fields = fields.get(bytes..)?;
    Some(())
}

const SECONDS_TO_UNIX: u64 = 2_082_844_800;

/// 48 bits of seconds since 1904, then a 16-bit fraction.
fn mac_date(fields: &mut &[u8]) -> Option<Option<SystemTime>> {
    let seconds = fields.try_get_u64().ok()? >> 16;
    Some(
        seconds
            .checked_sub(SECONDS_TO_UNIX)
            .and_then(|seconds| UNIX_EPOCH.checked_add(Duration::from_secs(seconds))),
    )
}

fn to_mac_date(date: SystemTime) -> u64 {
    let since = date.duration_since(UNIX_EPOCH).unwrap_or_default();
    (since.as_secs() + SECONDS_TO_UNIX) << 16
}

enum Order {
    Start { id: u32, folder: PathBuf },
    Cancel { id: u32 },
}

/// An upload that the Mac has not confirmed completely. Its items use
/// consecutive IDs.
struct UploadHandle {
    first: u32,
    count: u32,
    cancel: CancellationToken,
    stored: mpsc::Sender<(u32, i16)>,
}

impl UploadHandle {
    fn includes(&self, id: u32) -> bool {
        id.checked_sub(self.first)
            .is_some_and(|offset| offset < self.count)
    }
}

/// Copies in both directions, shared by the reader and the writer. The writer
/// notes a download before it tells the Mac, so the reader knows the copy before
/// its first record arrives.
pub(crate) struct FileTransfers {
    events: mpsc::Sender<Event>,
    orders: Mutex<Vec<Order>>,
    uploads: Mutex<Vec<UploadHandle>>,
}

impl FileTransfers {
    pub(crate) fn new(events: mpsc::Sender<Event>) -> Self {
        Self {
            events,
            orders: Mutex::default(),
            uploads: Mutex::default(),
        }
    }

    pub(crate) fn start_download(&self, id: u32, folder: PathBuf) -> Result<(), Error> {
        self.order(Order::Start { id, folder })
    }

    pub(crate) fn cancel_download(&self, id: u32) -> Result<(), Error> {
        self.order(Order::Cancel { id })
    }

    /// The upload stops its records on the Mac after the last one it sent.
    pub(crate) fn cancel_upload(&self, id: u32) -> Result<(), Error> {
        let uploads = self.uploads.lock().map_err(|_| Error::Worker)?;
        for upload in uploads.iter().filter(|upload| upload.first == id) {
            upload.cancel.cancel();
        }
        Ok(())
    }

    fn order(&self, order: Order) -> Result<(), Error> {
        self.orders.lock().map_err(|_| Error::Worker)?.push(order);
        Ok(())
    }

    fn take_orders(&self) -> Result<Vec<Order>, Error> {
        let mut orders = self.orders.lock().map_err(|_| Error::Worker)?;
        Ok(std::mem::take(&mut *orders))
    }

    /// Passes the Mac's confirmation of an uploaded item on. Returns whether
    /// the record belongs to an upload.
    fn stored(&self, id: u32, command: u16, mut body: &[u8]) -> Result<bool, Error> {
        let uploads = self.uploads.lock().map_err(|_| Error::Worker)?;
        let Some(upload) = uploads.iter().find(|upload| upload.includes(id)) else {
            return Ok(false);
        };
        if command == CopyCommand::Stored as u16
            && let Ok(status) = body.try_get_i16()
        {
            // The channel holds one confirmation for every item.
            let _ = upload.stored.try_send((id, status));
        }
        Ok(true)
    }
}

/// One record from the Mac, for a copy in either direction.
pub(crate) async fn receive(
    files: &FileTransfers,
    downloads: &mut Downloads,
    mut payload: Vec<u8>,
) -> Result<Option<Event>, Error> {
    let mut fields = &payload[..];
    let (Ok(VERSION), Ok(command), Ok(id)) = (
        fields.try_get_u16(),
        fields.try_get_u16(),
        fields.try_get_u32(),
    ) else {
        return Ok(None);
    };
    if files.stored(id, command, fields)? {
        return Ok(None);
    }
    let start = payload.len() - fields.len();
    downloads
        .receive(id, command, payload.split_off(start))
        .await
}

#[cfg(test)]
mod tests;
