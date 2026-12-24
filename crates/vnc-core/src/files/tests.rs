use std::{
    fs::{self, File},
    io::Write as _,
    path::Path,
    sync::Arc,
};

use flate2::{Compress, Compression, FlushCompress, write::ZlibEncoder};
use tokio::sync::{mpsc, watch};

use super::*;
use crate::{
    model::{DownloadFailure, Downloaded, Size, UploadFailure},
    pixel::PixelFormat,
    protocol::{Viewer, read_loop},
};

const COPY: u32 = 7;

fn archive(flavors: &[(&[u8], &[u8])]) -> Result<Vec<u8>, Error> {
    let mut archive = Vec::new();
    for (kind, data) in flavors {
        // One flavor per item: name, flags, one alias pair, then the data.
        archive.put_u32(1);
        archive.put_u32(kind.len() as u32);
        archive.put_slice(kind);
        archive.put_u32(0);
        archive.put_u32(1);
        for text in [&b"com.apple.ostype"[..], b"furl"] {
            archive.put_u32(text.len() as u32);
            archive.put_slice(text);
        }
        archive.put_u32(data.len() as u32);
        archive.put_slice(data);
    }
    Ok(archive)
}

fn drag(flavors: &[(&[u8], &[u8])]) -> Result<Vec<u8>, Error> {
    let archive = archive(flavors)?;
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(&archive)?;
    let body = encoder.finish()?;
    let mut message = vec![32, 0, 0, 0, 0, 0, 0, 1];
    message.put_u32(archive.len() as u32);
    message.put_u32(body.len() as u32);
    message.put_slice(&body);
    Ok(message)
}

/// A file copy message with the layout from the reference.
fn copy(id: u32, command: u16, body: &[u8]) -> Vec<u8> {
    let mut message = vec![34, 0];
    message.put_u32(8 + body.len() as u32);
    message.put_u16(1);
    message.put_u16(command);
    message.put_u32(id);
    message.put_slice(body);
    message
}

fn summary(total: u64) -> Vec<u8> {
    let mut body = vec![0; 8];
    for value in [total, total, 1, 1, 0] {
        body.put_u64(value);
    }
    body.put_u32(0);
    copy(COPY, 100, &body)
}

fn item(kind: u8, level: u16, name: &str, data: u64, resource: u64) -> Vec<u8> {
    let mut body = vec![kind, 0];
    body.put_bytes(0, 32);
    body.put_u64(resource);
    body.put_u64(data);
    // Created, then modified on 2001-09-09 01:46:40 UTC, then three more dates.
    body.put_u64(0);
    body.put_u64((1_000_000_000 + 2_082_844_800) << 16);
    body.put_bytes(0, 24);
    body.put_u16(0);
    assert_eq!(body.len(), 92);
    body.put_u16(level);
    body.put_u16(0o100_644);
    body.put_u32(0);
    body.put_u16(name.len() as u16);
    body.put_u16(0);
    assert_eq!(body.len(), 104);
    body.put_slice(name.as_bytes());
    body.put_u8(0);
    copy(COPY, 101, &body)
}

fn data(bytes: &[u8]) -> Vec<u8> {
    let mut body = Vec::new();
    body.put_u32(bytes.len() as u32);
    body.put_slice(bytes);
    copy(COPY, 102, &body)
}

fn end(status: u32) -> Vec<u8> {
    copy(COPY, 104, &status.to_le_bytes())
}

struct Folder(PathBuf);

impl Folder {
    fn new() -> Result<Self, Error> {
        let path = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir(&path)?;
        Ok(Self(path))
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Feed the Mac's messages to a session that ordered one copy.
async fn session(wire: &[u8], folder: &Path) -> Result<(Error, Vec<Event>), Error> {
    let (_visible, visibility) = watch::channel(true);
    let (commands, _written) = mpsc::channel(8);
    let (events, mut published) = mpsc::channel(64);
    let files = Arc::new(FileTransfers::new(events.clone()));
    files.start_download(COPY, folder.to_owned())?;
    let viewer = Viewer {
        visibility,
        pixel_format: PixelFormat::Rgb888,
        apple: true,
        media_peer: None,
        virtual_display: false,
        display: crate::model::DisplaySource::Virtual,
        auto_updates: true,
        pasteboard: true,
        files: Some(files),
        finishing: tokio_util::sync::CancellationToken::new(),
    };
    let size = Size {
        width: 2,
        height: 1,
    };
    let timeout = Duration::from_secs(5);
    let Err(error) = read_loop(wire, size, commands, &events, timeout, &viewer).await else {
        return Err(Error::InvalidMessage);
    };
    let mut received = Vec::new();
    while let Ok(event) = published.try_recv() {
        if !matches!(event, Event::DownloadProgress { .. }) {
            received.push(event);
        }
    }
    Ok((error, received))
}

fn downloaded(events: &[Event]) -> Option<&Result<Downloaded, DownloadFailure>> {
    match events {
        [Event::Downloaded { id: COPY, result }] => Some(result),
        _ => None,
    }
}

#[tokio::test]
async fn a_drag_names_its_files_and_then_ends() -> Result<(), Error> {
    let mut wire = drag(&[
        (b"public.file-url", b"file:///Users/me/Caf%C3%A9%20menu.pdf"),
        (b"public.utf8-plain-text", b"/etc/passwd"),
        (b"public.file-url", b"file://localhost/Users/me/Photos/"),
        (b"public.file-url", b"https://example.com/a"),
        (b"public.file-url", b"file:///bad%zz"),
        (b"public.file-url", b"file:///nul%00"),
    ])?;
    wire.extend([32, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0]);
    let folder = Folder::new()?;
    let (_, events) = session(&wire, &folder.0).await?;
    let [Event::DraggedFiles(paths), Event::DraggedFiles(ended)] = &events[..] else {
        panic!("expected a drag and its end");
    };
    assert_eq!(paths, &["/Users/me/Café menu.pdf", "/Users/me/Photos"]);
    assert!(ended.is_empty());
    Ok(())
}

#[tokio::test]
async fn a_folder_arrives_with_its_files_dates_and_without_links() -> Result<(), Error> {
    let folder = Folder::new()?;
    let mut wire = copy(99, 102, &[0, 0, 0, 0]);
    wire.extend(summary(11));
    wire.extend(item(2, 0, "Trip", 0, 0));
    wire.extend(item(1, 1, "a/b.txt", 6, 3));
    wire.extend(data(b"hel"));
    wire.extend(data(b"lo!"));
    // The resource fork is read and dropped.
    wire.extend(data(b"xyz"));
    wire.extend(item(2, 1, "Inner", 0, 0));
    wire.extend(item(1, 2, "deep", 5, 0));
    // One zlib stream spans both compressed records.
    let mut deflate = Compress::new(Compression::default(), true);
    for part in [&b"de"[..], b"ep!"] {
        let mut packed = Vec::with_capacity(64);
        deflate
            .compress_vec(part, &mut packed, FlushCompress::Sync)
            .map_err(|_| Error::Worker)?;
        let mut body = vec![0; 2];
        body.put_u32(part.len() as u32);
        body.put_u32(packed.len() as u32);
        body.put_slice(&packed);
        wire.extend(copy(COPY, 103, &body));
    }
    wire.extend(item(3, 1, "link", 4, 0));
    wire.extend(item(1, 1, "empty", 0, 0));
    wire.extend(end(0));
    let (_, events) = session(&wire, &folder.0).await?;
    let top = folder.0.join("Trip");
    assert_eq!(
        downloaded(&events),
        Some(&Ok(Downloaded {
            path: top.clone(),
            complete: false,
        }))
    );
    assert_eq!(fs::read(top.join("a:b.txt"))?, b"hello!");
    assert_eq!(fs::read(top.join("Inner/deep"))?, b"deep!");
    assert_eq!(fs::read(top.join("empty"))?, b"");
    assert!(!top.join("link").exists());
    assert_eq!(
        fs::metadata(top.join("a:b.txt"))?.modified()?,
        UNIX_EPOCH + Duration::from_secs(1_000_000_000)
    );
    Ok(())
}

#[tokio::test]
async fn invalid_copies_fail_without_leaving_the_folder_or_the_session() -> Result<(), Error> {
    let failures: [(Vec<Vec<u8>>, DownloadFailure); 9] = [
        (vec![end(5)], DownloadFailure::Refused),
        (vec![end(0)], DownloadFailure::Refused),
        (vec![item(1, 0, "..", 1, 0)], DownloadFailure::Incomplete),
        (vec![item(1, 1, "a", 1, 0)], DownloadFailure::Incomplete),
        (vec![data(b"a")], DownloadFailure::Incomplete),
        (
            vec![item(1, 0, "a", 1, 0), data(b"ab")],
            DownloadFailure::Incomplete,
        ),
        (
            vec![item(1, 0, "a", 2, 0), data(b"a"), end(0)],
            DownloadFailure::Incomplete,
        ),
        (
            vec![item(1, 0, "a", 0, 0), item(1, 0, "a", 0, 0)],
            DownloadFailure::Storage,
        ),
        (
            vec![copy(COPY, 101, &[1, 0, 0])],
            DownloadFailure::Incomplete,
        ),
    ];
    for (messages, failure) in failures {
        let folder = Folder::new()?;
        let mut wire = messages.concat();
        // Late records of a finished copy are ignored.
        wire.extend(data(b"late"));
        wire.extend(end(0));
        wire.extend(copy(COPY, 9_999, &[]));
        let (error, events) = session(&wire, &folder.0).await?;
        assert!(matches!(error, Error::Network(_)), "{error:?}");
        assert_eq!(downloaded(&events), Some(&Err(failure)));
    }
    // A slash cannot leave the folder either.
    let folder = Folder::new()?;
    let wire = [item(1, 0, "../out", 0, 0), end(0)].concat();
    session(&wire, &folder.0).await?;
    assert!(folder.0.join("..:out").exists());
    Ok(())
}

#[tokio::test]
async fn an_oversized_copy_message_ends_the_session() -> Result<(), Error> {
    let folder = Folder::new()?;
    let (error, _) = session(&[34, 0, 0, 0x10, 0, 1], &folder.0).await?;
    assert!(matches!(error, Error::Limit));
    Ok(())
}

#[tokio::test]
async fn a_cancelled_copy_ignores_what_still_arrives() -> Result<(), Error> {
    let folder = Folder::new()?;
    let (events, _published) = mpsc::channel(1);
    let files = Arc::new(FileTransfers::new(events));
    let mut downloads = Downloads::new(files.clone());
    files.start_download(COPY, folder.0.clone())?;
    let payload = |message: Vec<u8>| message[6..].to_vec();
    assert!(
        receive(&files, &mut downloads, payload(item(1, 0, "a", 2, 0)))
            .await?
            .is_none()
    );
    files.cancel_download(COPY)?;
    let late = receive(&files, &mut downloads, payload(end(0))).await?;
    assert!(late.is_none());
    assert!(downloads.is_idle());
    Ok(())
}

#[test]
fn requests_match_the_reference_layout() -> Result<(), Error> {
    assert_eq!(
        start_download(COPY, "/a")?,
        [
            34, 0, 0, 0, 0, 21, 0, 1, 0, 1, 0, 0, 0, 7, 0, 0, 0, 1, 0, 0, 0, 0, 0, 2, b'/', b'a', 0
        ]
    );
    assert_eq!(stop(COPY)?, [34, 0, 0, 0, 0, 8, 0, 1, 0, 5, 0, 0, 0, 7]);
    assert!(start_download(COPY, &"a".repeat(MAX_PATH_BYTES + 1)).is_err());
    Ok(())
}

const DROP: u32 = 20;

struct Sender {
    files: Arc<FileTransfers>,
    messages: mpsc::Receiver<Vec<u8>>,
    events: mpsc::Receiver<Event>,
    task: tokio::task::JoinHandle<Result<(), Error>>,
}

fn send(sources: &[PathBuf]) -> Sender {
    let (events, published) = mpsc::channel(64);
    let files = Arc::new(FileTransfers::new(events));
    let (sender, messages) = mpsc::channel(1);
    let upload = Upload {
        id: DROP,
        sources: sources.to_vec(),
        folder: "/Users/me/Desktop".into(),
        messages: sender,
        files: files.clone(),
    };
    Sender {
        files,
        messages,
        events: published,
        task: tokio::spawn(upload.run()),
    }
}

impl Sender {
    /// The next record: command, ID and body.
    async fn record(&mut self) -> Option<(u16, u32, Vec<u8>)> {
        let message = self.messages.recv().await?;
        assert_eq!(&message[..2], [34, 0]);
        let length = u32::from_be_bytes([message[2], message[3], message[4], message[5]]);
        assert_eq!(length as usize, message.len() - 6);
        assert!(message.len() < 17 * 1024, "Input waits for one record.");
        let mut fields = &message[6..];
        assert_eq!(fields.get_u16(), 1);
        Some((fields.get_u16(), fields.get_u32(), fields.to_vec()))
    }

    async fn result(mut self) -> Result<Option<UploadFailure>, Error> {
        self.task.await.map_err(|_| Error::Worker)??;
        while let Some(event) = self.events.recv().await {
            if let Event::Uploaded { id: DROP, failure } = event {
                return Ok(failure);
            }
        }
        Err(Error::Closed)
    }
}

#[test]
fn a_drag_from_this_device_matches_the_reference_layout() -> Result<(), Error> {
    let items = [
        DraggedItem {
            name: "Café 1.pdf".into(),
            is_folder: false,
        },
        DraggedItem {
            name: "Trip".into(),
            is_folder: true,
        },
    ];
    let message = begin_drag(DROP, &items)?;
    assert_eq!(&message[..8], [32, 0, 0, 0, 0, 0, 0, 20]);
    let (header, body) = message[1..]
        .split_first_chunk()
        .ok_or(Error::InvalidMessage)?;
    let header = ArchiveHeader::parse(header);
    assert_eq!(header.compressed_bytes as usize, body.len());
    assert_eq!(
        pasteboard::unpack(&header, body),
        Some(archive(&[
            (b"public.file-url", b"file:///Weitweg/0/Caf%C3%A9%201.pdf"),
            (b"public.file-url", b"file:///Weitweg/1/Trip/"),
        ])?)
    );
    assert_eq!(
        cancel_drag(DROP),
        [32, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0]
    );
    for name in ["", ".", "..", "a/b", "a\0"] {
        assert!(!is_valid(&DraggedItem {
            name: name.into(),
            is_folder: false,
        }));
    }
    Ok(())
}

/// What this device sends, read by the code that stores files from the Mac.
#[tokio::test]
async fn uploaded_items_arrive_complete_and_are_confirmed() -> Result<(), Error> {
    let source = Folder::new()?;
    let large: Vec<u8> = (0..300_000_u32).map(|value| value as u8).collect();
    fs::write(source.0.join("large.bin"), &large)?;
    let trip = source.0.join("Trip");
    fs::create_dir_all(trip.join("Inner"))?;
    fs::write(trip.join("Inner/a:b.txt"), b"deep")?;
    fs::write(trip.join("empty"), b"")?;
    std::os::unix::fs::symlink("/etc", trip.join("link"))?;
    let modified = UNIX_EPOCH + Duration::from_secs(1_000_000_000);
    File::options()
        .write(true)
        .open(source.0.join("large.bin"))?
        .set_modified(modified)?;

    let mut sender = send(&[source.0.join("large.bin"), trip]);
    let target = Folder::new()?;
    let (events, _published) = mpsc::channel(64);
    let received = Arc::new(FileTransfers::new(events));
    let mut downloads = Downloads::new(received.clone());
    for id in [DROP, DROP + 1] {
        let folder = target.0.join(id.to_string());
        fs::create_dir(&folder)?;
        received.start_download(id, folder)?;
    }
    let mut starts = Vec::new();
    let mut finished = Vec::new();
    while finished.len() < 2 {
        let (command, id, body) = sender.record().await.ok_or(Error::Closed)?;
        if command == 2 {
            assert!(finished.is_empty() && starts.len() == (id - DROP) as usize);
            assert_eq!(&body[..10], [0, 0, 0, 0, 0, 0, 0, 0, 0, 17]);
            assert_eq!(&body[10..], b"/Users/me/Desktop\0");
            starts.push(id);
        } else if let Some(Event::Downloaded { id, result }) =
            downloads.receive(id, command, body).await?
        {
            assert!(result.is_ok_and(|item| item.complete));
            finished.push(id);
            assert!(sender.files.stored(id, 200, &[0, 0, 0, 0])?);
        }
    }
    assert_eq!(starts, [DROP, DROP + 1]);
    assert_eq!(sender.result().await?, None);
    let first = target.0.join(DROP.to_string()).join("large.bin");
    assert_eq!(fs::read(&first)?, large);
    assert_eq!(fs::metadata(&first)?.modified()?, modified);
    let second = target.0.join((DROP + 1).to_string()).join("Trip");
    assert_eq!(fs::read(second.join("Inner/a:b.txt"))?, b"deep");
    assert_eq!(fs::read(second.join("empty"))?, b"");
    assert!(!second.join("link").exists());
    Ok(())
}

#[tokio::test]
async fn a_refused_or_cancelled_upload_stops_on_the_mac() -> Result<(), Error> {
    let source = Folder::new()?;
    let path = source.0.join("large.bin");
    fs::write(&path, vec![1; 1_000_000])?;
    let full = (-34_i16).to_be_bytes();
    for (refusal, expected) in [
        (Some(&full[..]), UploadFailure::DiskFull),
        (None, UploadFailure::Cancelled),
    ] {
        let mut sender = send(std::slice::from_ref(&path));
        while let Some((command, ..)) = sender.record().await {
            if command == 102 {
                break;
            }
        }
        match refusal {
            Some(status) => assert!(sender.files.stored(DROP, 200, status)?),
            None => sender.files.cancel_upload(DROP)?,
        }
        let mut last = 0;
        while let Ok(Some((command, id, _))) =
            tokio::time::timeout(Duration::from_secs(1), sender.record()).await
        {
            assert_eq!(id, DROP);
            last = command;
            if command == 5 {
                break;
            }
        }
        // A cancelled item is stopped. The Mac has already given up a refused one.
        assert_eq!(last == 5, refusal.is_none());
        assert_eq!(sender.result().await?, Some(expected));
    }
    // A record for something else stays with the downloads.
    let sender = send(&[source.0.join("missing")]);
    assert!(!sender.files.stored(DROP + 1, 200, &[0, 0])?);
    let mut sender = sender;
    let (command, ..) = sender.record().await.ok_or(Error::Closed)?;
    assert_eq!(command, 5);
    assert_eq!(sender.result().await?, Some(UploadFailure::Unreadable));
    Ok(())
}

#[tokio::test]
async fn a_drop_reports_the_folder_on_the_mac() -> Result<(), Error> {
    let folder = Folder::new()?;
    let mut wire = vec![30, 0, 0, 0, 0, 0, 0, 20, 0, 0, 0, 18];
    wire.extend(b"/Users/me/Desktop\0");
    let (error, events) = session(&wire, &folder.0).await?;
    assert!(matches!(error, Error::Network(_)));
    assert!(matches!(
        &events[..],
        [Event::FilesDropped { id: DROP, folder }] if folder == "/Users/me/Desktop"
    ));
    let (error, _) = session(&[30, 0, 0, 0, 0, 0, 0, 20, 0, 1, 0, 1], &folder.0).await?;
    assert!(matches!(error, Error::Limit));
    Ok(())
}
