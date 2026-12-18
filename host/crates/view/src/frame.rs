// anansi-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Frames, damage, and the surface a backend presents into.
//!
//! README.md, the display backends give the backend one job in one sentence: *"present a
//! frame at a rectangle, scale and damage"*.  This module is those four nouns.
//!
//! # A frame carries no pixels
//!
//! [`Frame`] says which view has a new picture, which serial it has and how big it
//! is.  It deliberately does not carry the pixels, and that is invariant 1 of
//! README.md ("the engine renders"): the pixels live in the engine's own surface
//! (`native`) or in a texture the engine handed over (`texture`), and a host that
//! copied them through this crate would be a second renderer with a slower path.
//! What the recording surface below records is therefore the *presentation* -- where
//! and how a frame was shown -- which is exactly what a test can assert and what the
//! GPU path will later do for real.
//!
//! # The surface is infallible on purpose
//!
//! [`Surface::present`] returns nothing.  A backend acquires its surface when it
//! attaches a view (that is where a texture is imported or a child view is created),
//! so a surface that could not be presented into has already failed by then, by
//! name.  Making `present` fallible would create a per-frame error path that no
//! caller could do anything with, and the honest place for "the GPU context went
//! away" is the engine's crash path (README.md, the failure model), not the frame loop.

use std::cell::RefCell;
use std::fmt;
use std::rc::Rc;

use crate::geometry::{Rect, Scale, Size};
use crate::ids::{FrameSerial, ViewId};

/// One frame the engine produced for one view.
///
/// A frame is a claim: this view has a new picture, of this size, with this serial.
/// The size is in device pixels, because that is the resolution the engine rendered
/// at; the rectangle it is presented into is in logical points, because that is where
/// the host placed the view.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Frame {
    view: ViewId,
    serial: FrameSerial,
    size: Size,
}

impl Frame {
    /// The frame `serial` of `view`, `size` device pixels large.
    #[must_use]
    pub const fn new(view: ViewId, serial: FrameSerial, size: Size) -> Self {
        Self { view, serial, size }
    }

    /// The view the frame belongs to.
    #[must_use]
    pub const fn view(&self) -> ViewId {
        self.view
    }

    /// The frame's serial, as the engine minted it.
    #[must_use]
    pub const fn serial(&self) -> FrameSerial {
        self.serial
    }

    /// The frame's size in device pixels.
    #[must_use]
    pub const fn size(&self) -> Size {
        self.size
    }
}

/// Which parts of a view's rectangle a frame changed.
///
/// A backend that can honour rectangles says so with
/// [`Capability::DamageRects`](crate::Capability::DamageRects) and repaints only what
/// changed; one that cannot says so, and a caller that hands it rectangles gets a
/// named refusal rather than a full repaint that was never asked for.  A backend
/// that quietly ignored the damage it was given would make the host's own
/// bookkeeping wrong in a way no test could see, which is why the refusal exists.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Damage {
    /// The whole rectangle changed.
    Full,
    /// Only these rectangles changed, in the view's own coordinate space.
    Rects(Vec<Rect>),
}

impl Damage {
    /// A damage report that names the rectangles that changed.
    #[must_use]
    pub fn rects(rects: impl IntoIterator<Item = Rect>) -> Self {
        Self::Rects(rects.into_iter().collect())
    }

    /// Whether the whole rectangle changed.
    #[must_use]
    pub const fn is_full(&self) -> bool {
        matches!(self, Self::Full)
    }

    /// Whether any part of the rectangle changed.
    ///
    /// A `Rects` damage with no rectangles and an empty rectangle are both "nothing
    /// changed", and a caller that asks before presenting saves a frame.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        match self {
            Self::Full => false,
            Self::Rects(rects) => rects.iter().all(Rect::is_empty),
        }
    }

    /// The rectangles that changed, or `None` when the whole rectangle did.
    ///
    /// The shape is an [`Option`] and not a slice that is empty for [`Damage::Full`],
    /// because "the whole rectangle" and "no rectangles" are different reports and a
    /// slice would make them the same value.
    #[must_use]
    pub fn rectangles(&self) -> Option<&[Rect]> {
        match self {
            Self::Full => None,
            Self::Rects(rects) => Some(rects),
        }
    }
}

/// One present, as it happened: the frame, where it landed and what changed.
///
/// This is both what a backend hands its surface and what it returns to its caller,
/// so the receipt a host gets and the record a test reads are the same values.  A
/// backend cannot report one thing and draw another without the difference showing.
#[derive(Clone, Debug, PartialEq)]
pub struct Presented {
    /// The view the frame belongs to.
    pub view: ViewId,
    /// The frame's serial, as the engine minted it.
    pub serial: FrameSerial,
    /// The frame's own size, in device pixels.
    pub size: Size,
    /// Where in the view the frame was drawn, in logical points.
    pub rect: Rect,
    /// The scale the frame was drawn at.
    pub scale: Scale,
    /// Which parts of `rect` the frame changed.
    pub damage: Damage,
}

impl Presented {
    /// The presentation of `frame` into `rect`, at `scale`, with `damage`.
    ///
    /// The geometry is taken as given rather than recomputed from the frame: a
    /// frame's size is in device pixels and the rectangle is in points, and a backend
    /// that derived one from the other would be the second implementation of
    /// [`Scale::pixels`](crate::Scale::pixels) this crate exists to prevent.
    #[must_use]
    pub fn new(frame: &Frame, rect: Rect, scale: Scale, damage: Damage) -> Self {
        Self {
            view: frame.view(),
            serial: frame.serial(),
            size: frame.size(),
            rect,
            scale,
            damage,
        }
    }
}

/// Where a backend shows its frames.
///
/// One method, because a surface has one job.  [`RecordingSurface`] is the
/// implementation this milestone ships and every test uses; the GPU surfaces arrive
/// with the backends' real bodies (M0-06 for CEF), and they implement this trait, so
/// nothing above a backend changes when they do.
pub trait Surface {
    /// Show `presentation`.
    fn present(&mut self, presentation: &Presented);
}

/// A surface that records every present instead of drawing it.
///
/// It is not a stub and not a mock: it is the surface a `frame`/headless backend and
/// every backend harness present into (README.md, the display backends list `frame` as a
/// real backend for CI and SSH, and the testing and CI chapter names a recording surface as how "the
/// view backends" layer is tested).  Because it keeps the whole [`Presented`] value,
/// a test can assert the rectangle, the scale and the damage a backend claims, which
/// is the only way "present" can be proved without a display.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct RecordingSurface {
    presentations: Vec<Presented>,
}

impl RecordingSurface {
    /// An empty recorder.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            presentations: Vec::new(),
        }
    }

    /// A recorder a backend owns and a test can also read.
    ///
    /// The two handles are the same recording, because a backend owns the surface it
    /// presents into and a test has to see what it presented: a recorder that had to
    /// be handed back would force every assertion to happen after the backend's life,
    /// which is exactly when the interesting calls are over.
    #[must_use]
    pub fn shared() -> Rc<RefCell<Self>> {
        Rc::new(RefCell::new(Self::new()))
    }

    /// Every present, in the order it happened.
    #[must_use]
    pub fn presentations(&self) -> &[Presented] {
        &self.presentations
    }

    /// The last present, if there was one.
    #[must_use]
    pub fn last(&self) -> Option<&Presented> {
        self.presentations.last()
    }

    /// The presents for one view, in order.
    pub fn for_view(&self, view: ViewId) -> impl Iterator<Item = &Presented> {
        self.presentations
            .iter()
            .filter(move |presented| presented.view == view)
    }

    /// How many presents were recorded.
    #[must_use]
    pub fn len(&self) -> usize {
        self.presentations.len()
    }

    /// Whether nothing was presented yet.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.presentations.is_empty()
    }

    /// Forget every present, which is what a test does between two scenarios.
    pub fn clear(&mut self) {
        self.presentations.clear();
    }
}

impl Surface for RecordingSurface {
    fn present(&mut self, presentation: &Presented) {
        self.presentations.push(presentation.clone());
    }
}

impl<S: Surface + ?Sized> Surface for Rc<RefCell<S>> {
    /// A shared recorder is a surface, so a backend can be handed one while the test
    /// that made it keeps the other handle.
    ///
    /// The borrow is taken for the length of one present and released: nothing in this
    /// crate presents from inside a present, so the two handles cannot meet at a
    /// borrow that is already held.
    fn present(&mut self, presentation: &Presented) {
        self.borrow_mut().present(presentation);
    }
}

impl fmt::Display for Presented {
    /// `view 3 frame 2 1280x720 at 0,0 640x360 1x`, which is one line of a harness
    /// report: which view, which frame, how big, where, at what scale.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "{} {} {} at {},{} {}x{} {}",
            self.view,
            self.serial,
            self.size,
            self.rect.x,
            self.rect.y,
            self.rect.width(),
            self.rect.height(),
            self.scale
        )
    }
}
