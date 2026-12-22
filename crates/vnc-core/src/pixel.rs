//! Negotiated true-color RFB wire formats. Decoded patches always use BGRA8.

use crate::error::Error;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum PixelFormat {
    #[default]
    Rgb888,
    Rgb565,
}

impl PixelFormat {
    fn descriptor(self) -> [u8; 16] {
        match self {
            Self::Rgb888 => [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0],
            Self::Rgb565 => [16, 16, 0, 1, 0, 31, 0, 63, 0, 31, 11, 5, 0, 0, 0, 0],
        }
    }

    pub(crate) fn set_format(self) -> [u8; 20] {
        let mut message = [0; 20];
        message[0] = crate::protocol::message::ClientMessage::SetPixelFormat.id();
        message[4..].copy_from_slice(&self.descriptor());
        message
    }

    pub(crate) fn bytes_per_pixel(self) -> usize {
        match self {
            Self::Rgb888 => 4,
            Self::Rgb565 => 2,
        }
    }

    pub(crate) fn compact_bytes(self) -> usize {
        match self {
            Self::Rgb888 => 3,
            Self::Rgb565 => 2,
        }
    }

    pub(crate) fn decode(self, mut wire: Vec<u8>, count: usize) -> Result<Vec<u8>, Error> {
        if wire.len() != count * self.bytes_per_pixel() {
            return Err(Error::InvalidMessage);
        }
        match self {
            Self::Rgb888 => {
                for pixel in wire.as_chunks_mut::<4>().0 {
                    pixel[3] = 255;
                }
                Ok(wire)
            }
            Self::Rgb565 => {
                let pixels: Vec<[u8; 4]> = wire
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .copied()
                    .map(bgra565)
                    .collect();
                Ok(pixels.into_flattened())
            }
        }
    }

    /// Input and destination lengths are validated by the ZRLE row parser.
    pub(crate) fn expand_compact(self, source: &[u8], destination: &mut [[u8; 4]]) {
        debug_assert_eq!(source.len(), destination.len() * self.compact_bytes());
        match self {
            Self::Rgb888 => {
                for (pixel, &[b, g, r]) in destination.iter_mut().zip(source.as_chunks::<3>().0) {
                    *pixel = [b, g, r, 255];
                }
            }
            Self::Rgb565 => {
                for (pixel, color) in destination.iter_mut().zip(source.as_chunks::<2>().0) {
                    *pixel = bgra565(*color);
                }
            }
        }
    }
}

fn bgra565(bytes: [u8; 2]) -> [u8; 4] {
    let value = u16::from_le_bytes(bytes);
    let b = (value & 31) as u8;
    let g = ((value >> 5) & 63) as u8;
    let r = (value >> 11) as u8;
    [
        (b << 3) | (b >> 2),
        (g << 2) | (g >> 4),
        (r << 3) | (r >> 2),
        255,
    ]
}
