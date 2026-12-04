// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The headless chrome backend: the test double that replaces GTK (README.org, Section
//! 3.4; task M0-08).
//!
//! Section 3.4's third row is `headless` -- *"tests: deterministic, no display"* -- and
//! M0-08's second acceptance criterion is that it *replaces* the native backend in a
//! test.  That is a real requirement and not a convenience: this tree is developed and
//! tested on machines with no display, so a chrome whose only backend needs a window
//! could not be tested at all, and the milestone's first criterion ("repaints only on
//! state change") would have nothing to count.
//!
//! # What it does, and what it must never do
//!
//! It records every [`ChromeState`] it is rendered, in the order it was rendered, and
//! counts renders and presents.  It does not draw, does not lay out, does not shape text
//! and does not parse anything: the state is already a value, and the interesting thing
//! about a test double here is *which state was drawn and how often*, not what a picture
//! would have looked like.  A double that rendered would be a second renderer to keep in
//! step with GTK's, which is the cost Section 1.3 refuses ("pixel-identical chrome across
//! platforms" is a non-goal).
//!
//! # Why it claims none of the three capabilities
//!
//! Cheap honesty rather than modesty.  A test double does not shape text (it never draws
//! a glyph), does not receive input methods (its input is a test's own table) and is not
//! in any accessibility tree (`--doctor` on a machine with no display has no window to
//! describe).  Each "no" carries its sentence, so a test can assert what this backend
//! *cannot* do -- which is invariant 6's whole point, and what makes the pair of backends
//! in `tests/repaint.rs` a comparison rather than a formality.

use crate::backend::{ChromeBackend, ChromeError};
use crate::capabilities::{ChromeCapabilities, ChromeCapability};
use crate::state::ChromeState;
use navigisto_view::Support;

/// The backend's name, as [`ChromeBackend::name`] and a report spell it.
pub const NAME: &str = "headless";

/// Why a test double does not shape text.
const TEXT_SHAPING: &str = concat!(
    "the headless backend records the strings it is given and draws no glyph, so there ",
    "is no line breaking, ligature or font fallback for it to do; shaping belongs to the ",
    "backends that put text on a screen"
);

/// Why a test double never sees an input method.
const IME: &str = concat!(
    "a test double takes its input from the test's own table of chords and states, so no ",
    "composition ever reaches it: there is no widget with a text entry to compose into"
);

/// Why a test double is in no accessibility tree.
const ACCESSIBILITY: &str = concat!(
    "nothing is displayed, so there is no window, no widget and no platform accessibility ",
    "tree for this backend's text to be part of; a screen reader cannot be shown a test"
);

/// A chrome backend that records the states it is rendered.
///
/// It is the backend tests use, and the one the repaint counter of this milestone is
/// proved against.
#[derive(Clone, Debug, Default)]
pub struct HeadlessChrome {
    rendered: Vec<ChromeState>,
    presents: u64,
}

impl HeadlessChrome {
    /// A backend that has been rendered nothing yet.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Every state rendered, oldest first.
    ///
    /// This is "what was drawn", exactly: the states themselves, not a transcript of
    /// calls, so a test compares a `Vec<ChromeState>` and not a log of strings.
    #[must_use]
    pub fn rendered(&self) -> &[ChromeState] {
        &self.rendered
    }

    /// The last state rendered, or `None` before the first render.
    #[must_use]
    pub fn last(&self) -> Option<&ChromeState> {
        self.rendered.last()
    }

    /// How many times a state was rendered.
    #[must_use]
    pub fn render_count(&self) -> usize {
        self.rendered.len()
    }

    /// How many times a render was handed to the display.
    ///
    /// A headless backend has no display, so "presented" means "the backend said it was
    /// done"; counting it is what lets a test assert that a repaint is one render *and*
    /// one present, instead of a render left dangling.
    #[must_use]
    pub fn present_count(&self) -> u64 {
        self.presents
    }
}

impl ChromeBackend for HeadlessChrome {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> ChromeCapabilities {
        ChromeCapabilities::declare(|capability| match capability {
            ChromeCapability::TextShaping => Support::No {
                reason: TEXT_SHAPING,
            },
            ChromeCapability::Ime => Support::No { reason: IME },
            ChromeCapability::Accessibility => Support::No {
                reason: ACCESSIBILITY,
            },
        })
    }

    fn render(&mut self, state: &ChromeState) -> Result<(), ChromeError> {
        self.rendered.push(state.clone());
        Ok(())
    }

    fn present(&mut self) -> Result<(), ChromeError> {
        self.presents += 1;
        Ok(())
    }
}
