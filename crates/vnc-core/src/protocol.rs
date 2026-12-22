//! RFB session initialization and the ordered reader and writer.
mod deadline;
pub(crate) mod encoding;
pub(crate) mod message;
mod reader;
mod writer;

pub(crate) use deadline::MessageDeadline;
pub(crate) use reader::read_loop;
pub(crate) use writer::write_loop;

use crate::{
    error::Error,
    model::{Command, DisplayMode, Size},
    pixel::PixelFormat,
};
pub(crate) use encoding::Encoding;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub(crate) fn set_encodings(encodings: &[Encoding]) -> Result<Vec<u8>, Error> {
    let count = u16::try_from(encodings.len()).map_err(|_| Error::Limit)?;
    let mut data = Vec::with_capacity(4 + encodings.len() * 4);
    data.extend_from_slice(&[message::ClientMessage::SetEncodings.id(), 0]);
    data.extend_from_slice(&count.to_be_bytes());
    for encoding in encodings {
        data.extend_from_slice(&encoding.id().to_be_bytes());
    }
    Ok(data)
}

/// Negotiated desktop features and completion of a native display release.
pub(crate) struct Viewer {
    pub visibility: tokio::sync::watch::Receiver<bool>,
    pub pixel_format: PixelFormat,
    pub apple: bool,
    pub media_peer: Option<std::net::SocketAddr>,
    pub virtual_display: bool,
    pub auto_updates: bool,
    pub pasteboard: bool,
    pub files: Option<std::sync::Arc<crate::files::FileTransfers>>,
    pub finishing: tokio_util::sync::CancellationToken,
}

pub(crate) enum WriteCommand {
    Input(Command),
    Close(tokio::sync::oneshot::Sender<()>),
    Media(zeroize::Zeroizing<Vec<u8>>),
    Pasteboard(crate::pasteboard::Records),
    /// One record of an upload.
    File(Vec<u8>),
    Subscribe(Size),
    Request {
        size: Size,
        incremental: bool,
    },
    Layout {
        size: Size,
        screen: Option<(u32, u32)>,
    },
}

pub(crate) async fn read_server_init<S: AsyncRead + Unpin>(
    stream: &mut S,
) -> Result<(Size, Vec<u8>), Error> {
    let size = Size {
        width: stream.read_u16().await?,
        height: stream.read_u16().await?,
    };
    size.pixel_count()?;
    let mut format = [0; 16];
    stream.read_exact(&mut format).await?;
    let name_length = stream.read_u32().await? as usize;
    if name_length > 4096 {
        return Err(Error::Limit);
    }
    let mut name = vec![0; name_length];
    stream.read_exact(&mut name).await?;
    Ok((size, name))
}

pub(crate) fn media_encodings() -> Result<Vec<u8>, Error> {
    let mut encodings = vec![Encoding::MediaNegotiation];
    encodings.extend(Encoding::PIXELS);
    encodings.extend([
        Encoding::DesktopSize,
        Encoding::LastRect,
        Encoding::DisplayInfo,
    ]);
    encodings.extend(Encoding::NOTICES);
    set_encodings(&encodings)
}

pub(crate) async fn initialize_media<S: AsyncWrite + Unpin>(
    stream: &mut S,
    size: Size,
    requested: Option<DisplayMode>,
) -> Result<Size, Error> {
    stream.write_all(&media_encodings()?).await?;
    if let Some(mode) = requested {
        let configuration = if mode.retina {
            crate::apple_display::retina_configuration(mode.logical_size)?
        } else {
            crate::apple_display::configuration(mode.logical_size)?
        };
        stream.write_all(&configuration).await?;
    }
    stream.write_all(&crate::media::ViewerInfo.encode()).await?;
    request(stream, size, false).await?;
    stream.flush().await?;
    Ok(size)
}

pub(crate) async fn initialize<S: AsyncRead + AsyncWrite + Unpin>(
    stream: &mut S,
    initial_size: Option<Size>,
    virtual_display: bool,
    pixel_format: PixelFormat,
) -> Result<Size, Error> {
    let size = match initial_size {
        Some(size) => size,
        None => read_server_init(stream).await?.0,
    };
    stream.write_all(&pixel_format.set_format()).await?;
    let mut encodings = Encoding::PIXELS.to_vec();
    encodings.extend([
        Encoding::DesktopSize,
        Encoding::LastRect,
        Encoding::ExtendedDesktopSize,
    ]);
    if virtual_display {
        encodings.push(Encoding::DisplayInfo);
    }
    stream.write_all(&set_encodings(&encodings)?).await?;
    request(stream, size, false).await?;
    stream.flush().await?;
    Ok(size)
}

async fn request<W: AsyncWrite + Unpin>(
    writer: &mut W,
    size: Size,
    incremental: bool,
) -> Result<(), Error> {
    writer
        .write_all(&message::UpdateRequest { size, incremental }.encode())
        .await?;
    Ok(())
}

#[cfg(test)]
mod startup_tests {
    use super::*;
    #[tokio::test]
    async fn configures_the_requested_display_before_subscribing_to_media() -> Result<(), Error> {
        let size = Size {
            width: 1920,
            height: 1080,
        };
        let desired = Size {
            width: 960,
            height: 674,
        };
        for retina in [false, true] {
            let mut wire = Vec::new();
            initialize_media(
                &mut wire,
                size,
                Some(DisplayMode {
                    logical_size: desired,
                    retina,
                }),
            )
            .await?;
            let count = usize::from(u16::from_be_bytes([wire[2], wire[3]]));
            let offset = 4 + 4 * count;
            let configuration = if retina {
                crate::apple_display::retina_configuration(desired)?
            } else {
                crate::apple_display::configuration(desired)?
            };
            assert!(wire[offset..].starts_with(&configuration));
            assert!(
                wire[offset + configuration.len()..]
                    .starts_with(&crate::media::ViewerInfo.encode())
            );
        }
        Ok(())
    }
}
