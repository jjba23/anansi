// anansi-engine-chromium-cef -- Chromium through CEF, behind the engine contract.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The required engine (README.md, the engine portfolio; task M0-06).
//!
//! This crate is the engine half of a view for Chromium: it implements
//! [`anansi_view::Engine`] by driving CEF and nothing else.  No browser policy,
//! no keymap, no mode and no Lisp (invariants 2, 3, 4): a keystroke handed to
//! [`ChromiumEngine::key`] goes to the page, and what comes back are the three
//! `view.*` events of `protocol/schema.json`.
//!
//! # A feature, not a dependency
//!
//! CEF is a pinned runtime, not a library every machine has, so the bindings are
//! optional and the adapter is built with `--features cef-runtime` (ADR-041).
//! Without the feature this crate is [`Unavailable`] and says why; `maak ci` stays
//! offline.
//!
//! # The three facts a caller has to know
//!
//! *One thread runs CEF.*  The message loop is pumped on the thread that called
//! [`bootstrap`], and every call into a browser host must be made there.  The
//! adapter uses an external message pump, so a caller waits by pumping rather than
//! by blocking CEF's own loop.
//!
//! *The API version is declared first.*  CEF refuses every app struct until the
//! client calls `cef_api_hash` with the version it was built against; until then
//! `cef_api_version()` answers `-1` and CEF aborts with "called with invalid
//! version -1" (ADR-041).
//!
//! *The profile is not CEF's default.*  A windowless browser writes a profile, and
//! `$HOME/.config/cef_user_data` is neither this browser's data directory nor its
//! to fill: the cache path comes from `ANANSI_CACHE_DIR` (the host's data
//! directory), and a run without one writes under the system temporary directory.

#![deny(missing_docs)]

/// Why this build cannot drive Chromium, in the words a user reads.
pub const UNAVAILABLE_REASON: &str = "the Chromium adapter is not compiled into this build: CEF is a pinned runtime and the \
     adapter needs `--features cef-runtime` plus ANANSI_CEF naming the cache root the \
     bindings find their distribution in (ADR-041)";

/// The page the probe loads: a `data:` URL, so no network is needed.
pub const EXAMPLE_URL: &str =
    "data:text/html,<title>anansi</title><h1 id=heading>anansi</h1><input id=field>";

/// What the probe evaluates.
pub const EXAMPLE_SCRIPT: &str = "document.getElementById('heading').textContent";

/// What [`EXAMPLE_SCRIPT`] answers on [`EXAMPLE_URL`].
pub const EXAMPLE_ANSWER: &str = "anansi";

/// The text the probe searches for, and the number of matches that page has.
///
/// The body holds the word once, in its heading.  The `<title>` holds it too, and the
/// count is still one: an engine's find searches the *rendered* text, and a document's
/// title is not rendered, which is why a find's count is the engine's answer and not a
/// count of characters in a string (M2-04).
pub const EXAMPLE_FIND_QUERY: &str = "anansi";

/// How many matches [`EXAMPLE_FIND_QUERY`] has in [`EXAMPLE_URL`].
pub const EXAMPLE_FIND_MATCHES: u32 = 1;

mod bitmap;
// Without `cef-runtime` the adapter is not compiled, so the pointer arithmetic is
// exercised by its own tests and nothing else in this build calls it.
#[cfg_attr(not(feature = "cef-runtime"), allow(dead_code))]
mod pointer;

pub use bitmap::{Bitmap, BitmapError};

pub mod capabilities;
pub mod distribution;

#[cfg(feature = "cef-runtime")]
mod cef_engine;

#[cfg(feature = "cef-runtime")]
pub use cef_engine::{ChromiumEngine, NAME, bootstrap};

/// Chromium, as a build without the `cef-runtime` feature knows it.
///
/// It exists so that a caller can name the absence without a conditional of its
/// own, and every way of using it refuses with [`UNAVAILABLE_REASON`].
#[cfg(not(feature = "cef-runtime"))]
#[derive(Debug, Default)]
pub struct ChromiumEngine;

#[cfg(not(feature = "cef-runtime"))]
impl ChromiumEngine {
    /// Report that this build has no Chromium, with the reason.
    ///
    /// # Errors
    ///
    /// Always: [`UNAVAILABLE_REASON`].
    pub fn new() -> Result<Self, &'static str> {
        Err(UNAVAILABLE_REASON)
    }

    /// Whether this build can drive Chromium.
    #[must_use]
    pub const fn available() -> bool {
        false
    }
}

/// Why this build cannot drive Chromium, or `None` when it can.
#[must_use]
pub const fn unavailable_reason() -> Option<&'static str> {
    if cfg!(feature = "cef-runtime") {
        None
    } else {
        Some(UNAVAILABLE_REASON)
    }
}
