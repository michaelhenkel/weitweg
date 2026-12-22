//! Files that the user drags from the Mac's desktop to this device.
//!
//! The Mac announces the dragged items. The viewer then asks for one copy per
//! item. Each arrives as a summary, a header for every file or folder with its
//! data, and an end record. See `THIRD_PARTY_NOTICES.md` for the record layouts.
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    io::Write,
    path::PathBuf,
    sync::{Arc, Mutex},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use bytes::{Buf, BufMut};
use flate2::{Decompress, FlushDecompress};

use crate::{
    apple::AppleCommand,
    error::Error,
    model::{DownloadFailure, Downloaded, Event},
    pasteboard,
    protocol::message::{ArchiveHeader, FileCopyHeader},
};

const FILE_URL: &[u8] = b"public.file-url";
/// The Mac reads at most this many bytes of a path.
pub(crate) const MAX_PATH_BYTES: usize = 1279;
const MAX_EXPANDED_CHUNK: u32 = 4 * 1024 * 1024;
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
    Stop = 5,
    Summary = 100,
    Item = 101,
    Data = 102,
    CompressedData = 103,
    End = 104,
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

fn skip(fields: &mut &[u8], bytes: usize) -> Option<()> {
    *fields = fields.get(bytes..)?;
    Some(())
}

/// 48 bits of seconds since 1904, then a 16-bit fraction.
fn mac_date(fields: &mut &[u8]) -> Option<Option<SystemTime>> {
    const SECONDS_TO_UNIX: u64 = 2_082_844_800;
    let seconds = fields.try_get_u64().ok()? >> 16;
    Some(
        seconds
            .checked_sub(SECONDS_TO_UNIX)
            .and_then(|seconds| UNIX_EPOCH.checked_add(Duration::from_secs(seconds))),
    )
}

struct OpenFile {
    file: File,
    modified: Option<SystemTime>,
    data_left: u64,
    resource_left: u64,
}

/// One file or folder on its way into a folder of this device.
struct Download {
    id: u32,
    /// The destination, then the folder at each level of the current item.
    parents: Vec<PathBuf>,
    top: Option<PathBuf>,
    open: Option<OpenFile>,
    /// One zlib stream spans all compressed records of a copy.
    inflater: Decompress,
    total: u64,
    received: u64,
    complete: bool,
    reported: Instant,
}

impl Download {
    fn new(id: u32, folder: PathBuf) -> Self {
        Self {
            id,
            parents: vec![folder],
            top: None,
            open: None,
            inflater: Decompress::new(true),
            total: 0,
            received: 0,
            complete: true,
            reported: Instant::now(),
        }
    }

    /// Handles one record and returns what the user should know about it. The
    /// copy is over after `Event::Downloaded`, even if the Mac still sends data.
    fn receive(&mut self, command: u16, body: &[u8]) -> Option<Event> {
        const PROGRESS_INTERVAL: Duration = Duration::from_millis(100);
        if command == CopyCommand::End as u16 {
            return Some(self.finish(body));
        }
        if let Err(failure) = self.store(command, body) {
            return Some(Event::Downloaded {
                id: self.id,
                result: Err(failure),
            });
        }
        if self.reported.elapsed() < PROGRESS_INTERVAL {
            return None;
        }
        self.reported = Instant::now();
        Some(Event::DownloadProgress {
            id: self.id,
            received: self.received,
            total: self.total,
        })
    }

    fn store(&mut self, command: u16, mut body: &[u8]) -> Result<(), DownloadFailure> {
        const INCOMPLETE: DownloadFailure = DownloadFailure::Incomplete;
        if command == CopyCommand::Summary as u16 {
            skip(&mut body, 8).ok_or(INCOMPLETE)?;
            self.total = body.try_get_u64().map_err(|_| INCOMPLETE)?;
        } else if command == CopyCommand::Item as u16 {
            self.create(Item::parse(body).ok_or(INCOMPLETE)?)?;
        } else if command == CopyCommand::Data as u16 {
            let length = body.try_get_u32().map_err(|_| INCOMPLETE)? as usize;
            self.write(body.get(..length).ok_or(INCOMPLETE)?)?;
        } else if command == CopyCommand::CompressedData as u16 {
            skip(&mut body, 2).ok_or(INCOMPLETE)?;
            let expanded = body.try_get_u32().map_err(|_| INCOMPLETE)?;
            let length = body.try_get_u32().map_err(|_| INCOMPLETE)? as usize;
            let data = body.get(..length).ok_or(INCOMPLETE)?;
            let data = self.expand(data, expanded).ok_or(INCOMPLETE)?;
            self.write(&data)?;
        }
        Ok(())
    }

    fn expand(&mut self, compressed: &[u8], expanded: u32) -> Option<Vec<u8>> {
        if expanded > MAX_EXPANDED_CHUNK {
            return None;
        }
        let expanded = expanded as usize;
        let mut data = Vec::with_capacity(expanded);
        self.inflater
            .decompress_vec(compressed, &mut data, FlushDecompress::Sync)
            .ok()?;
        (data.len() == expanded).then_some(data)
    }

    fn create(&mut self, item: Item) -> Result<(), DownloadFailure> {
        self.close()?;
        if item.level >= self.parents.len() {
            return Err(DownloadFailure::Incomplete);
        }
        self.parents.truncate(item.level + 1);
        let path = self.parents[item.level].join(&item.name);
        match item.kind {
            // A link could point at files outside this copy.
            ItemKind::Other => {
                self.complete = false;
                return Ok(());
            }
            ItemKind::Folder => {
                fs::create_dir(&path).map_err(|_| DownloadFailure::Storage)?;
                self.parents.push(path.clone());
            }
            ItemKind::File => {
                // Never write through an entry that already exists.
                let file = OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .open(&path)
                    .map_err(|_| DownloadFailure::Storage)?;
                self.open = Some(OpenFile {
                    file,
                    modified: item.modified,
                    data_left: item.data_bytes,
                    resource_left: item.resource_bytes,
                });
            }
        }
        if item.level == 0 && self.top.is_none() {
            self.top = Some(path);
        }
        Ok(())
    }

    fn write(&mut self, bytes: &[u8]) -> Result<(), DownloadFailure> {
        let open = self.open.as_mut().ok_or(DownloadFailure::Incomplete)?;
        let length = bytes.len() as u64;
        let data = usize::try_from(open.data_left.min(length)).unwrap_or(bytes.len());
        open.file
            .write_all(&bytes[..data])
            .map_err(|_| DownloadFailure::Storage)?;
        open.data_left -= data as u64;
        // A resource fork follows the data. This device has no place for it.
        let resource = length - data as u64;
        open.resource_left = open
            .resource_left
            .checked_sub(resource)
            .ok_or(DownloadFailure::Incomplete)?;
        self.received += length;
        Ok(())
    }

    fn close(&mut self) -> Result<(), DownloadFailure> {
        let Some(open) = self.open.take() else {
            return Ok(());
        };
        if open.data_left > 0 {
            return Err(DownloadFailure::Incomplete);
        }
        if let Some(modified) = open.modified {
            // A lost date does not make the copy unusable.
            let _ = open.file.set_modified(modified);
        }
        Ok(())
    }

    fn finish(&mut self, mut body: &[u8]) -> Event {
        // The Mac writes this status in its own byte order.
        let refused = body.try_get_u32_le().is_ok_and(|status| status != 0);
        let result = match (self.close(), self.top.take()) {
            _ if refused => Err(DownloadFailure::Refused),
            (Err(failure), _) => Err(failure),
            (Ok(()), None) => Err(DownloadFailure::Refused),
            (Ok(()), Some(path)) => Ok(Downloaded {
                path,
                complete: self.complete,
            }),
        };
        Event::Downloaded {
            id: self.id,
            result,
        }
    }
}

enum Order {
    Start { id: u32, folder: PathBuf },
    Cancel { id: u32 },
}

/// Copies the user asked for or cancelled. The writer notes each before it
/// tells the Mac, so the reader knows a copy before its first record arrives.
#[derive(Default)]
pub(crate) struct DownloadOrders(Mutex<Vec<Order>>);

impl DownloadOrders {
    pub(crate) fn start(&self, id: u32, folder: PathBuf) -> Result<(), Error> {
        self.push(Order::Start { id, folder })
    }

    pub(crate) fn cancel(&self, id: u32) -> Result<(), Error> {
        self.push(Order::Cancel { id })
    }

    fn push(&self, order: Order) -> Result<(), Error> {
        self.0.lock().map_err(|_| Error::Worker)?.push(order);
        Ok(())
    }
}

/// The reader's side of all copies in progress.
pub(crate) struct Downloads {
    orders: Arc<DownloadOrders>,
    active: HashMap<u32, Download>,
}

impl Downloads {
    pub(crate) fn new(orders: Arc<DownloadOrders>) -> Self {
        Self {
            orders,
            active: HashMap::new(),
        }
    }

    /// Stores one message from the Mac. Records of unknown and cancelled
    /// copies are ignored.
    pub(crate) async fn receive(&mut self, payload: Vec<u8>) -> Result<Option<Event>, Error> {
        let orders = std::mem::take(&mut *self.orders.0.lock().map_err(|_| Error::Worker)?);
        for order in orders {
            match order {
                Order::Start { id, folder } => {
                    self.active.insert(id, Download::new(id, folder));
                }
                Order::Cancel { id } => {
                    self.active.remove(&id);
                }
            }
        }
        let mut fields = &payload[..];
        let (Ok(VERSION), Ok(command), Ok(id)) = (
            fields.try_get_u16(),
            fields.try_get_u16(),
            fields.try_get_u32(),
        ) else {
            return Ok(None);
        };
        let Some(mut download) = self.active.remove(&id) else {
            return Ok(None);
        };
        let start = payload.len() - fields.len();
        let (download, event) = tokio::task::spawn_blocking(move || {
            let event = download.receive(command, &payload[start..]);
            (download, event)
        })
        .await
        .map_err(|_| Error::Worker)?;
        if !matches!(event, Some(Event::Downloaded { .. })) {
            self.active.insert(id, download);
        }
        Ok(event)
    }
}

#[cfg(test)]
mod tests;
