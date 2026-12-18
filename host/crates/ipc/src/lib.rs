// anansi-ipc -- the contract the core and the host both read.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The IPC contract of anansi (README.md, the IPC).
//!
//! The Guile core and the Rust host are two processes that speak one language:
//! UTF-8 newline-delimited JSON, one message per line.  That language is
//! described once, in `protocol/schema.json`, and this crate is the Rust side of
//! the same declaration: the protocol version, the method names, the event
//! names, the error kinds and the schema text itself, all in one place, so that
//! the host can be written against a name it cannot misspell and a test can
//! prove that the names and the schema still agree.
//!
//! The schema is the truth, not this crate.  Everything here is a mirror of it,
//! and the integration tests in `tests/` fail when the mirror and the schema
//! drift apart in either direction, which is what makes the pair a gate rather
//! than a comment: a method added to one and not the other fails `cargo test`
//! and therefore `maak ci`.
//!
//! # What this crate is (M0-02)
//!
//! Four layers, in the order a message meets them:
//!
//! - [`codec`]: the pure half.  A [`Message`] to one line and back, with the
//!   refusals the protocol promises -- an unknown method, an unknown event name,
//!   an unknown error kind, a missing id, an answer that is neither yes nor no,
//!   a line over the size bound, a handshake for another protocol.  No I/O, no
//!   clock, no OS call, so every rule is provable by a function call.
//! - [`transport`]: the half that touches the operating system, and the only
//!   one that does.  The socket in the runtime directory, mode 0600, the token
//!   handshake that closes the connection instead of answering it, and the
//!   framing that turns a byte stream into lines with a deadline on every wait.
//!   A completed handshake yields an [`Accepted`]: the connection and the
//!   [`Peer`] that said hello.
//! - [`Client`]: request ids, a deadline per request, answers matched by id, and
//!   the events that arrive while an answer is owed queued rather than lost.
//! - [`Server`]: one connection, one handler, one answer per request, `malformed`
//!   for a line that can still be answered and a closed socket for one that
//!   cannot.  The handler is told the [`Peer`] on every request, and
//!   [`Accepted::serve`] is the same loop for a connection a caller has already
//!   accepted itself.
//!
//! The host wires the last two together; nothing else in the workspace needs to
//! know that a socket exists.
//!
//! # What this crate deliberately does not do
//!
//! - *Peer-credential verification.*  Reading the peer's uid is a per-OS syscall
//!   and belongs to `platform-linux` (M0-04) behind a portable capability, not to
//!   a transport that has to stay free of OS conditionals.  The socket's mode and
//!   the handshake token are what v0 has.
//! - *What a message means.*  The codec carries a method or event *name* and a
//!   payload; what the payload must contain is the schema's `$defs.methods` and
//!   `$defs.events` tables, and the handler that runs it is the host's (`serve`'s
//!   dispatch, `prompt.rank`'s ranker, `tree.*`'s store).  A receiver that
//!   validated a payload here as well would be a second copy of the contract.
//! - *Coalescing.*  The schema says which events may be coalesced; deciding to do
//!   it belongs to the sender, which is the side that knows an event is stale.
//! - *Restart policy.*  Serving one connection and returning is the whole
//!   policy-relevant fact here; the launcher decides what happens next
//!   (README.md, the failure model).
//! - *The Guile side.*  `core/anansi/ipc.scm` is the core's own reader and
//!   writer of this same contract, and it is that task's file, not this one's.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

pub mod client;
pub mod codec;
pub mod server;
pub mod transport;

pub use client::{Client, ClientError};
pub use codec::{
    DecodeError, ErrorBody, ErrorKind, EventDirection, EventName, MAX_LINE_BYTES, Message, Method,
    candidate_id, decode_line, encode,
};
pub use server::{Outgoing, ServeError, Served, Server};
pub use transport::{
    Accepted, BindError, Connection, Deadline, Endpoint, EndpointError, HandshakeError, Listener,
    Peer, RecvError, connect, connect_as,
};

/// The JSON value every message payload is, re-exported at the crate root.
///
/// A handler receives its `params` as a [`Value`] and answers with one, so every
/// caller needs the type in scope.  Re-exporting it means a caller can write
/// `anansi_ipc::Value` instead of reaching for `serde_json` just to name a
/// parameter it already receives -- and it is the same type, so a caller that
/// does depend on `serde_json` is unaffected.
pub use serde_json::Value;

/// The version of the IPC protocol this tree speaks.
///
/// It is an integer, and it is compared rather than parsed: a peer that declares
/// a different number is answered with the error kind `unsupported-version`, so
/// that an old core and a new host fail at the handshake with a sentence instead
/// of at the first message with a mystery.  It is duplicated in the schema
/// (`$defs.protocolVersion.const`) and a test asserts that the two agree, because
/// a version number that exists twice must be checked twice.
pub const PROTOCOL_VERSION: u32 = 1;

/// Every method a request may name, in the order the schema lists them.
///
/// The list is closed on purpose (README.md, the IPC): an unknown *field*
/// is ignored so that a newer peer stays loadable, but an unknown *method* is an
/// error, because a peer that quietly accepts a call it cannot answer is harder
/// to diagnose than one that says `unknown-method` and stops.  Adding a method
/// means editing the schema, this list and the milestone that implements it, in
/// one commit; a test fails until the first two agree.
pub const METHODS: &[&str] = &[
    "view.create",
    "view.command",
    "view.destroy",
    "prompt.rank",
    "tree.subtree",
    "tree.siblings",
    "tree.search",
    "tree.rebuild",
    "job.start",
    "job.cancel",
    "download.cancel",
    "download.open",
    "download.reveal",
    "policy.set",
    "quit",
];

/// Every event in the protocol, in the order the schema lists them.
///
/// All but `command`, `prompt.input`, `tab.click`, `job.finished`, `download.finished` and `tree.append` are coalescible, as the schema records per event: the sender
/// may drop an undelivered one in favour of a newer one of the same kind, since
/// only the latest title, URL, load state, find count, rectangle, focus answer,
/// keymap, job progress or download progress is meaningful.  `command`,
/// `prompt.input`, `tab.click`, `view.permission-request`, `view.permission-decision`,
/// `job.finished`, `download.finished` and `tree.append` are reliable because a dropped
/// keystroke is a command or a character the user gave and the core never saw, a
/// dropped tab click is a switch the person asked for, a dropped permission request or
/// decision leaves a page waiting on a callback nobody answers, a
/// dropped job or download end leaves a row that never goes away, and a dropped node is history
/// the derived index never had.
/// Fifteen travel host to core and fifteen core to host ([`EventDirection`](crate::EventDirection)); an event name outside this
/// list is a malformed message, not something a receiver is expected to skip.
pub const EVENTS: &[&str] = &[
    "view.load-changed",
    "view.title-changed",
    "view.url-changed",
    "view.crashed",
    "view.find-changed",
    "command",
    "prompt.input",
    "view.context-menu",
    "tab.click",
    "view.show",
    "view.focus",
    "keymap.changed",
    "faces.changed",
    "chrome.layout",
    "chrome.mode-line",
    "chrome.rows",
    "view.new-tab-request",
    "view.permission-request",
    "view.permission-decision",
    "view.hide",
    "view.suspend",
    "view.resume",
    "tab.strip",
    "prompt",
    "prompt.close",
    "job.progress",
    "job.finished",
    "download.progress",
    "download.finished",
    "tree.append",
];

/// Why a request can fail, as the small closed vocabulary the core switches on.
///
/// The list is short because a core has to handle each one differently and a
/// vocabulary nobody switches on is decoration.  An engine that cannot do what
/// was asked answers `capability-missing` with the capability's name in the
/// reason, never a silent no-op and never a crash (README.md, the engine capability matrix), and
/// the derived index answers `store-failed` with the store's own sentence when it
/// cannot open, read or rebuild itself (M4-03): a stored index that failed quietly
/// would answer every later question from rows nobody should trust.
pub const ERROR_KINDS: &[&str] = &[
    "unknown-method",
    "malformed",
    "timeout",
    "unsupported-version",
    "capability-missing",
    "store-failed",
];

/// The IPC schema, embedded at build time.
///
/// It is embedded rather than read at run time so that the host cannot start
/// against a schema that was edited under it, and so that a test, a diagnostic
/// and a peer all see exactly the bytes this binary was built with.  The path is
/// relative to this file: `host/crates/ipc/src/` up four levels is the workspace
/// root, where `protocol/` lives.
pub const SCHEMA_JSON: &str = include_str!("../../../../protocol/schema.json");

/// The embedded schema, parsed.
///
/// # Panics
///
/// Panics if `protocol/schema.json` is not valid JSON.  That cannot happen
/// unnoticed: the file is embedded at compile time, and the tests in `tests/`
/// parse it and validate the fixtures against it, so a schema that does not parse
/// fails `cargo test` (and therefore `maak ci`) on the commit that breaks it, not
/// the browser at run time.  The panic is the honest answer for the one caller
/// that could still reach it -- a build whose own tests were not run.
#[must_use]
pub fn schema() -> serde_json::Value {
    serde_json::from_str(SCHEMA_JSON)
        .expect("protocol/schema.json is embedded but is not valid JSON")
}

/// Whether `name` is a method a request may name.
///
/// A decoder wants this before it dispatches, so that the rejection names
/// `unknown-method` instead of falling through to a generic parse error.
#[must_use]
pub fn is_method(name: &str) -> bool {
    METHODS.contains(&name)
}

/// Whether `name` is an event the core knows how to receive.
///
/// The same test as [`is_method`] for the other direction: an event name outside
/// [`EVENTS`] means the two processes disagree about the protocol version, which
/// is worth reporting as such.
#[must_use]
pub fn is_event(name: &str) -> bool {
    EVENTS.contains(&name)
}
