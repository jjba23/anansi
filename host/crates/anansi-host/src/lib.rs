// anansi-host -- the platform side of anansi: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host of anansi.
//!
//! The host owns the platform, and only the platform: the window, the view
//! backends that attach an engine to it, the input router with the compiled key
//! map it executes, the supervisor that launches, probes and restarts engines,
//! the IPC server the core speaks to, and the SQLite index derived from the
//! trees the core sends down (README.md, the modules).  Each of those is a
//! crate of its own under `host/crates/`; this crate is the process that holds
//! them together and is the peer the core is pointed at.
//!
//! Browser policy is not here.  Buffers, windows, frames, tabs, workspaces, the
//! visit and bookmark trees, and every command that reads or writes them belong
//! to the Guile core, which is a *separate process* the host launches and
//! supervises (README.md, the processes); the two speak over the socket that
//! `protocol/` describes.  The host also never parses HTML: the engine fetches
//! and renders the document, and a host that understood one would be a second
//! browser inside the browser.  Both rules come from invariant 4 in README.md,
//! The invariants -- one writer per state, and neither side writes the other's.
//!
//! Nothing in this crate runs per frame.  A keystroke the key map does not
//! bind, a pointer move, a wheel tick, a text or IME event and the page's own
//! scrolling travel from the view backend to the engine without passing
//! through here, and no path in this crate calls Guile to draw, route or scroll
//! (invariant 2).  That is the whole reason the core is allowed to be
//! interpreted: a command is human-scale, a frame is not.
//!
//! # What is here
//!
//! - [`cef`] is the CEF pin, the discovered distribution and the refusal that
//!   stops a session before an old library is loaded (M6-03, ADR-058).
//! - [`serve`] is the `anansi-host` program's IPC server: bind the socket the
//!   launcher named, take one core connection, answer the method table, apply
//!   the core's events, and print the two lines the launcher and the integration
//!   tests observe the session through.
//! - [`launcher`] is the `anansi` program: a runtime directory, a fresh
//!   token, the host started with it, the core started after it, and a
//!   supervision loop that stops both children on SIGINT or SIGTERM and removes
//!   the socket on the way out.
//! - [`browser`] is the view table and engine control plane, and the crate's
//!   window, chrome, input and view-backend modules are the M1 platform work
//!   those methods drive.
//! - [`find`] is the content-script half of a find: the one script and the one
//!   parser for the searches no engine's native find can take (a regular
//!   expression, and an engine that can only evaluate a script), so the
//!   engine-neutral half lives here and not in an adapter (M2-04).
//! - [`rank`] answers M2-02's `prompt.rank`: fuzzy scoring and top-N selection
//!   for prompt rows a core source offers, with the candidate list on the wire.
//! - [`store`] owns the derived SQLite index (M4-03): where its database lives, the
//!   `tree.append` event that writes it, and the `tree.subtree`, `tree.siblings`,
//!   `tree.search` and `tree.rebuild` methods that read it.  Every SQL string is in
//!   the `anansi-store` crate; this module only turns the protocol's shapes into its
//!   calls and its refusals into the protocol's.
//! - [`policy`] decodes the core's policy bundle (M3-06): the one door the
//!   versioned value comes through, and what `--dump-policy` prints only after
//!   this side can read it.
//! - [`repl`] is `anansi repl` (M3-07): the client half of the core's REPL socket,
//!   which carries lines to the core and answers back and evaluates nothing.
//! - [`jobs`] is the job table (M3-09): which program a kind runs, and the wire
//!   shapes of `job.start`, `job.cancel`, `job.progress` and `job.finished`.
//! - [`downloads`] is the download table (M4-09): the rows the engine's reports
//!   become, the two events they send, and the opener `download.open` and
//!   `download.reveal` run.
//! - [`soak`] is M7-02's memory rule -- the samples, the growth, the 15% threshold
//!   and the sentence that fails a run -- and the process-tree sampler both memory
//!   harnesses read `/proc` through; [`bench`] is the nearest-rank histogram the
//!   walking-skeleton artifact and the WebKit budget artifact (M9-09) both write.
//!
//! The job supervisor is the last seam still absent: it arrives with its own
//! milestone task (README.md, the roadmap) and brings the interface the design
//! settled on.  A module written now would be an API invented before the thing
//! that needs it.

#![deny(missing_docs)]
#![deny(unsafe_op_in_unsafe_fn)]
#![forbid(unsafe_code)]

pub mod bakeoff;
pub mod bench;
pub mod browser;
pub mod cef;
pub mod cli;
pub mod config_cli;
pub mod downloads;
pub mod find;
pub mod jobs;
pub mod launcher;
pub mod platform;
pub mod policy;
pub mod rank;
pub mod repl;
pub mod serve;
pub mod soak;
pub mod store;

/// The name this side of the browser answers to.
///
/// It names the process in a listing and the peer in the protocol handshake, so
/// it stays a plain lowercase token: no path, no space, nothing that a socket
/// name or a log line would have to quote.
pub const NAME: &str = "anansi-host";

/// The version this host was built as.
///
/// The package inherits the workspace version, so the number is written once,
/// in the root `Cargo.toml`, and this reads it at compile time.  `--version`
/// will report it once the CLI exists (M0-09) and the protocol handshake will
/// send it, which is why it is public before either of those does.
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}
