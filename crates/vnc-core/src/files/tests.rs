use std::{io::Write as _, path::Path};

use flate2::{Compress, Compression, FlushCompress, write::ZlibEncoder};
use tokio::sync::{mpsc, watch};

use super::*;
use crate::{
    model::Size,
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
    let downloads = Arc::new(DownloadOrders::default());
    downloads.start(COPY, folder.to_owned())?;
    let (_visible, visibility) = watch::channel(true);
    let (commands, _written) = mpsc::channel(8);
    let (events, mut published) = mpsc::channel(64);
    let viewer = Viewer {
        visibility,
        pixel_format: PixelFormat::Rgb888,
        apple: true,
        media_peer: None,
        virtual_display: false,
        auto_updates: true,
        pasteboard: true,
        downloads: Some(downloads),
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
    let orders = Arc::new(DownloadOrders::default());
    let mut downloads = Downloads::new(orders.clone());
    orders.start(COPY, folder.0.clone())?;
    let payload = |message: Vec<u8>| message[6..].to_vec();
    assert!(
        downloads
            .receive(payload(item(1, 0, "a", 2, 0)))
            .await?
            .is_none()
    );
    orders.cancel(COPY)?;
    assert!(downloads.receive(payload(end(0))).await?.is_none());
    assert!(downloads.active.is_empty());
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
