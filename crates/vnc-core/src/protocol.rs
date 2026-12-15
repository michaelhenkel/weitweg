//! RFB session initialization and the ordered reader and writer.
mod deadline;
pub(crate) mod encoding;
mod reader;
mod writer;

pub(crate) use deadline::MessageDeadline;
pub(crate) use reader::read_loop;
pub(crate) use writer::write_loop;

use crate::{
    error::Error,
    model::{Command, Size},
    pixel::PixelFormat,
};
pub(crate) use encoding::PIXELS as PIXEL_ENCODINGS;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

pub(crate) fn set_encodings(encodings: &[i32]) -> Result<Vec<u8>, Error> {
    let count = u16::try_from(encodings.len()).map_err(|_| Error::Limit)?;
    let mut message = Vec::with_capacity(4 + encodings.len() * 4);
    message.extend_from_slice(&[2, 0]);
    message.extend_from_slice(&count.to_be_bytes());
    for encoding in encodings {
        message.extend_from_slice(&encoding.to_be_bytes());
    }
    Ok(message)
}

/// Negotiated desktop features and completion of a native display release.
pub(crate) struct Viewer {
    pub visibility: tokio::sync::watch::Receiver<bool>,
    pub pixel_format: PixelFormat,
    pub apple: bool,
    pub media_peer: Option<std::net::SocketAddr>,
    pub virtual_display: bool,
    pub auto_updates: bool,
    pub finishing: tokio_util::sync::CancellationToken,
}

pub(crate) enum WriteCommand {
    Input(Command),
    Close(tokio::sync::oneshot::Sender<()>),
    Media(zeroize::Zeroizing<Vec<u8>>),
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

pub(crate) async fn initialize_media<S: AsyncWrite + Unpin>(
    stream: &mut S,
    size: Size,
    requested: Option<Size>,
) -> Result<Size, Error> {
    let mut encodings = vec![crate::media::ENCODING];
    encodings.extend(PIXEL_ENCODINGS);
    encodings.extend([
        encoding::DESKTOP_SIZE,
        encoding::LAST_RECT,
        crate::apple_display::DISPLAY_INFO,
    ]);
    encodings.extend(encoding::MEDIA_NOTIFICATIONS);
    stream.write_all(&set_encodings(&encodings)?).await?;
    if let Some(mode) = requested {
        stream
            .write_all(&crate::apple_display::configuration(mode)?)
            .await?;
    }
    stream.write_all(&crate::media::viewer_info()).await?;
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
    let mut encodings = PIXEL_ENCODINGS.to_vec();
    encodings.extend([
        encoding::DESKTOP_SIZE,
        encoding::LAST_RECT,
        encoding::EXTENDED_DESKTOP_SIZE,
    ]);
    if virtual_display {
        encodings.push(crate::apple_display::DISPLAY_INFO);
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
    let mut data = vec![3, u8::from(incremental), 0, 0, 0, 0];
    data.extend_from_slice(&size.width.to_be_bytes());
    data.extend_from_slice(&size.height.to_be_bytes());
    writer.write_all(&data).await?;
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
        let mut wire = Vec::new();
        initialize_media(&mut wire, size, Some(desired)).await?;
        let count = usize::from(u16::from_be_bytes([wire[2], wire[3]]));
        let offset = 4 + 4 * count;
        let configuration = crate::apple_display::configuration(desired)?;
        assert!(wire[offset..].starts_with(&configuration));
        assert!(wire[offset + configuration.len()..].starts_with(&crate::media::viewer_info()));
        Ok(())
    }
}
