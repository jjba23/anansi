// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Repaint on change, and only on change (README.md, the chrome state; task M0-08).
//!
//! M0-08's first acceptance criterion is *"it repaints only on state change (counter in
//! the test)"*.  A counter in a test only means something if the thing it counts is the
//! only way to reach the backend, so this module is the whole repaint path: [`Chrome`]
//! owns the backend, keeps the last state it rendered, and calls
//! [`ChromeBackend::render`] and [`ChromeBackend::present`] only when the new state
//! differs from that one.
//!
//! # Why a comparison and not a dirty flag
//!
//! A dirty flag is a second writer: whoever sets it decides whether two states that
//! differ by nothing still cost a frame, and whoever forgets to set it loses a frame
//! nobody can find.  Invariant 10 calls the chrome state *"a diff, not a draw list"*, and
//! the diff needs the previous value and a total equality -- both of which
//! [`ChromeState`] already has.  So "did anything change?" is `new != old`, the answer
//! cannot be wrong, and no caller has to remember anything.
//!
//! # What the counter is, and what it is not
//!
//! [`Chrome::render_count`] counts calls that reached the backend, and
//! [`Chrome::repainted`] is whether the *last* [`Chrome::update`] reached it.  They are
//! the milestone's evidence, not a performance metric: the budget in README.md, the budgets ("chrome update, prompt at 10k items, p95 <= 16 ms") is measured by the benchmark
//! M0-10 adds, and these numbers say nothing about how long a render took.
//!
//! # The first update always draws
//!
//! A backend that was never rendered has no frame, so the first [`Chrome::update`] draws
//! and every later one is compared against what it drew.  That is why the "last state" is
//! an `Option<ChromeState>` and not a `ChromeState` with a plausible default: a default
//! would be a guess that occasionally matches a real state and silently leaves the window
//! empty.
//!
//! # A render that fails is not a repaint
//!
//! If the backend refuses, the state is *not* recorded as drawn and the counter does not
//! move, so the next [`Chrome::update`] with the same state tries again.  Recording a
//! failed render would make the diff claim a picture that was never shown.

use crate::backend::{ChromeBackend, ChromeError};
use crate::state::ChromeState;

/// The host's chrome: a backend, the state it last drew, and what happened.
///
/// The backend is a type parameter and not a `Box<dyn ChromeBackend>` so that a test can
/// read the double's own record ([`HeadlessChrome::rendered`](crate::HeadlessChrome::rendered))
/// without a downcast.  [`BoxedChrome`] is the same type with the backend erased, which
/// is what the host holds.
#[derive(Clone, Debug)]
pub struct Chrome<B: ChromeBackend> {
    backend: B,
    last: Option<ChromeState>,
    renders: u64,
    repainted: bool,
}

/// The chrome with its backend erased, which is what the host holds.
///
/// README.md, the chrome state gives the chrome three backends for one state, and the host
/// must not know which it has any more than it knows which view backend it has (the display backends).  A test uses this type with [`HeadlessChrome`](crate::HeadlessChrome) inside it
/// and the host uses it with [`NativeChrome`](crate::NativeChrome), and the repaint rule
/// in between is the same code.
pub type BoxedChrome = Chrome<Box<dyn ChromeBackend>>;

impl<B: ChromeBackend> Chrome<B> {
    /// A chrome that draws through `backend` and has drawn nothing yet.
    #[must_use]
    pub fn new(backend: B) -> Self {
        Self {
            backend,
            last: None,
            renders: 0,
            repainted: false,
        }
    }

    /// Show `state`, and answer whether the backend was called.
    ///
    /// It is `true` when the state differs from the last one rendered (or when nothing has
    /// been rendered yet), and `false` when it is the same, in which case the backend is
    /// not touched at all.  The [`Result`] is the backend's failure passed through
    /// unchanged: this layer adds no error of its own, because it adds no failure of its
    /// own.
    ///
    /// # Errors
    ///
    /// Whatever the backend returns from
    /// [`render`](ChromeBackend::render) or [`present`](ChromeBackend::present).  The
    /// state is then not recorded, so the same call can be retried.
    pub fn update(&mut self, state: ChromeState) -> Result<bool, ChromeError> {
        if self.last.as_ref() == Some(&state) {
            // The milestone's property: an unchanged state costs nothing.
            self.repainted = false;
            return Ok(false);
        }
        self.backend.render(&state)?;
        self.backend.present()?;
        self.last = Some(state);
        self.renders += 1;
        self.repainted = true;
        Ok(true)
    }

    /// Whether the last [`Chrome::update`] reached the backend.
    #[must_use]
    pub fn repainted(&self) -> bool {
        self.repainted
    }

    /// How many updates reached the backend, counting the first one.
    #[must_use]
    pub fn render_count(&self) -> u64 {
        self.renders
    }

    /// The state the backend was last rendered with, or `None` before the first draw.
    #[must_use]
    pub fn rendered_state(&self) -> Option<&ChromeState> {
        self.last.as_ref()
    }

    /// The backend, for a test that wants its own record or a host that wants a
    /// capability report.
    #[must_use]
    pub fn backend(&self) -> &B {
        &self.backend
    }

    /// The backend, mutably: for a caller that has to hand it to a toolkit or take it out.
    pub fn backend_mut(&mut self) -> &mut B {
        &mut self.backend
    }

    /// Take the backend back out, dropping the chrome that wrapped it.
    #[must_use]
    pub fn into_backend(self) -> B {
        self.backend
    }
}

impl Chrome<Box<dyn ChromeBackend>> {
    /// A chrome with `backend` erased into a trait object.
    ///
    /// It is the host's constructor and the reason a test can prove the substitution
    /// M0-08 asks for: the host names this function, and a test hands it a
    /// [`HeadlessChrome`](crate::HeadlessChrome) where the host hands it a
    /// [`NativeChrome`](crate::NativeChrome).
    #[must_use]
    pub fn erased(backend: impl ChromeBackend + 'static) -> Self {
        Self::new(Box::new(backend))
    }
}
