// anansi-view -- one frame's pixels, as an engine adapter hands them to the host.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One frame's pixels: the shared shape every engine adapter's output has.
//!
//! [`Bitmap`] is what an off-screen engine hands the host beside a
//! [`Frame`](crate::Frame)'s serial, so the host can put the picture where the window
//! can see it (ADR-044) without knowing which engine painted it.  The format is the one
//! both adapters produce: premultiplied BGRA, four bytes per pixel, rows packed at
//! `width * 4` bytes, top to bottom -- CEF's `OnPaint` layout and the
//! `B8g8r8a8Premultiplied` `GdkTexture` WebKitGTK's snapshot returns.
//!
//! # Why a bitmap is beside the frame and not inside it
//!
//! A [`crate::Frame`] is still a view, a serial and a size, and deliberately no pixels
//! (README.org, invariant 1: the engine renders, and a host that copied pixels through
//! the contract would be a second renderer on a slower path).  The bitmap is the
//! *engine's own output*; it is a shared value here so that the host can be
//! engine-agnostic about pixels -- one type for every adapter's `take_bitmap` --
//! while the view contract itself stays a description of geometry.

use std::fmt;

use crate::geometry::Size;

/// One frame's pixels: premultiplied BGRA, `width * 4` bytes per row, top to bottom.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bitmap {
    size: Size,
    bytes: Vec<u8>,
}

impl Bitmap {
    /// A bitmap of `size` device pixels, from the bytes an engine painted.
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

    /// The pixels themselves, exactly as the engine painted them.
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
/// The window's half of the path multiplies the same way (`anansi_chrome`'s
/// `page::length_of`): the view crate does not depend on the chrome crate and the
/// chrome crate must not learn an engine's layout, so the rule is written twice, named
/// at both ends, and proved by a test on each side.
fn length_of(size: Size) -> usize {
    (size.width as usize)
        .checked_mul(4)
        .and_then(|row| row.checked_mul(size.height as usize))
        .unwrap_or(usize::MAX)
}

#[cfg(test)]
mod tests {
    //! The bitmap's one rule, without an engine: a buffer must be as long as the size it
    //! claims.  Everything else about it is its accessors, which cannot be wrong.

    use crate::geometry::Size;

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
        // An engine paints exactly `width * 4 * height`; a longer buffer is not a
        // refusal, because the frame is its first rows and a caller who kept more is not
        // wrong.
        let bitmap = Bitmap::new(Size::new(1, 1), vec![7; 8]).expect("8 bytes hold a 1 by 1");
        assert_eq!(
            bitmap.bytes(),
            &[7; 8],
            "the accessor answers what was given"
        );
    }
}
