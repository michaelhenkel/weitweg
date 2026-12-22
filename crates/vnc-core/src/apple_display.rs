//! Screen Sharing command 29 and DisplayInfo2, in network byte order.
//! See the wire-format attribution in THIRD_PARTY_NOTICES.md.

use bytes::BufMut;

use crate::{apple::AppleCommand, error::Error, model::Size, protocol::Encoding};

/// Standard Screen Sharing retains a viewer's virtual display after an abrupt
/// close. An encrypted media offer acknowledges its release on disconnect.
/// The viewer closes at that offer and never opens media ports.
pub(crate) fn release_request() -> Result<Vec<u8>, Error> {
    let mut encodings = vec![Encoding::MediaNegotiation];
    encodings.extend(Encoding::PIXELS);
    encodings.extend([
        Encoding::DesktopSize,
        Encoding::LastRect,
        Encoding::ExtendedDesktopSize,
        Encoding::DisplayInfo,
        Encoding::EncryptionInfo,
        Encoding::StreamKey,
        Encoding::MediaAnswer,
    ]);
    let mut message = crate::protocol::set_encodings(&encodings)?;
    message.extend_from_slice(crate::apple::REQUEST_STREAM_ENCRYPTION);
    message.extend_from_slice(crate::apple::RELEASE_CONTROL);
    Ok(message)
}

/// One SDR display with one native pixel mode, sized in framebuffer pixels.
pub(crate) fn configuration(size: Size) -> Result<Vec<u8>, Error> {
    VirtualDisplay {
        pixels: size,
        points: size,
    }
    .encode()
}

pub(crate) fn retina_configuration(logical: Size) -> Result<Vec<u8>, Error> {
    VirtualDisplay {
        pixels: logical.retina_pixels()?,
        points: logical,
    }
    .encode()
}

/// Command 29 with one display that has one mode.
struct VirtualDisplay {
    pixels: Size,
    points: Size,
}

impl VirtualDisplay {
    const VERSION: u16 = 1;
    const DISPLAY_COUNT: u16 = 1;
    const NAME: &[u8] = b"Weitweg Display";
    const NAME_BYTES: usize = 120;
    /// The display follows later configuration commands.
    const DYNAMIC_RESOLUTION: u32 = 1;
    const ATTRIBUTES: u32 = 0;
    /// Physical size reported for a logical-point dimension.
    const MILLIMETERS_PER_POINT: f32 = 25.4 / 110.0;
    const MAXIMUM_PIXELS: u32 = 8192;
    const ORIGIN: u16 = 0;
    const IDENTIFIER: u32 = 7;
    const MODE_COUNT: u16 = 1;
    const REFRESH_HZ: f64 = 60.0;
    /// Standard dynamic range.
    const MODE_FLAGS: u32 = 0;

    fn encode(&self) -> Result<Vec<u8>, Error> {
        self.pixels.pixel_count()?;
        self.pixels.validate_apple_display()?;
        let display = self.display_record();
        let mut body = Vec::with_capacity(display.len() + 10);
        body.put_u16(Self::VERSION);
        body.put_u16(Self::DISPLAY_COUNT);
        body.put_bytes(0, 4);
        // The display record's length includes the length itself.
        body.put_u16(length(display.len() + 2)?);
        body.put_slice(&display);
        let mut message = Vec::with_capacity(body.len() + 4);
        message.put_u8(AppleCommand::ConfigureDisplay.id());
        message.put_u8(0);
        message.put_u16(length(body.len())?);
        message.put_slice(&body);
        Ok(message)
    }

    fn display_record(&self) -> Vec<u8> {
        let mut data = Vec::with_capacity(184);
        data.put_slice(Self::NAME);
        data.put_bytes(0, Self::NAME_BYTES - Self::NAME.len());
        data.put_u32(Self::DYNAMIC_RESOLUTION);
        data.put_u32(Self::ATTRIBUTES);
        data.put_f32(f32::from(self.points.width) * Self::MILLIMETERS_PER_POINT);
        data.put_f32(f32::from(self.points.height) * Self::MILLIMETERS_PER_POINT);
        data.put_u32(Self::MAXIMUM_PIXELS);
        data.put_u32(Self::MAXIMUM_PIXELS);
        data.put_u16(Self::ORIGIN);
        data.put_u16(Self::ORIGIN);
        data.put_u32(Self::IDENTIFIER);
        data.put_u16(Self::MODE_COUNT);
        data.put_u32(self.pixels.width.into());
        data.put_u32(self.pixels.height.into());
        data.put_u32(self.points.width.into());
        data.put_u32(self.points.height.into());
        data.put_f64(Self::REFRESH_HZ);
        data.put_u32(Self::MODE_FLAGS);
        data
    }
}

fn length(bytes: usize) -> Result<u16, Error> {
    u16::try_from(bytes).map_err(|_| Error::Limit)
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
        // Command, length after four bytes, version 1, one display, then the
        // 184-byte record length, dynamic resolution and one mode.
        assert_eq!(
            &mode[..14],
            &[29, 0, 0, 192, 0, 1, 0, 1, 0, 0, 0, 0, 0, 184]
        );
        assert_eq!(&mode[134..138], &[0, 0, 0, 1]);
        assert_eq!(&mode[166..168], &[0, 1]);
        assert_eq!(&mode[184..192], &60f64.to_be_bytes());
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
