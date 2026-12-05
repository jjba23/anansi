// navigisto-engine-chromium-cef -- Chromium through CEF, behind the engine contract.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One frame's pixels, as CEF paints them.
//!
//! CEF's off-screen renderer hands `OnPaint` a buffer that is valid for the length of
//! the callback only, so the adapter copies it into a [`Bitmap`] of its own and keeps it
//! beside the frame's serial until the host asks for it.  The format is CEF's:
//! premultiplied BGRA, four bytes per pixel, rows packed at `width * 4` bytes, top to
//! bottom.
//!
//! # Why this type lives here and not in `navigisto-view`
//!
//! A [`navigisto_view::Frame`] is a view, a serial and a size, and deliberately no
//! pixels (README.org, invariant 1: the engine renders, and a host that copied pixels
//! through the contract would be a second renderer on a slower path).  A bitmap is the
//! *engine's own output* in the engine's own format, so it belongs to the engine
//! adapter -- the one place allowed to know what the engine paints and in what layout.
//! The host is the only caller, and it is the one that puts the pixels where the window
//! can see them (ADR-044).

use std::fmt;

use navigisto_view::Size;

/// One frame's pixels: premultiplied BGRA, `width * 4` bytes per row, top to bottom.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bitmap {
    size: Size,
    bytes: Vec<u8>,
}

impl Bitmap {
    /// A bitmap of `size` device pixels, from the bytes CEF painted.
    ///
    /// # Errors
    ///
    /// [`BitmapError::TooShort`] when `bytes` cannot hold the frame the size describes:
    /// a buffer shorter than `width * 4 * height` is not that frame, and a bitmap that
    /// accepted it would draw whatever happened to follow it in memory.
    pub fn new(size: Size, bytes: Vec<u8>) -> Result<Self, BitmapError> {
        let expected = length_of(size);
        if bytes.len() < expected {
            return Err(BitmapError::TooShort {
                size,
                length: bytes.len(),
                expected,
            });
        }
        Ok(Self { size, bytes })
    }

    /// The frame's size, in device pixels.
    #[must_use]
    pub const fn size(&self) -> Size {
        self.size
    }

    /// The pixels themselves, exactly as CEF painted them.
    #[must_use]
    pub fn bytes(&self) -> &[u8] {
        &self.bytes
    }
}

/// Why a buffer is not the frame it claimed to be.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BitmapError {
    /// The buffer is shorter than the frame's size needs.
    TooShort {
        /// The size the frame claimed.
        size: Size,
        /// How many bytes there were.
        length: usize,
        /// How many the size needs.
        expected: usize,
    },
}

impl fmt::Display for BitmapError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TooShort {
                size,
                length,
                expected,
            } => write!(
                formatter,
                "a {size} frame needs {expected} bytes of premultiplied BGRA pixels, and \
                 this one has {length}"
            ),
        }
    }
}

impl std::error::Error for BitmapError {}

/// The bytes a `size` frame occupies.
///
/// Saturating rather than wrapping: a size whose area overflows a `usize` is not a
/// buffer any machine has, and answering `usize::MAX` makes every real buffer shorter
/// than it instead of making a small one look big enough.
///
/// The window's half of the path multiplies the same way (`navigisto_chrome`'s
/// `page::length_of`): the adapter does not depend on the chrome crate and the chrome
/// crate must not learn CEF's layout, so the rule is written twice, named at both ends,
/// and proved by a test on each side.
fn length_of(size: Size) -> usize {
    (size.width as usize)
        .checked_mul(4)
        .and_then(|row| row.checked_mul(size.height as usize))
        .unwrap_or(usize::MAX)
}

#[cfg(test)]
mod tests {
    //! The bitmap's one rule, without CEF: a buffer must be as long as the size it
    //! claims.  Everything else about it is its accessors, which cannot be wrong.

    use navigisto_view::Size;

    use super::{Bitmap, BitmapError, length_of};

    #[test]
    fn a_bitmap_holds_exactly_the_rows_the_size_needs() {
        let bitmap = Bitmap::new(Size::new(2, 2), vec![0; 16]).expect("16 bytes are 2 by 2");
        assert_eq!(bitmap.size(), Size::new(2, 2));
        assert_eq!(bitmap.bytes().len(), 16);
        assert_eq!(length_of(Size::new(1280, 800)), 4_096_000);
    }

    #[test]
    fn a_short_buffer_is_refused_by_naming_both_lengths() {
        let refused =
            Bitmap::new(Size::new(2, 2), vec![0; 15]).expect_err("15 bytes are not 2 by 2");
        assert_eq!(
            refused,
            BitmapError::TooShort {
                size: Size::new(2, 2),
                length: 15,
                expected: 16,
            }
        );
        let sentence = refused.to_string();
        assert!(
            sentence.contains("needs 16 bytes") && sentence.contains("has 15"),
            "the refusal must say what the size needs and what it got: {sentence}"
        );
    }

    #[test]
    fn a_longer_buffer_is_the_frame_it_starts_with() {
        // CEF paints exactly `width * 4 * height`; a longer buffer is not a refusal,
        // because the frame is its first rows and a caller who kept more is not wrong.
        let bitmap = Bitmap::new(Size::new(1, 1), vec![7; 8]).expect("8 bytes hold a 1 by 1");
        assert_eq!(
            bitmap.bytes(),
            &[7; 8],
            "the accessor answers what was given"
        );
    }
}
