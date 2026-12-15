use flate2::{Decompress, FlushDecompress};

use crate::{
    error::Error,
    model::{Patch, Rect, Size},
    pixel::PixelFormat,
};

/// One instance per connection; ZRLE dictionaries must survive rectangles.
pub(crate) struct Decoder {
    format: PixelFormat,
    size: Size,
    framebuffer: Vec<u8>,
    zrle: Decompress,
    zlib: Decompress,
    tile_bytes: Vec<u8>,
}

pub(crate) enum Encoded {
    Raw(Vec<u8>),
    Copy { x: u16, y: u16 },
    Zrle(Vec<u8>),
    Zlib(Vec<u8>),
}

impl Decoder {
    pub(crate) fn new(size: Size, format: PixelFormat) -> Result<Self, Error> {
        Ok(Self {
            format,
            size,
            framebuffer: vec![0; size.pixel_count()? * 4],
            zrle: Decompress::new(true),
            zlib: Decompress::new(true),
            tile_bytes: Vec::new(),
        })
    }

    pub(crate) fn resize(&mut self, size: Size) -> Result<(), Error> {
        if size != self.size {
            self.framebuffer = vec![0; size.pixel_count()? * 4];
            self.size = size;
        }
        Ok(())
    }

    /// Keep an already complete patch, or assemble the fully received new mode.
    pub(crate) fn complete_frame(&self, patch: Patch) -> Patch {
        let rect = Rect {
            x: 0,
            y: 0,
            width: self.size.width,
            height: self.size.height,
        };
        if patch.rect == rect {
            patch
        } else {
            Patch {
                rect,
                pixels: self.framebuffer.clone(),
            }
        }
    }

    pub(crate) fn decode(&mut self, rect: Rect, encoded: Encoded) -> Result<Patch, Error> {
        let count = rect.validate(self.size)?;
        if count == 0 {
            match encoded {
                Encoded::Zlib(data) => inflate(&mut self.zlib, &data, &mut self.tile_bytes, 0)?,
                Encoded::Zrle(data) => inflate(&mut self.zrle, &data, &mut self.tile_bytes, 0)?,
                Encoded::Copy { x, y } => {
                    Rect { x, y, ..rect }.validate(self.size)?;
                }
                Encoded::Raw(bytes) if !bytes.is_empty() => return Err(Error::InvalidMessage),
                Encoded::Raw(_) => {}
            }
            return Ok(Patch {
                rect,
                pixels: Vec::new(),
            });
        }
        let pixels = match encoded {
            Encoded::Raw(wire) => self.format.decode(wire, count)?,
            Encoded::Copy { x, y } => {
                Rect { x, y, ..rect }.validate(self.size)?;
                let mut pixels = Vec::with_capacity(count * 4);
                let stride = usize::from(self.size.width) * 4;
                for row in usize::from(y)..usize::from(y) + usize::from(rect.height) {
                    let start = row * stride + usize::from(x) * 4;
                    pixels.extend_from_slice(
                        &self.framebuffer[start..start + usize::from(rect.width) * 4],
                    );
                }
                make_opaque(&mut pixels);
                pixels
            }
            Encoded::Zrle(data) => {
                inflate(
                    &mut self.zrle,
                    &data,
                    &mut self.tile_bytes,
                    count * 8 + 65536,
                )?;
                decode_tiles(self.format, rect, &self.tile_bytes)?
            }
            Encoded::Zlib(data) => {
                let mut pixels = Vec::new();
                inflate(
                    &mut self.zlib,
                    &data,
                    &mut pixels,
                    count * self.format.bytes_per_pixel(),
                )?;
                self.format.decode(pixels, count)?
            }
        };
        let stride = usize::from(self.size.width) * 4;
        let row_bytes = usize::from(rect.width) * 4;
        for (row, source) in pixels.chunks_exact(row_bytes).enumerate() {
            let start = (usize::from(rect.y) + row) * stride + usize::from(rect.x) * 4;
            self.framebuffer[start..start + row_bytes].copy_from_slice(source);
        }
        Ok(Patch { rect, pixels })
    }
}

fn make_opaque(pixels: &mut [u8]) {
    for pixel in pixels.chunks_exact_mut(4) {
        pixel[3] = 255;
    }
}

fn inflate(
    stream: &mut Decompress,
    data: &[u8],
    output: &mut Vec<u8>,
    limit: usize,
) -> Result<(), Error> {
    // One extra byte distinguishes an exact fit from excess output without
    // accepting more data than this rectangle's budget, even after a resize.
    output.clear();
    let mut consumed = 0;
    loop {
        let start = output.len();
        let growth = start.clamp(32 * 1024, 1024 * 1024);
        let end = (start + growth).min(limit + 1);
        output.resize(end, 0);
        let before_in = stream.total_in();
        let before_out = stream.total_out();
        stream
            .decompress(
                &data[consumed..],
                &mut output[start..],
                FlushDecompress::Sync,
            )
            .map_err(|_| Error::InvalidMessage)?;
        let read = (stream.total_in() - before_in) as usize;
        let written = (stream.total_out() - before_out) as usize;
        consumed += read;
        output.truncate(start + written);
        if output.len() > limit {
            return Err(Error::Limit);
        }
        if consumed == data.len() && output.len() < end {
            return Ok(());
        }
        if read == 0 && written == 0 {
            return Err(Error::InvalidMessage);
        }
    }
}

struct Bytes<'a> {
    remaining: &'a [u8],
}

impl Bytes<'_> {
    fn byte(&mut self) -> Result<u8, Error> {
        let (&value, remaining) = self.remaining.split_first().ok_or(Error::InvalidMessage)?;
        self.remaining = remaining;
        Ok(value)
    }

    fn pixel(&mut self, format: PixelFormat) -> Result<[u8; 4], Error> {
        let (source, remaining) = self
            .remaining
            .split_at_checked(format.compact_bytes())
            .ok_or(Error::InvalidMessage)?;
        self.remaining = remaining;
        let mut pixel = [0; 4];
        format.expand_compact(source, std::slice::from_mut(&mut pixel));
        Ok(pixel)
    }

    fn run(&mut self, available: usize) -> Result<usize, Error> {
        let mut length = 1;
        loop {
            let byte = self.byte()?;
            length += usize::from(byte);
            if length > available {
                return Err(Error::InvalidMessage);
            }
            if byte != 255 {
                return Ok(length);
            }
        }
    }
}

fn decode_tiles(format: PixelFormat, rect: Rect, data: &[u8]) -> Result<Vec<u8>, Error> {
    let width = usize::from(rect.width);
    let height = usize::from(rect.height);
    let mut pixels = vec![0; width * height * 4];
    let mut input = Bytes { remaining: data };
    let mut tile = Vec::with_capacity(64 * 64);
    for top in (0..height).step_by(64) {
        for left in (0..width).step_by(64) {
            let tile_width = 64.min(width - left);
            let tile_height = 64.min(height - top);
            let mode = input.byte()?;
            if (17..=127).contains(&mode) || mode == 129 {
                return Err(Error::InvalidMessage);
            }
            if mode == 0 {
                for row in top..top + tile_height {
                    let (source, remaining) = input
                        .remaining
                        .split_at_checked(tile_width * format.compact_bytes())
                        .ok_or(Error::InvalidMessage)?;
                    input.remaining = remaining;
                    let offset = (row * width + left) * 4;
                    let destination = &mut pixels[offset..offset + tile_width * 4];
                    format.expand_compact(source, destination.as_chunks_mut::<4>().0);
                }
                continue;
            }
            let palette_size = usize::from(mode & 127);
            let mut palette = [[0; 4]; 127];
            for entry in &mut palette[..palette_size] {
                *entry = input.pixel(format)?;
            }
            tile.clear();
            match mode {
                1 => tile.resize(tile_width * tile_height, palette[0]),
                2..=16 => {
                    let bits = if mode == 2 {
                        1
                    } else if mode <= 4 {
                        2
                    } else {
                        4
                    };
                    for _ in 0..tile_height {
                        let mut packed = 0;
                        for column in 0..tile_width {
                            let offset = (column * bits) % 8;
                            if offset == 0 {
                                packed = input.byte()?;
                            }
                            let index =
                                usize::from((packed >> (8 - bits - offset)) & ((1 << bits) - 1));
                            if index >= palette_size {
                                return Err(Error::InvalidMessage);
                            }
                            tile.push(palette[index]);
                        }
                    }
                }
                128..=255 => {
                    while tile.len() < tile_width * tile_height {
                        let available = tile_width * tile_height - tile.len();
                        let (pixel, run) = if mode == 128 {
                            (input.pixel(format)?, input.run(available)?)
                        } else {
                            let index = input.byte()?;
                            let entry = usize::from(index & 127);
                            if entry >= palette_size {
                                return Err(Error::InvalidMessage);
                            }
                            let run = if index & 128 != 0 {
                                input.run(available)?
                            } else {
                                1
                            };
                            (palette[entry], run)
                        };
                        tile.resize(tile.len() + run, pixel);
                    }
                }
                _ => return Err(Error::InvalidMessage),
            }
            for (row, source) in tile.chunks_exact(tile_width).enumerate() {
                let start = ((top + row) * width + left) * 4;
                pixels[start..start + tile_width * 4].copy_from_slice(source.as_flattened());
            }
        }
    }
    if !input.remaining.is_empty() {
        return Err(Error::InvalidMessage);
    }
    Ok(pixels)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copy_rect_preserves_overlapping_source() -> Result<(), Error> {
        let mut decoder = Decoder::new(
            Size {
                width: 3,
                height: 1,
            },
            PixelFormat::Rgb888,
        )?;
        decoder.decode(
            Rect {
                x: 0,
                y: 0,
                width: 3,
                height: 1,
            },
            Encoded::Raw(vec![1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0]),
        )?;
        let patch = decoder.decode(
            Rect {
                x: 1,
                y: 0,
                width: 2,
                height: 1,
            },
            Encoded::Copy { x: 0, y: 0 },
        )?;
        assert_eq!(patch.pixels, [1, 0, 0, 255, 2, 0, 0, 255]);
        Ok(())
    }

    #[test]
    fn reduced_color_decodes_raw_compressed_and_copied_pixels()
    -> Result<(), Box<dyn std::error::Error>> {
        use flate2::{Compression, write::ZlibEncoder};
        use std::io::Write;

        let size = Size {
            width: 4,
            height: 1,
        };
        let rect = Rect {
            x: 0,
            y: 0,
            width: 4,
            height: 1,
        };
        let mut decoder = Decoder::new(size, PixelFormat::Rgb565)?;
        let red = [0, 0, 255, 255];
        let green = [0, 255, 0, 255];
        let blue = [255, 0, 0, 255];
        let white = [255, 255, 255, 255];
        let wire = [0, 248, 224, 7, 31, 0, 255, 255];
        let expected = [red, green, blue, white].concat();
        assert_eq!(
            decoder.decode(rect, Encoded::Raw(wire.to_vec()))?.pixels,
            expected
        );
        let mut compressed = ZlibEncoder::new(Vec::new(), Compression::fast());
        compressed.write_all(&wire)?;
        assert_eq!(
            decoder
                .decode(rect, Encoded::Zlib(compressed.finish()?))?
                .pixels,
            expected
        );
        let shifted = Rect {
            x: 1,
            width: 3,
            ..rect
        };
        assert_eq!(
            decoder
                .decode(shifted, Encoded::Copy { x: 0, y: 0 })?
                .pixels,
            expected[..12]
        );
        assert!(
            decoder
                .decode(rect, Encoded::Raw(wire[..7].to_vec()))
                .is_err()
        );
        for (encoded, expected) in [
            (vec![0, 0, 248, 224, 7, 31, 0, 255, 255], expected),
            (vec![1, 31, 0], blue.repeat(4)),
            (
                vec![2, 0, 248, 31, 0, 0b01010000],
                [red, blue, red, blue].concat(),
            ),
            (
                vec![128, 0, 248, 1, 31, 0, 1],
                [red, red, blue, blue].concat(),
            ),
            (
                vec![130, 0, 248, 31, 0, 128, 1, 129, 1],
                [red, red, blue, blue].concat(),
            ),
        ] {
            assert_eq!(decode_tiles(PixelFormat::Rgb565, rect, &encoded)?, expected);
            assert!(
                decode_tiles(PixelFormat::Rgb565, rect, &encoded[..encoded.len() - 1]).is_err()
            );
        }
        Ok(())
    }

    #[test]
    fn packed_rows_restart_at_byte_boundaries() -> Result<(), Error> {
        let pixels = decode_tiles(
            PixelFormat::Rgb888,
            Rect {
                x: 0,
                y: 0,
                width: 3,
                height: 2,
            },
            &[2, 1, 2, 3, 4, 5, 6, 0b01000000, 0b10100000],
        )?;
        assert_eq!(
            pixels.chunks_exact(4).map(|p| p[0]).collect::<Vec<_>>(),
            [1, 4, 1, 4, 1, 4]
        );
        Ok(())
    }

    #[test]
    fn rejects_overlong_runs_and_truncated_tiles() {
        let rect = Rect {
            x: 0,
            y: 0,
            width: 2,
            height: 1,
        };
        assert!(decode_tiles(PixelFormat::Rgb888, rect, &[128, 0, 0, 0, 255]).is_err());
        assert!(decode_tiles(PixelFormat::Rgb888, rect, &[0, 0, 0, 0]).is_err());
        assert!(decode_tiles(PixelFormat::Rgb888, rect, &[129]).is_err());
    }

    #[test]
    fn raw_tiles_and_solid_tiles_share_partial_rows_and_columns() -> Result<(), Error> {
        let rect = Rect {
            x: 0,
            y: 0,
            width: 67,
            height: 65,
        };
        let mut encoded = Vec::new();
        let mut expected = vec![0; 67 * 65 * 4];
        for top in [0, 64] {
            for left in [0, 64] {
                let solid = top == 0 && left == 64;
                encoded.push(u8::from(solid));
                if solid {
                    encoded.extend([17, 18, 19]);
                }
                for y in top..(top + 64).min(65) {
                    for x in left..(left + 64).min(67) {
                        let color = if solid {
                            [17, 18, 19]
                        } else {
                            let color = [x as u8, y as u8, (x ^ y) as u8];
                            encoded.extend(color);
                            color
                        };
                        let offset = (y * 67 + x) * 4;
                        expected[offset..offset + 4]
                            .copy_from_slice(&[color[0], color[1], color[2], 255]);
                    }
                }
            }
        }
        assert_eq!(decode_tiles(PixelFormat::Rgb888, rect, &encoded)?, expected);
        encoded.pop();
        assert!(decode_tiles(PixelFormat::Rgb888, rect, &encoded).is_err());
        Ok(())
    }

    #[test]
    fn reused_inflate_storage_obeys_each_rectangle_limit() -> Result<(), Box<dyn std::error::Error>>
    {
        use flate2::{Compress, Compression, FlushCompress};
        let mut compressor = Compress::new(Compression::fast(), true);
        let mut stream = Decompress::new(true);
        let mut output = Vec::new();
        for (size, limit) in [(100_000, 100_000), (32_768, 32_768), (17, 16)] {
            let original = vec![3; size];
            let mut encoded = Vec::with_capacity(size + 1024);
            compressor.compress_vec(&original, &mut encoded, FlushCompress::Sync)?;
            let result = inflate(&mut stream, &encoded, &mut output, limit);
            if size <= limit {
                result?;
                assert_eq!(output, original);
            } else {
                assert!(matches!(result, Err(Error::Limit)));
            }
        }
        Ok(())
    }

    #[test]
    fn compression_dictionary_survives_rectangles_and_resize()
    -> Result<(), Box<dyn std::error::Error>> {
        use flate2::{Compress, Compression, FlushCompress};
        let mut compressor = Compress::new(Compression::fast(), true);
        let mut decoder = Decoder::new(
            Size {
                width: 64,
                height: 64,
            },
            PixelFormat::Rgb888,
        )?;
        for width in [64, 32, 64] {
            let size = Size { width, height: 64 };
            decoder.resize(size)?;
            let rect = Rect {
                x: 0,
                y: 0,
                width,
                height: 64,
            };
            let raw = [11, 22, 33, 255].repeat(size.pixel_count()?);
            let mut encoded = Vec::with_capacity(raw.len() + 1024);
            compressor.compress_vec(&raw, &mut encoded, FlushCompress::Sync)?;
            assert_eq!(decoder.decode(rect, Encoded::Zlib(encoded))?.pixels, raw);
        }
        Ok(())
    }

    #[test]
    fn decompression_stops_at_the_pixel_budget() -> Result<(), Box<dyn std::error::Error>> {
        use std::io::Write;
        let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
        encoder.write_all(&vec![0; 65536])?;
        assert!(matches!(
            inflate(
                &mut Decompress::new(true),
                &encoder.finish()?,
                &mut Vec::new(),
                4
            ),
            Err(Error::Limit)
        ));
        Ok(())
    }

    /// A repeatable host workload, not an end-to-end latency or phone benchmark.
    #[test]
    #[ignore = "run explicitly with --release --ignored --nocapture"]
    fn measure_4k_decode() -> Result<(), Box<dyn std::error::Error>> {
        use flate2::{Compress, Compression, FlushCompress};
        use std::{hint::black_box, time::Instant};
        let _ = tracing_subscriber::fmt()
            .with_target(false)
            .without_time()
            .try_init();
        let size = Size {
            width: 3840,
            height: 2160,
        };
        let rect = Rect {
            x: 0,
            y: 0,
            width: size.width,
            height: size.height,
        };
        let pixels = [23, 58, 91, 255].repeat(size.pixel_count()?);
        let mut decoder = Decoder::new(size, PixelFormat::Rgb888)?;
        let started = Instant::now();
        for _ in 0..50 {
            black_box(decoder.decode(rect, Encoded::Raw(pixels.clone()))?);
        }
        tracing::info!(
            workload = "raw_3840x2160",
            frames = 50,
            milliseconds_per_frame = started.elapsed().as_secs_f64() * 1000.0 / 50.0
        );

        let tiles = [1, 23, 58, 91]
            .repeat(usize::from(size.width).div_ceil(64) * usize::from(size.height).div_ceil(64));
        let mut compressor = Compress::new(Compression::fast(), true);
        let mut compressed = Vec::new();
        for _ in 0..50 {
            let mut bytes = Vec::with_capacity(tiles.len() + 1024);
            compressor.compress_vec(&tiles, &mut bytes, FlushCompress::Sync)?;
            compressed.push(bytes);
        }
        let started = Instant::now();
        for bytes in compressed {
            black_box(decoder.decode(rect, Encoded::Zrle(bytes))?);
        }
        tracing::info!(
            workload = "zrle_solid_tiles_3840x2160",
            frames = 50,
            milliseconds_per_frame = started.elapsed().as_secs_f64() * 1000.0 / 50.0
        );
        Ok(())
    }
}
