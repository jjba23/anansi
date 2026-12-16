// anansi-engine-mock -- the scripted engine test double.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What the double was asked to do, in the order it was asked.
//!
//! A test double's second job after replaying its script is to *testify*: a harness that
//! sends six input events through a view backend and asserts the engine saw them has to
//! be able to read the engine's own account, not the backend's.  So every call the double
//! receives is recorded here -- commands, rectangles, focus changes, finds and input -- and
//! the record is ordered, because "the key reached the engine" and "the key reached the
//! engine after the focus change" are different claims.
//!
//! The record is a log of *calls into the engine*, never of anything the engine produced:
//! events the double queued for the host are asserted through
//! [`Engine::drain_events`](anansi_view::Engine::drain_events), which is the path the
//! real engine's events take, and asserting a separate copy would prove nothing about
//! that path.

use anansi_view::{
    ImeEvent, KeyEvent, PointerEvent, ProxyConfig, Rect, Scale, ScrollEvent, StorageReport, ViewId,
    WheelEvent,
};

/// One input event the double received.
///
/// One variant per engine input method, carrying the event itself, so a test can compare
/// what it sent with what arrived instead of comparing counts.
#[derive(Clone, Debug, PartialEq)]
pub enum Input {
    /// A pointer event.
    Pointer(PointerEvent),
    /// A wheel event.
    Wheel(WheelEvent),
    /// A key event.
    Key(KeyEvent),
    /// Committed text.
    Text(String),
    /// An input method event.
    Ime(ImeEvent),
    /// A scroll gesture.
    Scroll(ScrollEvent),
}

impl Input {
    /// The engine method this input arrived through, as its name.
    ///
    /// It is what a failure message says ("the key input reached the engine, the text
    /// one did not"), and it is the same vocabulary as
    /// [`ViewBackend`](anansi_view::ViewBackend)'s methods.
    #[must_use]
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Pointer(_) => "pointer",
            Self::Wheel(_) => "wheel",
            Self::Key(_) => "key",
            Self::Text(_) => "text",
            Self::Ime(_) => "ime",
            Self::Scroll(_) => "scroll",
        }
    }
}

/// One call the double received.
#[derive(Clone, Debug, PartialEq)]
pub enum Received {
    /// The engine was attached to a view.
    Attached {
        /// The view.
        view: ViewId,
        /// The rectangle it was given.
        rect: Rect,
        /// The scale it was given.
        scale: Scale,
    },
    /// The engine's side of a view was destroyed.
    Detached {
        /// The view.
        view: ViewId,
    },
    /// The engine was told the view's rectangle or scale.
    RectChanged {
        /// The view.
        view: ViewId,
        /// The new rectangle.
        rect: Rect,
        /// The new scale.
        scale: Scale,
    },
    /// The engine was told whether the view has focus.
    Focused {
        /// The view.
        view: ViewId,
        /// Whether it has focus.
        focused: bool,
    },
    /// The engine was asked to load a URL.
    Navigated {
        /// The view.
        view: ViewId,
        /// The URL, verbatim.
        url: String,
    },
    /// The engine was asked to reload the page it is showing.
    Reloaded {
        /// The view.
        view: ViewId,
    },
    /// The engine was asked to stop its load.
    Stopped {
        /// The view.
        view: ViewId,
    },
    /// The engine was asked to zoom the page.
    Zoomed {
        /// The view.
        view: ViewId,
        /// The zoom factor, where `1.0` is the page's own size.
        factor: f64,
    },
    /// The engine was asked to reach the network through a proxy for this view.
    Proxied {
        /// The view.
        view: ViewId,
        /// The route it was given.
        proxy: ProxyConfig,
    },
    /// The engine was asked to clear one origin's site data for this view.
    ClearedStorage {
        /// The view.
        view: ViewId,
        /// The origin whose data was cleared.
        origin: String,
        /// What the clear removed.
        cleared: StorageReport,
    },
    /// The engine was told the core's answer to a page's permission request.
    PermissionApplied {
        /// The view whose page asked.
        view: ViewId,
        /// The canonical origin that asked.
        origin: String,
        /// The permission kind the request named.
        kind: String,
        /// Whether the page may use it.
        allow: bool,
    },
    /// The engine was asked to evaluate a script.
    Evaluated {
        /// The view.
        view: ViewId,
        /// The script, verbatim.
        script: String,
    },
    /// The engine was given the scripts a view's documents run before they start.
    PreloadScripts {
        /// The view.
        view: ViewId,
        /// The scripts, in the order the host installed them.
        scripts: Vec<String>,
    },
    /// The engine was asked to search the view's page.
    ///
    /// The query is recorded verbatim, including the empty query that stops a find, and
    /// the two flags with it: "the find reached the engine, forward, case-sensitively" is
    /// a different claim from "something asked it to search" (M2-04).
    Found {
        /// The view.
        view: ViewId,
        /// The text to search for, exactly as the request spelled it.
        query: String,
        /// Whether the search runs forward from the current match.
        forward: bool,
        /// Whether the search distinguishes upper and lower case.
        match_case: bool,
    },
    /// An input event arrived.
    Input {
        /// The view.
        view: ViewId,
        /// The event.
        input: Input,
    },
}

impl Received {
    /// The view this call was about.
    #[must_use]
    pub const fn view(&self) -> ViewId {
        match self {
            Self::Attached { view, .. }
            | Self::Detached { view }
            | Self::RectChanged { view, .. }
            | Self::Focused { view, .. }
            | Self::Navigated { view, .. }
            | Self::Reloaded { view }
            | Self::Stopped { view }
            | Self::Zoomed { view, .. }
            | Self::Proxied { view, .. }
            | Self::ClearedStorage { view, .. }
            | Self::PermissionApplied { view, .. }
            | Self::Evaluated { view, .. }
            | Self::PreloadScripts { view, .. }
            | Self::Found { view, .. }
            | Self::Input { view, .. } => *view,
        }
    }
}

/// The log of what the double was asked to do.
///
/// It is a snapshot, taken by [`MockEngine::record`](crate::MockEngine::record): a handle
/// that stayed live would let a test read a half-written log while a backend was in the
/// middle of a call, and no test wants that.  Taking a snapshot after each step is one
/// `clone` of a short vector.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Record {
    entries: Vec<Received>,
}

impl Record {
    /// The whole log, in order.
    #[must_use]
    pub fn entries(&self) -> &[Received] {
        &self.entries
    }

    /// A snapshot from a list of entries, which is the crate's own way in.
    #[must_use]
    pub(crate) fn from_entries(entries: Vec<Received>) -> Self {
        Self { entries }
    }

    /// Only the input events, in order.
    ///
    /// The filter exists because the input path is what invariants 2 and 3 are about and
    /// what a harness asserts most often: "these six events arrived, in this order, and
    /// nothing else did".
    pub fn inputs(&self) -> impl Iterator<Item = &Input> {
        self.entries.iter().filter_map(|entry| match entry {
            Received::Input { input, .. } => Some(input),
            Received::Attached { .. }
            | Received::Detached { .. }
            | Received::RectChanged { .. }
            | Received::Focused { .. }
            | Received::Navigated { .. }
            | Received::Reloaded { .. }
            | Received::Stopped { .. }
            | Received::Zoomed { .. }
            | Received::Proxied { .. }
            | Received::ClearedStorage { .. }
            | Received::PermissionApplied { .. }
            | Received::Evaluated { .. }
            | Received::PreloadScripts { .. }
            | Received::Found { .. } => None,
        })
    }

    /// How many calls the double received.
    #[must_use]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Whether the double received no calls at all.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}
