// anansi-engine-webkit -- WebKitGTK 6.0 behind the engine contract.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The second engine: WebKit through WebKitGTK 6.0, behind the same contract
//! Chromium implements (README.md, the engine capability matrix; task M9-01/M9-02).
//!
//! This crate is the engine half of a view for WebKit: it implements
//! [`anansi_view::Engine`] by driving WebKitGTK's `WebKitWebView` and nothing else --
//! no browser policy, no keymap, no mode and no Lisp (invariants 2, 3, 4).  The host
//! sees the same trait, the same events and the same frames it sees from Chromium,
//! and the core is unchanged.
//!
//! # A feature, not a build requirement
//!
//! WebKitGTK 6.0 is a system library with development files, and not every machine
//! has them; the bindings are optional and the adapter is built with
//! `--features webkit-runtime` (ADR-064), exactly as Chromium's CEF bindings are
//! built with `cef-runtime`.  Without the feature this crate still compiles, and
//! answers [`UNAVAILABLE_REASON`] and the capability table an audit can print;
//! `maak ci` needs neither WebKit nor a display.
//!
//! # The spike's answer (ADR-064)
//!
//! *One GTK view per engine view, on the thread that called [`bootstrap`].*  GTK 4
//! and WebKitGTK require the default GLib main context on the thread that
//! initialised them, so the host runs a current-thread runtime and pumps the context
//! from its frame clock and its engine calls -- the same shape as CEF's external
//! message pump (ADR-042), with GLib instead of CEF's loop.
//!
//! *The surface has to exist.*  An unmapped GTK window loads and evaluates a page,
//! but `webkit_web_view_get_snapshot` fails on it; each view therefore lives in a
//! fixed-size, undecorated, minimised window, and the snapshot is what reaches the
//! window process through the page surface (ADR-044).  The sandbox is on: nothing
//! here sets `WEBKIT_DISABLE_SANDBOX`, and WebKit's own bubblewrap sandbox is the
//! one that runs.

#![deny(missing_docs)]

/// Why this build cannot drive WebKit, in the words a user reads.
pub const UNAVAILABLE_REASON: &str = "the WebKit adapter is not compiled into this build: WebKitGTK 6.0 is a system library and \
     the adapter needs `--features webkit-runtime` plus the webkitgtk-6.0 development files \
     on pkg-config's path (ADR-064)";

/// The page the probe loads: a `data:` URL, so no network is needed.
pub const EXAMPLE_URL: &str =
    "data:text/html,<title>anansi webkit</title><h1 id=heading>anansi</h1><input id=field>";

/// What the probe evaluates.
pub const EXAMPLE_SCRIPT: &str = "document.getElementById('heading').textContent";

/// What [`EXAMPLE_SCRIPT`] answers on [`EXAMPLE_URL`].
pub const EXAMPLE_ANSWER: &str = "anansi";

/// The text the probe searches for, and the number of matches that page has.
///
/// The body holds the word once, in its heading.  The `<title>` holds it too, and the
/// count is still one: an engine's find searches the *rendered* text, and a document's
/// title is not rendered (M2-04).
pub const EXAMPLE_FIND_QUERY: &str = "anansi";

/// How many matches [`EXAMPLE_FIND_QUERY`] has in [`EXAMPLE_URL`].
pub const EXAMPLE_FIND_MATCHES: u32 = 1;

#[cfg(feature = "webkit-runtime")]
pub mod a11y;
pub mod capabilities;
// Without `webkit-runtime` the adapter is not compiled, so the pointer scripts are
// exercised by their own tests and nothing else in this build calls them.
#[cfg_attr(not(feature = "webkit-runtime"), allow(dead_code))]
mod input;

#[cfg(feature = "webkit-runtime")]
mod ime;

#[cfg(feature = "webkit-runtime")]
mod webkit_engine;

#[cfg(feature = "webkit-runtime")]
pub use webkit_engine::{NAME, WebKitEngine, bootstrap, filter_store_directory};

/// WebKit, as a build without the `webkit-runtime` feature knows it.
///
/// It exists so that a caller can name the absence without a conditional of its own,
/// and every way of using it refuses with [`UNAVAILABLE_REASON`].
#[cfg(not(feature = "webkit-runtime"))]
#[derive(Debug, Default)]
pub struct WebKitEngine;

#[cfg(not(feature = "webkit-runtime"))]
impl WebKitEngine {
    /// Report that this build has no WebKit, with the reason.
    ///
    /// # Errors
    ///
    /// Always: [`UNAVAILABLE_REASON`].
    pub fn new() -> Result<Self, &'static str> {
        Err(UNAVAILABLE_REASON)
    }

    /// Whether this build can drive WebKit.
    #[must_use]
    pub const fn available() -> bool {
        false
    }
}

/// Why this build cannot drive WebKit, or `None` when it can.
#[must_use]
pub const fn unavailable_reason() -> Option<&'static str> {
    if cfg!(feature = "webkit-runtime") {
        None
    } else {
        Some(UNAVAILABLE_REASON)
    }
}

/// The WebKitGTK version the linked library reports, when this build links it.
///
/// The version is asked of WebKitGTK itself (`webkit_get_major_version` and its two
/// companions), not read from a pin or from a `.pc` file: `--doctor` should answer
/// what the machine that will render the page actually holds (the same rule M6-03
/// set for CEF's distribution).  A build without the adapter links no WebKitGTK and
/// answers `None`.
#[must_use]
pub fn version() -> Option<String> {
    #[cfg(feature = "webkit-runtime")]
    {
        Some(format!(
            "{}.{}.{}",
            webkit6::functions::major_version(),
            webkit6::functions::minor_version(),
            webkit6::functions::micro_version()
        ))
    }
    #[cfg(not(feature = "webkit-runtime"))]
    {
        None
    }
}

#[cfg(not(feature = "webkit-runtime"))]
/// The engine's name, as `--doctor` and the protocol spell it.
pub const NAME: &str = "webkit";

#[cfg(not(feature = "webkit-runtime"))]
/// Report that this build has no WebKit, in the words a user reads.
///
/// # Errors
///
/// Always: [`UNAVAILABLE_REASON`].
pub fn bootstrap() -> Result<(), String> {
    Err(UNAVAILABLE_REASON.to_owned())
}
