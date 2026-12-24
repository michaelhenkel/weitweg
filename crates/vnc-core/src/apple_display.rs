//! Screen Sharing command 29 and DisplayInfo2, in network byte order.
//! See the wire-format attribution in THIRD_PARTY_NOTICES.md.

use bytes::BufMut;

use crate::{
    apple::AppleCommand,
    error::Error,
    model::{DisplayMode, MacDisplay, Rect, Size},
    protocol::Encoding,
};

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

/// One display with one mode. Its size is in points.
pub(crate) fn configuration(mode: DisplayMode) -> Result<Vec<u8>, Error> {
    VirtualDisplay {
        pixels: mode.pixels()?,
        points: mode.logical_size,
        hdr: mode.hdr,
    }
    .encode()
}

/// Command 13. The Mac answers with a new display layout. From then on both the
/// pixels and the pointer belong to that display.
pub(crate) fn select(id: u32) -> [u8; 8] {
    const ONE_DISPLAY: u8 = 0;
    let mut message = [0; 8];
    message[0] = AppleCommand::SelectDisplay.id();
    message[1] = ONE_DISPLAY;
    message[4..].copy_from_slice(&id.to_be_bytes());
    message
}

/// Command 29 with one display that has one mode.
struct VirtualDisplay {
    pixels: Size,
    points: Size,
    hdr: bool,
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
    /// Mode flag for high dynamic range. The Mac then sends PQ video.
    const HDR: u32 = 1;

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
        data.put_u32(if self.hdr { Self::HDR } else { 0 });
        data
    }
}

fn length(bytes: usize) -> Result<u16, Error> {
    u16::try_from(bytes).map_err(|_| Error::Limit)
}

/// Reads DisplayInfo2 after its length. A 20-byte header precedes the displays.
/// Each has two rectangles. The one in points has its origin at the main
/// display, so another display can lie at negative coordinates. The one in
/// framebuffer pixels starts at the top left corner of the whole desktop. An
/// unknown version yields no displays.
pub(crate) fn displays(body: &[u8]) -> Result<Vec<MacDisplay>, Error> {
    const VERSION: u16 = 5;
    const HEADER_BYTES: usize = 20;
    const RECORD_BYTES: usize = 56;
    const MAX_DISPLAYS: u16 = 32;
    const MAIN: u32 = 1;
    if body.len() < HEADER_BYTES {
        return Err(Error::InvalidMessage);
    }
    let (header, records) = body.split_at(HEADER_BYTES);
    if u16::from_be_bytes([header[0], header[1]]) != VERSION {
        return Ok(Vec::new());
    }
    let count = u16::from_be_bytes([header[18], header[19]]);
    if count > MAX_DISPLAYS {
        return Err(Error::Limit);
    }
    (0..usize::from(count))
        .map(|index| {
            // The pixel format at the end of a record is not needed.
            let record = records
                .get(index * RECORD_BYTES..)
                .and_then(|rest| rest.get(..40))
                .ok_or(Error::InvalidMessage)?;
            let word = |at: usize| {
                u32::from_be_bytes([record[at], record[at + 1], record[at + 2], record[at + 3]])
            };
            let (x, y, size) = rectangle(&record[28..36])?;
            let (_, _, logical_size) = rectangle(&record[20..28])?;
            Ok(MacDisplay {
                id: word(16),
                bounds: Rect {
                    x,
                    y,
                    width: size.width,
                    height: size.height,
                },
                logical_size,
                is_main: word(36) & MAIN != 0,
            })
        })
        .collect()
}

/// Top, left, bottom and right edges. A negative edge wraps around.
fn rectangle(edges: &[u8]) -> Result<(u16, u16, Size), Error> {
    let edge = |at: usize| u16::from_be_bytes([edges[at], edges[at + 1]]);
    let (y, x) = (edge(0), edge(2));
    let size = Size {
        width: edge(6).wrapping_sub(x),
        height: edge(4).wrapping_sub(y),
    };
    // An inverted rectangle also ends up here.
    if size.width > i16::MAX as u16 || size.height > i16::MAX as u16 {
        return Err(Error::InvalidMessage);
    }
    size.pixel_count()?;
    Ok((x, y, size))
}

/// The size of the desktop that contains all displays.
pub(crate) fn extent(displays: &[MacDisplay]) -> Result<Size, Error> {
    let edge = |far: fn(Rect) -> (u16, u16)| {
        displays
            .iter()
            .map(|display| far(display.bounds))
            .map(|(start, length)| start.checked_add(length).ok_or(Error::InvalidMessage))
            .try_fold(0, |edge, end| Ok::<_, Error>(edge.max(end?)))
    };
    let size = Size {
        width: edge(|bounds| (bounds.x, bounds.width))?,
        height: edge(|bounds| (bounds.y, bounds.height))?,
    };
    size.pixel_count()?;
    Ok(size)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// One 56-byte record with its rectangles in points and pixels.
    fn record(id: u32, points: [i16; 4], pixels: [i16; 4], flags: u32) -> Vec<u8> {
        let mut record = vec![0; 16];
        record.put_u32(id);
        for [x, y, width, height] in [points, pixels] {
            for edge in [y, x, y + height, x + width] {
                record.put_i16(edge);
            }
        }
        record.put_u32(flags);
        record.resize(56, 0);
        record
    }
    fn layout(records: &[Vec<u8>]) -> Vec<u8> {
        let mut body = vec![0; 20];
        body[1] = 5;
        body[19] = records.len() as u8;
        body.extend(records.concat());
        body
    }

    #[test]
    fn retina_mode_preserves_logical_size_and_doubles_each_pixel_axis() -> Result<(), Error> {
        let mut mode = DisplayMode {
            retina: true,
            ..DisplayMode::standard(Size {
                width: 570,
                height: 402,
            })
        };
        let wire = configuration(mode)?;
        let dims: Vec<_> = wire[168..184]
            .chunks_exact(4)
            .map(|v| u32::from_be_bytes([v[0], v[1], v[2], v[3]]))
            .collect();
        assert_eq!(dims, [1140, 804, 570, 402]);
        mode.logical_size.width = 32768;
        assert!(configuration(mode).is_err());
        Ok(())
    }
    #[test]
    fn hdr_changes_only_the_flags_of_the_mode() -> Result<(), Error> {
        let mut mode = DisplayMode::standard(Size {
            width: 1600,
            height: 1200,
        });
        let standard = configuration(mode)?;
        mode.hdr = true;
        let high = configuration(mode)?;
        assert_eq!(standard[..192], high[..192]);
        assert_eq!(standard[192..], [0, 0, 0, 0]);
        assert_eq!(high[192..], [0, 0, 0, 1]);
        Ok(())
    }
    #[test]
    fn matches_pixel_and_point_mode_to_a_single_display() -> Result<(), Error> {
        let mode = configuration(DisplayMode::standard(Size {
            width: 1600,
            height: 1200,
        }))?;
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
        Ok(())
    }
    #[test]
    fn reads_every_display_with_its_place_in_the_desktop() -> Result<(), Error> {
        // A Retina display on the right of a smaller one that is placed lower.
        let body = layout(&[
            record(7, [0, 0, 1512, 982], [1920, 0, 3024, 1964], 1),
            record(9, [-1920, -98, 1920, 1080], [0, 884, 1920, 1080], 0),
        ]);
        let found = displays(&body)?;
        assert_eq!(found.iter().map(|d| d.id).collect::<Vec<_>>(), [7, 9]);
        assert!(found[0].is_main && !found[1].is_main);
        assert_eq!(
            found[0].logical_size,
            Size {
                width: 1512,
                height: 982
            }
        );
        assert_eq!(
            found[1].logical_size,
            Size {
                width: 1920,
                height: 1080
            }
        );
        assert_eq!(
            found[1].bounds,
            Rect {
                x: 0,
                y: 884,
                width: 1920,
                height: 1080
            }
        );
        assert_eq!(
            extent(&found)?,
            Size {
                width: 4944,
                height: 1964
            }
        );
        assert_eq!(select(9), [13, 0, 0, 0, 0, 0, 0, 9]);
        Ok(())
    }
    #[test]
    fn rejects_incomplete_and_impossible_displays() -> Result<(), Error> {
        let body = layout(&[record(1, [0, 0, 80, 60], [0, 0, 80, 60], 1)]);
        for length in [0, 19, 50, 59] {
            assert!(displays(&body[..length]).is_err());
        }
        assert!(displays(&layout(&[record(1, [0; 4], [0; 4], 1)])).is_err());
        let mut inverted = body.clone();
        inverted[52..54].fill(0);
        inverted[48..50].fill(1);
        assert!(displays(&inverted).is_err());
        let mut unknown = body.clone();
        unknown[1] = 6;
        assert!(displays(&unknown)?.is_empty());
        let mut many = body;
        many[18] = 1;
        assert!(matches!(displays(&many), Err(Error::Limit)));
        Ok(())
    }
}
