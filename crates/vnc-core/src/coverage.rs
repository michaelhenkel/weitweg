//! Tracks which pixels have arrived since a Mac capture surface was installed.

use crate::{
    error::Error,
    model::{Rect, Size},
};

pub(crate) struct Coverage {
    size: Size,
    missing: usize,
    received: Vec<u64>,
}

impl Coverage {
    pub(crate) fn new(size: Size) -> Result<Self, Error> {
        let missing = size.pixel_count()?;
        Ok(Self {
            size,
            missing,
            received: vec![0; missing.div_ceil(64)],
        })
    }

    /// The decoder validates rectangle bounds before publication.
    pub(crate) fn record(&mut self, rect: Rect) -> bool {
        debug_assert!(rect.validate(self.size).is_ok());
        if self.missing == 0 {
            return true;
        }
        let width = usize::from(rect.width);
        let height = usize::from(rect.height);
        if rect.width == self.size.width && rect.height == self.size.height {
            self.missing = 0;
            return true;
        }
        for y in usize::from(rect.y)..usize::from(rect.y) + height {
            let mut start = y * usize::from(self.size.width) + usize::from(rect.x);
            let end = start + width;
            while start < end {
                let offset = start % 64;
                let n = (end - start).min(64 - offset);
                let mask = (u64::MAX >> (64 - n)) << offset;
                let word = &mut self.received[start / 64];
                self.missing -= (mask & !*word).count_ones() as usize;
                *word |= mask;
                start += n;
            }
        }
        self.missing == 0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn overlaps_and_subword_rows_do_not_mask_missing_pixels() -> Result<(), Error> {
        let mut coverage = Coverage::new(Size {
            width: 69,
            height: 2,
        })?;
        let left = Rect {
            x: 0,
            y: 0,
            width: 68,
            height: 2,
        };
        assert!(!coverage.record(left));
        assert!(!coverage.record(left));
        assert!(!coverage.record(Rect {
            x: 64,
            y: 1,
            width: 5,
            height: 1
        }));
        assert!(coverage.record(Rect {
            x: 68,
            y: 0,
            width: 1,
            height: 1
        }));
        Ok(())
    }
}
