// navigisto-host -- the platform side of navigisto: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host of navigisto.
//!
//! The host owns the platform, and only the platform: the window, the view
//! backends that attach an engine to it, the input router with the compiled key
//! map it executes, the supervisor that launches, probes and restarts engines,
//! the IPC server the core speaks to, and the SQLite index derived from the
//! trees the core sends down (README.org, Section 5.1).  Each of those is a
//! crate of its own under `host/crates/`; this crate is the process that holds
//! them together and is the peer the core is pointed at.
//!
//! Browser policy is not here.  Buffers, windows, frames, tabs, workspaces, the
//! visit and bookmark trees, and every command that reads or writes them belong
//! to the Guile core, which is a *separate process* the host launches and
//! supervises (README.org, Section 3.2); the two speak over the socket that
//! `protocol/` describes.  The host also never parses HTML: the engine fetches
//! and renders the document, and a host that understood one would be a second
//! browser inside the browser.  Both rules come from invariant 4 in README.org,
//! Section 2 -- one writer per state, and neither side writes the other's.
//!
//! Nothing in this crate runs per frame.  A keystroke the key map does not
//! bind, a pointer move, a wheel tick, a text or IME event and the page's own
//! scrolling travel from the view backend to the engine without passing
//! through here, and no path in this crate calls Guile to draw, route or scroll
//! (invariant 2).  That is the whole reason the core is allowed to be
//! interpreted: a command is human-scale, a frame is not.
//!
//! At M0-01 this crate is a skeleton.  It builds, it knows the name it answers
//! to and the version it was built as, and it deliberately has no module for
//! IPC, input, engines, views, chrome or store: each of those arrives with its
//! own milestone task (README.org, Section 11) and brings the interface the
//! design settled on.  An empty module written now would be an API invented
//! before the thing that needs it.

#![deny(unsafe_op_in_unsafe_fn)]

/// The name this side of the browser answers to.
///
/// It names the process in a listing and the peer in the protocol handshake, so
/// it stays a plain lowercase token: no path, no space, nothing that a socket
/// name or a log line would have to quote.
pub const NAME: &str = "navigisto-host";

/// The version this host was built as.
///
/// The package inherits the workspace version, so the number is written once,
/// in the root `Cargo.toml`, and this reads it at compile time.  `--version`
/// will report it once the CLI exists (M0-09) and the protocol handshake will
/// send it, which is why it is public before either of those does.
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}
