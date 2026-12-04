// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The one contract a chrome backend implements (README.org, Section 3.4; task M0-08).
//!
//! Section 3.4's table names three backends for one state: `native` (GTK 4 in the host
//! window), `page` (a `navigisto:ui` page rendered by an engine) and `headless` (tests,
//! "deterministic, no display").  The host must not know which one it has, so it holds a
//! `Box<dyn ChromeBackend>` and a capability set, and everything it can ask is in this
//! trait.
//!
//! # Why the methods are these and not more
//!
//! - [`ChromeBackend::render`] is handed *the whole state* every time.  There is no
//!   `set_title`, no `append_row`, no damage: a backend that had per-field methods could
//!   be driven into a picture no [`ChromeState`] describes, and then the state would stop
//!   being the truth.  A repaint is "here is the state", which is what makes the diff
//!   rule of [`Chrome`](crate::Chrome) meaningful.
//! - [`ChromeBackend::present`] takes nothing and returns nothing to decide.  GTK needs
//!   it (the toolkit paints on its own frame clock; there is no synchronous flush to
//!   call), and a backend that needed no such step simply does nothing.  README.org,
//!   Section 3.3's rule for view backends holds here too: a present is not where a caller
//!   is asked for permission.
//! - [`ChromeBackend::capabilities`] and [`ChromeBackend::name`] are what a report, a log
//!   line and a test use to say *which* backend is drawing and what it can do
//!   (invariant 6).
//!
//! There is no input method on this trait, and that is deliberate.  Chrome input is
//! routed by the host's input router through the core's compiled keymap (Section 5.4,
//! M1-03); the only piece of chrome input grammar M0 owes is the `C-x C-c` recogniser,
//! which lives in [`chord`](crate::chord) as a pure function so that it can be tested
//! without a backend, a window or a display.
//!
//! # `Box<dyn ChromeBackend>` is the host's type
//!
//! The blanket implementation below is what lets the host write `BoxedChrome` once and
//! keep the same code when a test swaps the GTK backend for the headless one -- M0-08's
//! second acceptance criterion.  It also means `Chrome<Box<dyn ChromeBackend>>` and
//! `Chrome<HeadlessChrome>` run the identical repaint logic, because that logic lives in
//! `Chrome`, not in the backend.

use std::fmt;

use crate::capabilities::ChromeCapabilities;
use crate::state::ChromeState;

/// Why a chrome backend could not do what it was asked.
///
/// Two variants, both named: "the toolkit is not available here" is the state this tree
/// is developed in (no display, so no GTK window) and "the window is gone" is the state a
/// restart path meets.  Neither is a panic and neither is a silent no-op -- README.org,
/// Section 9 asks for a clear error, and Section 3.5's rule for platform services ("a
/// missing service is a runtime error with a reason") is the same rule here.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChromeError {
    /// The toolkit could not be initialised, so there is nothing to draw into.
    ///
    /// The reason is the toolkit's own message, carried verbatim: on a machine with no
    /// display it is GTK saying so, and a caller that replaced it with "chrome failed"
    /// would have thrown away the only sentence that explains the failure.
    ToolkitUnavailable {
        /// What the toolkit said, in its own words.
        reason: String,
    },
    /// The backend's window or surface is gone, so the state cannot be shown.
    WindowClosed,
}

impl fmt::Display for ChromeError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ToolkitUnavailable { reason } => {
                write!(
                    formatter,
                    "the chrome toolkit could not be initialised, so there is nothing to \
                     draw into: {reason}"
                )
            }
            Self::WindowClosed => formatter.write_str(
                "the chrome window is gone, so there is nothing left to draw into; \
                 the host has to create a backend again",
            ),
        }
    }
}

impl std::error::Error for ChromeError {}

impl ChromeError {
    /// A toolkit that would not initialise, from the toolkit's own message.
    ///
    /// It exists so that a backend does not hand-build the variant and lose the sentence
    /// the toolkit gave it.
    #[must_use]
    pub fn toolkit_unavailable(reason: impl Into<String>) -> Self {
        Self::ToolkitUnavailable {
            reason: reason.into(),
        }
    }
}

/// What a chrome backend is: a `render`, a `present`, and the two answers about itself.
///
/// The trait is object-safe, so the host holds a boxed backend; it takes no callback and
/// returns no instruction, so nothing on this path can reach a core, an interpreter or a
/// command (invariant 2).  A backend draws *chrome*: the spans it is given, and nothing
/// else (README.org, Section 5.1).
pub trait ChromeBackend {
    /// The backend's name as a report and a log line print it: `"native"`,
    /// `"headless"`, and later `"page"`.
    ///
    /// It is `&'static str` and not a `String` because a backend's name is decided when
    /// it is written, and a name allocated per call would be a name a caller could
    /// compare against a value it just made up.
    fn name(&self) -> &'static str;

    /// What this backend can do, for a caller to report before it relies on anything.
    fn capabilities(&self) -> ChromeCapabilities;

    /// Draw `state`.
    ///
    /// It is called with the whole state, and a backend must draw *only* what the state
    /// says.  The GTK backend's implementation is infallible today (setting a label's
    /// text cannot fail), and it still returns a [`Result`] because the contract is the
    /// contract for every backend: the `page` backend's render crosses a typed bridge to
    /// an engine page (M1+, README.org, Section 3.4) and can fail, and a trait whose
    /// failure channel appears later would have to change every caller.
    fn render(&mut self, state: &ChromeState) -> Result<(), ChromeError>;

    /// Hand what was rendered to the display.
    ///
    /// A backend with nothing to flush does nothing, which is what the headless backend
    /// does; GTK asks the window for a redraw and, the first time, shows it.  It takes no
    /// argument because the state was given to [`ChromeBackend::render`] and a backend
    /// that needed it twice would have to keep a second copy of it.
    fn present(&mut self) -> Result<(), ChromeError>;
}

impl<T: ChromeBackend + ?Sized> ChromeBackend for Box<T> {
    fn name(&self) -> &'static str {
        (**self).name()
    }

    fn capabilities(&self) -> ChromeCapabilities {
        (**self).capabilities()
    }

    fn render(&mut self, state: &ChromeState) -> Result<(), ChromeError> {
        (**self).render(state)
    }

    fn present(&mut self) -> Result<(), ChromeError> {
        (**self).present()
    }
}
