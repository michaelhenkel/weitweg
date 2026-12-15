//! Screen Sharing command 29 and DisplayInfo2, in network byte order.
//! See the wire-format attribution in THIRD_PARTY_NOTICES.md.

use crate::{error::Error, model::Size};

pub(crate) const DISPLAY_INFO: i32 = 1105;

/// Standard Screen Sharing retains a viewer's virtual display after an abrupt
/// close. An encrypted media offer acknowledges its release on disconnect.
/// The viewer closes at that offer and never opens media ports.
pub(crate) fn release_request() -> Result<Vec<u8>, Error> {
    use crate::protocol::encoding;
    let mut encodings = vec![crate::media::ENCODING];
    encodings.extend(encoding::PIXELS);
    encodings.extend([
        encoding::DESKTOP_SIZE,
        encoding::LAST_RECT,
        encoding::EXTENDED_DESKTOP_SIZE,
        DISPLAY_INFO,
        encoding::ENCRYPTION_INFO,
        encoding::MEDIA_OFFER,
        encoding::MEDIA_ANSWER,
    ]);
    let mut message = crate::protocol::set_encodings(&encodings)?;
    message.extend_from_slice(crate::apple::REQUEST_STREAM_ENCRYPTION);
    message.extend_from_slice(crate::apple::RELEASE_CONTROL);
    Ok(message)
}

/// One SDR display with one native pixel mode, sized in framebuffer pixels.
pub(crate) fn configuration(size: Size) -> Result<Vec<u8>, Error> {
    display_mode(size, size)
}

pub(crate) fn retina_configuration(logical: Size) -> Result<Vec<u8>, Error> {
    display_mode(logical.retina_pixels()?, logical)
}

fn display_mode(size: Size, logical: Size) -> Result<Vec<u8>, Error> {
    size.pixel_count()?;
    size.validate_apple_display()?;
    let points = [logical.width, logical.height];
    let mut data = Vec::with_capacity(196);
    // Header length excludes its first four bytes; display record includes its own length.
    data.extend_from_slice(&[29, 0, 0, 192, 0, 1, 0, 1, 0, 0, 0, 0, 0, 184]);
    data.extend_from_slice(b"Weitweg Display");
    data.resize(134, 0);
    data.extend_from_slice(&1u32.to_be_bytes()); // dynamic resolution
    data.extend_from_slice(&0u32.to_be_bytes()); // attributes
    for value in points {
        data.extend_from_slice(&(f32::from(value) * (25.4 / 110.0)).to_be_bytes());
    }
    for value in [8192u32, 8192, 0, 7] {
        // maximum dimensions, origin, display identifier
        data.extend_from_slice(&value.to_be_bytes());
    }
    data.extend_from_slice(&1u16.to_be_bytes());
    for value in [size.width, size.height, points[0], points[1]] {
        data.extend_from_slice(&u32::from(value).to_be_bytes());
    }
    data.extend_from_slice(&60f64.to_be_bytes());
    data.extend_from_slice(&0u32.to_be_bytes());
    Ok(data)
}

/// The fixed header is 20 bytes after the length. Each display has two bounds
/// rectangles. The second is in framebuffer pixels. Only a single desktop
/// can be adopted without changing the selected monitor.
pub(crate) fn single_display(body: &[u8]) -> Result<Option<Size>, Error> {
    if body.len() < 20 {
        return Err(Error::InvalidMessage);
    }
    if body[..2] != [0, 5] || body[18..20] != [0, 1] {
        return Ok(None);
    }
    let bounds = body.get(48..56).ok_or(Error::InvalidMessage)?;
    let edge = |offset| u16::from_be_bytes([bounds[offset], bounds[offset + 1]]);
    let size = Size {
        width: edge(6).checked_sub(edge(2)).ok_or(Error::InvalidMessage)?,
        height: edge(4).checked_sub(edge(0)).ok_or(Error::InvalidMessage)?,
    };
    size.pixel_count()?;
    Ok(Some(size))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn retina_mode_preserves_logical_size_and_doubles_each_pixel_axis() -> Result<(), Error> {
        let mode = retina_configuration(Size {
            width: 570,
            height: 402,
        })?;
        let dims: Vec<_> = mode[168..184]
            .chunks_exact(4)
            .map(|v| u32::from_be_bytes([v[0], v[1], v[2], v[3]]))
            .collect();
        assert_eq!(dims, [1140, 804, 570, 402]);
        assert!(
            retina_configuration(Size {
                width: 32768,
                height: 2
            })
            .is_err()
        );
        Ok(())
    }
    #[test]
    fn matches_pixel_and_point_mode_to_a_single_display() -> Result<(), Error> {
        let mode = configuration(Size {
            width: 1600,
            height: 1200,
        })?;
        assert_eq!(mode.len(), 196);
        assert_eq!(
            &mode[168..184],
            &[0, 0, 6, 64, 0, 0, 4, 176, 0, 0, 6, 64, 0, 0, 4, 176]
        );
        let mut info = [0; 76];
        info[1] = 5;
        info[19] = 1;
        info[52..56].copy_from_slice(&[4, 176, 6, 64]);
        assert_eq!(
            single_display(&info)?,
            Some(Size {
                width: 1600,
                height: 1200
            })
        );
        assert!(single_display(&info[..50]).is_err());
        Ok(())
    }
}
