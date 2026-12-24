use super::*;
use crate::{
    error::Error,
    model::{Event, Size},
    pixel::PixelFormat,
    protocol::{Viewer, WriteCommand, read_loop},
};
use std::time::Duration;
use tokio::sync::{mpsc, watch};

/// A Mac's reply after copying HTML together with its plain text, recorded by
/// OrchardScreen (see THIRD_PARTY_NOTICES).
const MAC_REPLY: &str = "\
    1F000000000000000000025A0000010E78DA7C50B94E0331101D8E0668002142A85CD07AA33411122112\
    05520A4048D982D6DE7588255FB21D09FE1E8F63D862B3B8B2DE9B79C700C031009CB92D57B2A936512B\
    D83D84CF1BAB2BE69C12950DF1DB09C497F5EB0B7265454B2D68E14EA2F88A932232EA964D70DC32DFFE\
    CEDD3E214C50893816A2C82C29ECB828AFA5128625F5242A4C90D6A07D51BF98F305B7AA9D4FF882386F\
    396E5E97CD6D5CDF53A798341413954647438D70FCFFC0976FAB55F4D27CBE67B8DEA1FB4E70934F90BD\
    1F9A0DF341C4C7A44FD1E01403FF85BDEBECA267AD8CA9205354B3A61FFD60287AFDFC51F79447DD19A6\
    B3BED8E1F01DF2CCBE5AE3815AD35922AF808305052D1070E0D39F83F8010000FFFF";

fn mac_reply() -> Vec<u8> {
    (0..MAC_REPLY.len())
        .step_by(2)
        .filter_map(|at| u8::from_str_radix(&MAC_REPLY[at..at + 2], 16).ok())
        .collect()
}

fn split(message: &[u8]) -> Result<(Reply, &[u8]), Error> {
    let (header, body) = message[1..]
        .split_first_chunk()
        .ok_or(Error::InvalidMessage)?;
    Ok((Reply(ArchiveHeader::parse(header)), body))
}

fn contents(message: &[u8]) -> Result<Contents, Error> {
    let (reply, body) = split(message)?;
    assert_eq!(reply.0.compressed_bytes as usize, body.len());
    Ok(reply.contents(body))
}

/// A message with one flavor per name, each holding the given data.
fn message(request: Option<u32>, flavors: &[(&[u8], &[u8])]) -> Result<Vec<u8>, Error> {
    let mut archive = (flavors.len() as u32).to_be_bytes().to_vec();
    for (name, data) in flavors {
        archive.extend((name.len() as u32).to_be_bytes());
        archive.extend(*name);
        archive.extend([0; 8]);
        archive.extend((data.len() as u32).to_be_bytes());
        archive.extend(*data);
    }
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder.write_all(&archive)?;
    let body = encoder.finish()?;
    let mut message = vec![31, 0, u8::from(request.is_some()), 0];
    message.extend(request.unwrap_or(0).to_be_bytes());
    message.extend((archive.len() as u32).to_be_bytes());
    message.extend((body.len() as u32).to_be_bytes());
    message.extend(body);
    Ok(message)
}

#[test]
fn reads_the_plain_text_of_a_recorded_mac_reply() -> Result<(), Error> {
    assert_eq!(contents(&mac_reply())?, Contents::Text("bold probe".into()));
    Ok(())
}

#[test]
fn replaces_the_mac_text_between_monitoring_records() -> Result<(), Error> {
    let text = "Grüße 中文 👋\n".repeat(9_000);
    let records = replace(&text)?;
    assert_eq!(records.len(), 3);
    assert_eq!(records[0], [21, 0, 0, 2, 0, 0, 0, 0]);
    assert_eq!(records[1][..8], [31, 0, 0, 0, 0, 0, 0, 0]);
    assert_eq!(contents(&records[1])?, Contents::Text(text));
    assert_eq!(records[2], [21, 0, 0, 1, 0, 0, 0, 0]);
    assert!(matches!(
        replace(&"x".repeat(MAX_TEXT_BYTES + 1)),
        Err(Error::Limit)
    ));
    Ok(())
}

#[test]
fn passwords_pictures_and_damaged_replies_have_no_text() -> Result<(), Error> {
    let secret = [(UTF8_TEXT, &b"hidden"[..]), (CONCEALED, b"")];
    for request in [None, Some(1)] {
        assert_eq!(contents(&message(request, &secret)?)?, Contents::NoText);
        assert_eq!(
            contents(&message(request, &[(b"public.png", b"p")])?)?,
            Contents::NoText
        );
        assert_eq!(contents(&message(request, &[])?)?, Contents::NoText);
    }
    assert_eq!(
        contents(&message(Some(1), &[(UTF16_TEXT, b"")])?)?,
        Contents::TextAvailable
    );
    for data in [&b"\0a\x4e\x2d"[..], b"\xff\xfea\0\x2d\x4e"] {
        assert_eq!(
            contents(&message(None, &[(UTF16_TEXT, data)])?)?,
            Contents::Text("a中".into())
        );
    }
    // The Mac sends an empty archive for an empty pasteboard.
    assert_eq!(
        Reply(ArchiveHeader::default()).contents(&[]),
        Contents::NoText
    );
    let valid = mac_reply();
    let (reply, body) = split(&valid)?;
    for length in [0, 24, body.len() - 30] {
        assert_eq!(reply.contents(&body[..length]), Contents::NoText);
    }
    // Counts and lengths that exceed the archive end the search.
    assert!(flavors(&[0xff; 64]).is_none());
    Ok(())
}

#[tokio::test]
async fn a_change_fetches_flavors_then_text_and_skips_oversized_data() -> Result<(), Error> {
    const CHANGED: [u8; 8] = [20, 0, 0, 4, 0, 1, 0, 2];
    let mut wire = CHANGED.to_vec();
    wire.extend(CHANGED);
    // The first list is out of date once the second change was announced.
    wire.extend(message(Some(1), &[(UTF8_TEXT, b"")])?);
    wire.extend(message(Some(2), &[(UTF8_TEXT, b"")])?);
    wire.extend(mac_reply());
    let mut oversized = vec![31; 1];
    oversized.extend([0; 7]);
    oversized.extend((MAX_ARCHIVE_BYTES as u32 + 1).to_be_bytes());
    oversized.extend(70_000u32.to_be_bytes());
    oversized.extend(vec![0xa5; 70_000]);
    wire.extend(oversized);
    wire.push(2);
    let (_visible, visibility) = watch::channel(true);
    let (commands, mut written) = mpsc::channel(8);
    let (events, mut published) = mpsc::channel(8);
    let size = Size {
        width: 2,
        height: 1,
    };
    let viewer = Viewer {
        visibility,
        pixel_format: PixelFormat::Rgb888,
        apple: true,
        media_peer: None,
        virtual_display: false,
        display: crate::model::DisplaySource::Virtual,
        auto_updates: true,
        pasteboard: true,
        files: None,
        finishing: tokio_util::sync::CancellationToken::new(),
    };
    let result = read_loop(
        &wire[..],
        size,
        commands,
        &events,
        Duration::from_secs(5),
        &viewer,
    )
    .await;
    assert!(matches!(result, Err(Error::Network(_))));
    let mut requests = Vec::new();
    while let Ok(WriteCommand::Pasteboard(records)) = written.try_recv() {
        requests.extend(records);
    }
    assert_eq!(
        requests,
        [
            [11, 1, 0, 0, 0, 0, 0, 1],
            [11, 1, 0, 0, 0, 0, 0, 2],
            [11, 0, 0, 0, 0, 0, 0, 0]
        ]
    );
    assert!(matches!(published.try_recv(), Ok(Event::Clipboard(text)) if text == "bold probe"));
    assert!(matches!(published.try_recv(), Ok(Event::Clipboard(text)) if text.is_empty()));
    assert!(matches!(published.try_recv(), Ok(Event::Bell)));
    Ok(())
}

#[test]
fn monitoring_starts_once_and_again_for_another_user() {
    let mut pasteboard = Pasteboard::default();
    let start = pasteboard.start();
    assert_eq!(
        start,
        Some(vec![
            vec![21, 0, 0, 1, 0, 0, 0, 0],
            vec![11, 1, 0, 0, 0, 0, 0, 1]
        ])
    );
    assert_eq!(pasteboard.start(), None);
    assert_eq!(pasteboard.on_status(Status::from_code(4)), None);
    assert_eq!(
        pasteboard
            .on_status(Status::from_code(17))
            .map(|records| records.len()),
        Some(2)
    );
}
