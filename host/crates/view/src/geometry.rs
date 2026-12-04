// navigisto-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Geometry: the units the contract is written in.
//!
//! Three units, and one rule about which is which, because a backend and a host
//! that disagreed about pixels would disagree about everything:
//!
//! - a [`Rect`] is in *logical points*, in the view's own coordinate space, with
//!   the origin at the view's top-left corner.  Pointer input arrives in these and
//!   the rectangle a caller presents into is one of these.
//! - a [`Size`] is in *device pixels*.  A frame's size is one of these: the engine
//!   renders at the display's resolution, not at the point grid.
//! - a [`Scale`] is the ratio between the two, in device pixels per logical point.
//!   It is a type and not an `f32` because a scale is validated once, where it
//!   enters the process, and never again on a per-frame path.
//!
//! Nothing here rounds on its own: [`Scale::pixels`] is the one place a length in
//! points becomes a length in pixels, and it says how it rounds, so a backend and a
//! test cannot round differently.

use std::fmt;

/// A width and a height in device pixels.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Size {
    /// The width, in device pixels.
    pub width: u32,
    /// The height, in device pixels.
    pub height: u32,
}

impl Size {
    /// A zero size, which is what a view that has not been given a rectangle yet
    /// has.
    pub const ZERO: Self = Self {
        width: 0,
        height: 0,
    };

    /// A size of `width` by `height` device pixels.
    #[must_use]
    pub const fn new(width: u32, height: u32) -> Self {
        Self { width, height }
    }

    /// Whether either dimension is zero, in which case there is nothing to draw.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.width == 0 || self.height == 0
    }

    /// How many pixels there are, widened so that a large display cannot overflow
    /// the answer.
    #[must_use]
    pub const fn area(&self) -> u64 {
        self.width as u64 * self.height as u64
    }
}

impl fmt::Display for Size {
    /// `1280x720`, which is how a frame's size reads in a report.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}x{}", self.width, self.height)
    }
}

/// A position in logical points, relative to the view's top-left corner.
///
/// The type exists so that a pointer position cannot be mistaken for a size or a
/// pixel, and so that negative coordinates (a pointer dragged above a view) are a
/// value rather than a bug.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Point {
    /// The horizontal offset, in logical points.
    pub x: i32,
    /// The vertical offset, in logical points.
    pub y: i32,
}

impl Point {
    /// The top-left corner.
    pub const ORIGIN: Self = Self { x: 0, y: 0 };

    /// A position `x` points right and `y` points down from the view's origin.
    #[must_use]
    pub const fn new(x: i32, y: i32) -> Self {
        Self { x, y }
    }
}

/// A rectangle in logical points, in the view's own coordinate space.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Rect {
    /// The left edge, in logical points.
    pub x: i32,
    /// The top edge, in logical points.
    pub y: i32,
    /// The rectangle's size.
    pub size: Size,
}

impl Rect {
    /// A rectangle at `(x, y)` with `size`.
    ///
    /// The size is in the same unit as the origin (logical points) because a
    /// rectangle is one thing: putting half of it in pixels and half in points
    /// would make every comparison between two rectangles a question about which
    /// half was meant.
    #[must_use]
    pub const fn new(x: i32, y: i32, size: Size) -> Self {
        Self { x, y, size }
    }

    /// A rectangle at the view's origin, which is the whole-view case.
    #[must_use]
    pub const fn from_size(size: Size) -> Self {
        Self { x: 0, y: 0, size }
    }

    /// The rectangle's width.
    #[must_use]
    pub const fn width(&self) -> u32 {
        self.size.width
    }

    /// The rectangle's height.
    #[must_use]
    pub const fn height(&self) -> u32 {
        self.size.height
    }

    /// Whether there is nothing to draw.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.size.is_empty()
    }

    /// The number of points the rectangle covers.
    #[must_use]
    pub const fn area(&self) -> u64 {
        self.size.area()
    }

    /// The rectangle's top-left corner.
    #[must_use]
    pub const fn origin(&self) -> Point {
        Point::new(self.x, self.y)
    }
}

/// A device scale: device pixels per logical point.
///
/// The value is validated where it is built, so every `Scale` in the tree is a
/// finite positive number and no caller has to ask whether it is safe to divide by
/// it.  `1.0` is a display with no scaling, `2.0` a HiDPI display, and a fractional
/// value is normal: the platform's own setting is what it is.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Scale(f32);

impl Scale {
    /// A display with no scaling.
    pub const ONE: Self = Self(1.0);

    /// A scale of `factor` device pixels per logical point.
    ///
    /// Fails for a factor that is zero, negative, infinite or not a number: those
    /// are not displays, and a scale of zero would make every frame zero pixels
    /// wide while looking like a successful call.
    pub fn new(factor: f32) -> Result<Self, GeometryError> {
        if !factor.is_finite() {
            return Err(GeometryError::Scale {
                factor,
                reason: "it is not a finite number",
            });
        }
        if factor <= 0.0 {
            return Err(GeometryError::Scale {
                factor,
                reason: "it is zero or negative, and a scale that draws nothing is not a scale",
            });
        }
        Ok(Self(factor))
    }

    /// The factor, in device pixels per logical point.
    #[must_use]
    pub const fn get(&self) -> f32 {
        self.0
    }

    /// `points` logical points, in device pixels, rounded to the nearest pixel.
    ///
    /// This is the one conversion from points to pixels in the crate.  It rounds
    /// half up and saturates rather than overflowing, because a frame size is a
    /// count and a display that asked for more pixels than a `u32` holds is a
    /// question with a wrong answer rather than a reason to panic.
    #[must_use]
    pub fn pixels(&self, points: u32) -> u32 {
        let scaled = self.0 * points as f32;
        if scaled >= u32::MAX as f32 {
            u32::MAX
        } else {
            (scaled + 0.5) as u32
        }
    }
}

impl fmt::Display for Scale {
    /// `1.5x`, which is how a scale reads in an error and a report.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{}x", self.0)
    }
}

/// Why a piece of geometry could not be built.
///
/// The variants carry a reason and not a code, in the style of
/// `platform-linux`'s services: the reader of the sentence is either the next
/// person implementing the backend or a user filing a report, and both need to know
/// *what* about the value was wrong.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum GeometryError {
    /// A scale factor that is not a usable device scale.
    Scale {
        /// The factor as it was given, kept so the sentence can quote it.
        factor: f32,
        /// Which rule the factor broke.
        reason: &'static str,
    },
}

impl fmt::Display for GeometryError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Scale { factor, reason } => {
                write!(
                    formatter,
                    "the scale factor {factor} is not usable: {reason}"
                )
            }
        }
    }
}

impl std::error::Error for GeometryError {}
