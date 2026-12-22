//! Copies from this device into the folder that received a drop on the Mac.
use std::{
    collections::BTreeSet,
    fs::{self, File},
    io::{self, Read},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use bytes::BufMut;
use tokio::{sync::mpsc, task::spawn_blocking, time::timeout};
use tokio_util::sync::CancellationToken;

use super::{CopyCommand, FileTransfers, Item, ItemKind, UploadHandle, record, stop};
use crate::{
    error::Error,
    model::{Event, UploadFailure},
};

/// Input waits for one record at most, so records stay small.
const DATA_BYTES: usize = 16 * 1024;
const READ_BYTES: u64 = 256 * 1024;
const MAX_ENTRIES: usize = 20_000;
const MAX_DEPTH: usize = 64;
/// How long the Mac may take to confirm items after their last byte.
const CONFIRMATION: Duration = Duration::from_secs(60);

/// Why an upload ended early.
enum Stop {
    Failed(UploadFailure),
    /// The connection is gone, which the session reports itself.
    Disconnected,
}

impl From<UploadFailure> for Stop {
    fn from(failure: UploadFailure) -> Self {
        Self::Failed(failure)
    }
}

/// Files and folders of one drop.
pub(crate) struct Upload {
    pub(crate) id: u32,
    pub(crate) sources: Vec<PathBuf>,
    /// The Mac's folder.
    pub(crate) folder: String,
    /// Complete messages, written whenever no input waits.
    pub(crate) messages: mpsc::Sender<Vec<u8>>,
    pub(crate) files: Arc<FileTransfers>,
}

impl Upload {
    pub(crate) async fn run(self) -> Result<(), Error> {
        let count = u32::try_from(self.sources.len()).map_err(|_| Error::Limit)?;
        let (stored, mut confirmations) = mpsc::channel(self.sources.len().max(1));
        let cancel = CancellationToken::new();
        self.files
            .uploads
            .lock()
            .map_err(|_| Error::Worker)?
            .push(UploadHandle {
                first: self.id,
                count,
                cancel: cancel.clone(),
                stored,
            });
        let mut open: BTreeSet<u32> = (self.id..self.id.saturating_add(count)).collect();
        let result = tokio::select! {
            biased;
            () = cancel.cancelled() => None,
            result = self.transfer(&mut confirmations, &mut open) => Some(result),
        };
        self.files
            .uploads
            .lock()
            .map_err(|_| Error::Worker)?
            .retain(|upload| upload.first != self.id);
        let failure = match result {
            Some(Err(Stop::Disconnected)) => return Ok(()),
            Some(Ok(())) => None,
            Some(Err(Stop::Failed(failure))) => Some(failure),
            None => Some(UploadFailure::Cancelled),
        };
        if failure.is_some() {
            for id in open {
                if self.messages.send(stop(id)?).await.is_err() {
                    return Ok(());
                }
            }
        }
        let event = Event::Uploaded {
            id: self.id,
            failure,
        };
        let _ = self.files.events.send(event).await;
        Ok(())
    }

    async fn transfer(
        &self,
        confirmations: &mut mpsc::Receiver<(u32, i16)>,
        open: &mut BTreeSet<u32>,
    ) -> Result<(), Stop> {
        tokio::select! {
            biased;
            stop = refused(confirmations, open) => return Err(stop),
            result = self.send_items() => result?,
        }
        while !open.is_empty() {
            let (id, status) = timeout(CONFIRMATION, confirmations.recv())
                .await
                .map_err(|_| UploadFailure::Unconfirmed)?
                .ok_or(Stop::Disconnected)?;
            confirm(id, status, open)?;
        }
        Ok(())
    }

    async fn send_items(&self) -> Result<(), Stop> {
        let sources = self.sources.clone();
        let items = spawn_blocking(move || {
            let items = sources.iter().map(|path| entries(path));
            items.collect::<io::Result<Vec<_>>>()
        })
        .await
        .map_err(|_| UploadFailure::Unreadable)?
        .map_err(|_| UploadFailure::Unreadable)?;
        let mut progress = Progress {
            id: self.id,
            sent: 0,
            total: items
                .iter()
                .flatten()
                .map(|entry| entry.item.data_bytes)
                .sum(),
            reported: Instant::now(),
        };
        // The Mac waits for the first record of every dropped item.
        for (id, _) in (self.id..).zip(&items) {
            self.send(CopyCommand::StartUpload, id, &self.start()?)
                .await?;
        }
        for (id, entries) in (self.id..).zip(items) {
            self.send(CopyCommand::Summary, id, &summary(&entries))
                .await?;
            for entry in entries {
                let header = entry.item.encode().map_err(|_| UploadFailure::Unreadable)?;
                self.send(CopyCommand::Item, id, &header).await?;
                if let Some(path) = entry.source {
                    self.send_data(id, path, entry.item.data_bytes, &mut progress)
                        .await?;
                }
            }
            self.send(CopyCommand::End, id, &[]).await?;
        }
        Ok(())
    }

    fn start(&self) -> Result<Vec<u8>, UploadFailure> {
        let length = u32::try_from(self.folder.len()).map_err(|_| UploadFailure::Refused)?;
        let mut body = vec![0; 6];
        body.put_u32(length);
        body.put_slice(self.folder.as_bytes());
        body.put_u8(0);
        Ok(body)
    }

    async fn send_data(
        &self,
        id: u32,
        path: PathBuf,
        bytes: u64,
        progress: &mut Progress,
    ) -> Result<(), Stop> {
        let mut file = spawn_blocking(move || File::open(path))
            .await
            .map_err(|_| UploadFailure::Unreadable)?
            .map_err(|_| UploadFailure::Unreadable)?;
        let mut left = bytes;
        while left > 0 {
            let count = left.min(READ_BYTES);
            let read = spawn_blocking(move || {
                let mut block = vec![0; count as usize];
                file.read_exact(&mut block).map(|()| (file, block))
            });
            let (same, block) = read
                .await
                .map_err(|_| UploadFailure::Unreadable)?
                // The file became shorter or is no longer readable.
                .map_err(|_| UploadFailure::Unreadable)?;
            file = same;
            for part in block.chunks(DATA_BYTES) {
                let mut body = Vec::with_capacity(4 + part.len());
                body.put_u32(part.len() as u32);
                body.put_slice(part);
                self.send(CopyCommand::Data, id, &body).await?;
                if let Some(event) = progress.add(part.len()) {
                    // The next report replaces one that finds no room.
                    let _ = self.files.events.try_send(event);
                }
            }
            left -= count;
        }
        Ok(())
    }

    async fn send(&self, command: CopyCommand, id: u32, body: &[u8]) -> Result<(), Stop> {
        let message = record(command, id, body).map_err(|_| UploadFailure::Unreadable)?;
        self.messages
            .send(message)
            .await
            .map_err(|_| Stop::Disconnected)
    }
}

/// Collects confirmations while data is still on its way. Returns once the Mac
/// refuses an item.
async fn refused(confirmations: &mut mpsc::Receiver<(u32, i16)>, open: &mut BTreeSet<u32>) -> Stop {
    while let Some((id, status)) = confirmations.recv().await {
        if let Err(failure) = confirm(id, status, open) {
            return failure.into();
        }
    }
    Stop::Disconnected
}

/// The Mac reports a Carbon file error, or zero for a stored item.
fn confirm(id: u32, status: i16, open: &mut BTreeSet<u32>) -> Result<(), UploadFailure> {
    open.remove(&id);
    match status {
        0 => Ok(()),
        -34 => Err(UploadFailure::DiskFull),
        -54 | -61 | -5000 => Err(UploadFailure::NotPermitted),
        _ => Err(UploadFailure::Refused),
    }
}

struct Progress {
    id: u32,
    sent: u64,
    total: u64,
    reported: Instant,
}

impl Progress {
    fn add(&mut self, bytes: usize) -> Option<Event> {
        const INTERVAL: Duration = Duration::from_millis(100);
        self.sent += bytes as u64;
        if self.reported.elapsed() < INTERVAL && self.sent < self.total {
            return None;
        }
        self.reported = Instant::now();
        Some(Event::UploadProgress {
            id: self.id,
            sent: self.sent,
            total: self.total,
        })
    }
}

struct Entry {
    item: Item,
    /// Present for a file with contents.
    source: Option<PathBuf>,
}

fn summary(entries: &[Entry]) -> Vec<u8> {
    let count = |kind| {
        entries
            .iter()
            .filter(|entry| entry.item.kind == kind)
            .count() as u64
    };
    let bytes = entries.iter().map(|entry| entry.item.data_bytes).sum();
    let files = count(ItemKind::File);
    let mut body = vec![0; 8];
    for value in [bytes, bytes, files, files, count(ItemKind::Folder)] {
        body.put_u64(value);
    }
    body.put_u32(0);
    body
}

/// An item and everything inside it, each folder before its contents.
fn entries(source: &Path) -> io::Result<Vec<Entry>> {
    let mut entries = Vec::new();
    collect(source, 0, &mut entries)?;
    if entries.is_empty() {
        return Err(io::ErrorKind::Unsupported.into());
    }
    Ok(entries)
}

fn collect(path: &Path, level: usize, entries: &mut Vec<Entry>) -> io::Result<()> {
    if entries.len() >= MAX_ENTRIES || level >= MAX_DEPTH {
        return Err(io::ErrorKind::FileTooLarge.into());
    }
    let details = fs::symlink_metadata(path)?;
    let kind = if details.is_dir() {
        ItemKind::Folder
    } else if details.is_file() {
        ItemKind::File
    } else {
        // Links could point at anything on this device.
        return Ok(());
    };
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or(io::ErrorKind::InvalidFilename)?;
    let data_bytes = if kind == ItemKind::File {
        details.len()
    } else {
        0
    };
    entries.push(Entry {
        item: Item {
            kind,
            name: name.to_owned(),
            level,
            data_bytes,
            resource_bytes: 0,
            modified: details.modified().ok(),
        },
        source: (data_bytes > 0).then(|| path.to_owned()),
    });
    if kind == ItemKind::Folder {
        let mut children = fs::read_dir(path)?
            .map(|child| child.map(|child| child.path()))
            .collect::<io::Result<Vec<_>>>()?;
        children.sort();
        for child in children {
            collect(&child, level + 1, entries)?;
        }
    }
    Ok(())
}
