// anansi-engine-servo -- Servo behind the engine contract, experimental (M12).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The experimental engine: Servo through `libservo`, behind the same contract
//! Chromium and WebKit implement (README.md, the engine portfolio; issue #21, M12).
//!
//! This crate is the engine half of a view for Servo: it implements
//! [`anansi_view::Engine`] by driving one `libservo` `WebView` per view on a
//! software rendering surface and nothing else -- no browser policy, no keymap, no
//! mode and no Lisp (invariants 2, 3, 4).  The host sees the same trait, the same
//! events and the same frames it sees from Chromium and WebKit, and the core is
//! unchanged.
//!
//! # Experimental, opt-in and never a gate
//!
//! Servo occupies the experimental open-engine slot of the engine portfolio
//! (README.md, the engine portfolio; ADR-082).  `libservo`'s embedding API is unstable,
//! so the version is pinned exactly and the feature that compiles it --
//! `servo-runtime` -- is off by default.  Without it this crate still compiles
//! and answers [`UNAVAILABLE_REASON`] and its capability audit; `maak ci` links
//! no Servo code at all, and no release gate depends on this adapter.
//!
//! # The shape
//!
//! *Offscreen, software-rendered.*  Each view gets a `SoftwareRenderingContext`
//! at the view's device size and a `WebView` built on it; a frame is painted into
//! that context and read back as premultiplied BGRA, exactly as the other
//! off-screen adapters hand pixels to the host (ADR-044).  There is no window and
//! no GPU requirement.
//!
//! *One thread.*  `libservo` is built on `Rc`, so the `Servo` instance, every
//! `WebView` and every call into them run on the thread that created them.  The
//! host runs a current-thread runtime when the session's engine is Servo, the
//! same shape CEF's and WebKitGTK's own threads get (ADR-042, ADR-064).
//!
//! *What it honestly does not do.*  `libservo` 0.9 has no native find, no
//! stop-loading call and no print-to-PDF path, and this adapter builds without
//! its devtools, media, permission, proxy or storage delegates.  Every gap is a
//! named refusal in [`capabilities`] and in the engine capability matrix audit, never a
//! silent no-op.

#![deny(missing_docs)]

/// The engine's name, as `--doctor`, `--engines` and the protocol spell it.
pub const NAME: &str = "servo";

/// Why this build cannot drive Servo, in the words a user reads.
pub const UNAVAILABLE_REASON: &str = "the Servo adapter is not compiled into this build: the experimental libservo \
     adapter needs `--features servo-runtime` (or `--features servo` on anansi-host) \
     and is never a release gate (ADR-082)";

/// The `libservo` release this adapter is pinned to.
///
/// The version is the pin and not a runtime probe: `libservo` has no version
/// call, and the pin is what the adapter is built against (ADR-082).  `--doctor`
/// reports it beside the engine.
pub const SERVO_VERSION: &str = "0.9.0";

/// The page the probe loads: a `data:` URL, so no network is needed.
pub const EXAMPLE_URL: &str =
    "data:text/html,<title>anansi servo</title><h1 id=heading>anansi</h1><input id=field>";

/// What the probe evaluates.
pub const EXAMPLE_SCRIPT: &str = "document.getElementById('heading').textContent";

/// What [`EXAMPLE_SCRIPT`] answers on [`EXAMPLE_URL`].
pub const EXAMPLE_ANSWER: &str = "anansi";

pub mod capabilities;

// Without `servo-runtime` the adapter is not compiled, so the pointer arithmetic is
// exercised by its own tests and nothing else in this build calls it.
#[cfg_attr(not(feature = "servo-runtime"), allow(dead_code))]
mod input;

#[cfg(feature = "servo-runtime")]
mod servo_engine;

#[cfg(feature = "servo-runtime")]
pub use servo_engine::{ServoEngine, bootstrap};

/// Servo, as a build without the `servo-runtime` feature knows it.
///
/// It exists so that a caller can name the absence without a conditional of its
/// own, and every way of using it refuses with [`UNAVAILABLE_REASON`].
#[cfg(not(feature = "servo-runtime"))]
#[derive(Debug, Default)]
pub struct ServoEngine;

#[cfg(not(feature = "servo-runtime"))]
impl ServoEngine {
    /// Report that this build has no Servo, with the reason.
    ///
    /// # Errors
    ///
    /// Always: [`UNAVAILABLE_REASON`].
    pub fn new() -> Result<Self, &'static str> {
        Err(UNAVAILABLE_REASON)
    }

    /// Whether this build can drive Servo.
    #[must_use]
    pub const fn available() -> bool {
        false
    }
}

/// Why this build cannot drive Servo, or `None` when it can.
#[must_use]
pub const fn unavailable_reason() -> Option<&'static str> {
    if cfg!(feature = "servo-runtime") {
        None
    } else {
        Some(UNAVAILABLE_REASON)
    }
}

/// The `libservo` version this build is pinned to, when the adapter is compiled in.
///
/// It is the pin [`SERVO_VERSION`], not a runtime probe: the library has no
/// version call of its own, and the answer is what the adapter was built against.
#[must_use]
pub fn version() -> Option<String> {
    #[cfg(feature = "servo-runtime")]
    {
        Some(SERVO_VERSION.to_owned())
    }
    #[cfg(not(feature = "servo-runtime"))]
    {
        None
    }
}

/// Report that this build has no Servo, or set the process up to drive it.
///
/// With `servo-runtime` this installs the process's `rustls` crypto provider --
/// `libservo`'s network stack asks for it when it loads an `https:` page -- and
/// answers `Ok`.  It must be called on the thread that will serve, before the
/// first engine call, as the other adapters' bootstrap is.
///
/// # Errors
///
/// Without `servo-runtime`: [`UNAVAILABLE_REASON`].
#[cfg(not(feature = "servo-runtime"))]
pub fn bootstrap() -> Result<(), String> {
    Err(UNAVAILABLE_REASON.to_owned())
}
