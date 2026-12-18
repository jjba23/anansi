// anansi-input -- the host's key routing, from the core's compiled keymap.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Where a key goes, decided without asking the core (README.md, the modules and the key routing
//! and 7.3; task M1-03).
//!
//! The core owns the keyboard *grammar* -- which chord means what, in which mode --
//! and compiles it into a value it hands over once: the snapshot the module
//! [`snapshot`] decodes, whose `bindings`, `prefixes`, `passthrough`, `mode` and
//! `leader` are exactly the fields README.md, the key routing gives it.  This crate
//! answers the key routing's six-row routing table from that value, one chord at a
//! time, and never evaluates Scheme: a keystroke's whole path is
//! [`Router::route`], which is a `match` over three enums and a hash lookup.
//!
//! # Why this is a crate and not a function inside the host
//!
//! Three reasons, and each one is a mistake this tree's invariants name.
//!
//! - *Invariant 2* says no Lisp on the input path.  A rule that is a trait object in
//!   the host could be replaced by a call into the core; a crate whose only
//!   dependency is `serde` cannot.
//! - *the modules* gives `input` its own row in the module table: "pointer, key,
//!   wheel and IME routing, compiled keymap, mode-aware focus", and it "must never
//!   call the core per frame".  One row, one crate.
//! - The routing table is a *table*, and a table is tested as one.  `tests/routing.rs`
//!   walks the key routing's six rows and asserts each, so a change to the answer is a
//!   change to a test a reviewer reads, not a diff buried in a window message.
//!
//! # The three answers
//!
//! [`Route::Chrome`] -- the chrome or a prompt has the key, and the chrome is what
//! turns it into a core command (the key routing's first row: "chrome -> core").
//! [`Route::Command`] -- the core's grammar claimed the chord, so the host sends a
//! command event and the core runs the command [`Route::Command::command`] names.
//! [`Route::Prefix`] -- the chord began a sequence that is not finished, so the host
//! holds the state and the next chord decides.  [`Route::Leader`] -- the one chord
//! the core receives in every engine mode, which is what makes an insert mode
//! escapable; `C-g` joins it there.  [`Route::Cancelled`] -- `C-g` aborted a pending
//! prefix and is consumed without a command.  And [`Route::Engine`] -- the page gets
//! the key, which is invariant 3's fast path and the answer for every unbound chord.
//!
//! # What a chord is
//!
//! The core's canonical spelling (`"C-x C-f"`), because the snapshot is a map keyed
//! by it: [`Chord`] is the same grammar on this side, and
//! `tests/snapshot.rs` proves the two agree by re-spelling every sequence the
//! fixture carries.  A chord the toolkit reports and [`Chord::parse`] cannot name is
//! not an error a user should meet mid-keystroke: the caller sends it to the engine,
//! where an unknown key has always belonged.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

mod chord;
mod router;
mod snapshot;

pub use chord::{Chord, ChordError, Key};
pub use router::{EngineMode, Focus, Route, Router};
pub use snapshot::{PrefixChoice, Snapshot, SnapshotError, WhichKeySettings};
