//! Copies from the Mac into a folder of this device.
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions},
    io::Write,
    path::PathBuf,
    sync::Arc,
    time::{Duration, Instant, SystemTime},
};

use bytes::Buf;
use flate2::{Decompress, FlushDecompress};

use super::{CopyCommand, FileTransfers, Item, ItemKind, Order, skip};
use crate::{
    error::Error,
    model::{DownloadFailure, Downloaded, Event},
};

const MAX_EXPANDED_CHUNK: u32 = 4 * 1024 * 1024;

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

/// The reader's side of all copies in progress.
pub(crate) struct Downloads {
    files: Arc<FileTransfers>,
    active: HashMap<u32, Download>,
}

impl Downloads {
    pub(crate) fn new(files: Arc<FileTransfers>) -> Self {
        Self {
            files,
            active: HashMap::new(),
        }
    }

    /// Stores one record from the Mac. Records of unknown and cancelled copies
    /// are ignored.
    pub(crate) async fn receive(
        &mut self,
        id: u32,
        command: u16,
        body: Vec<u8>,
    ) -> Result<Option<Event>, Error> {
        for order in self.files.take_orders()? {
            match order {
                Order::Start { id, folder } => {
                    self.active.insert(id, Download::new(id, folder));
                }
                Order::Cancel { id } => {
                    self.active.remove(&id);
                }
            }
        }
        let Some(mut download) = self.active.remove(&id) else {
            return Ok(None);
        };
        let (download, event) = tokio::task::spawn_blocking(move || {
            let event = download.receive(command, &body);
            (download, event)
        })
        .await
        .map_err(|_| Error::Worker)?;
        if !matches!(event, Some(Event::Downloaded { .. })) {
            self.active.insert(id, download);
        }
        Ok(event)
    }

    #[cfg(test)]
    pub(crate) fn is_idle(&self) -> bool {
        self.active.is_empty()
    }
}
