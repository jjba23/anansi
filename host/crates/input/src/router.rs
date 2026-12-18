// anansi-input -- the routing table of README.md, the key routing.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Where one key goes, and what the host remembers between two keys.
//!
//! The key routing's table, in full, is this module:
//!
//! | Focus / mode             | Key                     | Goes to            |
//! | ------------------------ | ----------------------- | ------------------ |
//! | chrome/prompt            | any                     | chrome -> core     |
//! | engine, `insert`         | any except the leader   | engine directly    |
//! | engine, `normal`         | bound chord or prefix   | core (command)     |
//! | engine, `normal`         | unbound chord           | engine directly    |
//! | engine, `passthrough`    | any except the leader   | engine directly    |
//! | pointer/wheel over page  | any                     | engine directly    |
//!
//! [`Router::route`] answers a key and [`Router::pointer`] answers a pointer or a
//! wheel event; between them the six rows are decided, and `tests/routing.rs` walks
//! them as a table so that a change to the answer is a change a reviewer reads.
//!
//! # Prefix state, and why the router holds it
//!
//! `C-x` is not a command and not a page key: it is the state the host waits in for
//! the next chord.  That state has to live *somewhere* between two keystrokes, and
//! the host is where it lives -- the core is not asked, because asking it is the call
//! invariant 2 forbids.  So a [`Router`] is mutable and holds at most one pending
//! sequence, and the rules for it are three:
//!
//! - a chord that continues the pending sequence into a binding runs that command and
//!   clears the state ([`Route::Command`]);
//! - a chord that continues it into a longer prefix keeps the state
//!   ([`Route::Prefix`]);
//! - anything else abandons the prefix and routes the chord as if nothing were
//!   pending, so `C-x` followed by `z` sends `z` to the page rather than losing it.
//!
//! A prefix also dies when the key goes somewhere else entirely -- the chrome took
//! focus, the mode changed, the sequence was cancelled -- which is why
//! [`Router::cancel`] exists and why [`Router::route`] clears the state on every
//! answer that is not `Prefix` or `Command`.  A half-typed `C-x` surviving a focus
//! change is exactly the bug this sentence is here to prevent.

use crate::chord::Chord;
use crate::snapshot::Snapshot;

/// Which part of the window has the keyboard.
///
/// Two, because the key routing has two: the chrome (a prompt, the echo line, the tab
/// strip) and the engine.  A focus the host does not have is not a focus the table
/// can route, and inventing a third row here would be inventing policy.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Focus {
    /// A prompt, the echo line or the tab strip has the key.  It reaches the core
    /// through the chrome, which is what the key routing's first row says.
    Chrome,
    /// A page has the key.
    Engine,
}

impl Focus {
    /// The focus's name, as a test's failure message and a log line print it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Chrome => "chrome",
            Self::Engine => "engine",
        }
    }
}

impl std::fmt::Display for Focus {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.name())
    }
}

/// The engine-side mode a key arrives in.
///
/// The three names are the key routing's and the core's `keymap-snapshot`': `insert` is a
/// page the user is typing into, `normal` is the browser's grammar, and `passthrough`
/// is a page the user has handed the keyboard to.  Which one a view is in is the
/// engine's report, not this crate's opinion.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum EngineMode {
    /// Typing goes to the page, and only the leader reaches the core.
    Insert,
    /// The compiled keymap is the grammar, and unbound chords go to the page.
    Normal,
    /// Everything goes to the page except the leader.
    Passthrough,
}

impl EngineMode {
    /// Every engine mode, in the order a report prints them.
    pub const ALL: [Self; 3] = [Self::Insert, Self::Normal, Self::Passthrough];

    /// The mode's name on the wire, which is `keymap-snapshot`'s spelling.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Insert => "insert",
            Self::Normal => "normal",
            Self::Passthrough => "passthrough",
        }
    }

    /// The mode a snapshot names, or `None` when it names one this crate does not
    /// know.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|mode| mode.name() == name)
    }
}

impl std::fmt::Display for EngineMode {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.name())
    }
}

/// Where a key went.
///
/// Five answers, each one an instruction to the caller and nothing more: the router
/// does not send anything, run anything or know what a command does.  A command
/// event is `(sequence, command)`; what the core makes of it is the core's business,
/// and a name the core does not know is refused there, by name.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Route {
    /// The chrome or a prompt has the key, and the chrome turns it into a core
    /// command (the key routing's first row).
    Chrome,
    /// The core's grammar claimed the chord: send a command event naming `command`.
    Command {
        /// The complete canonical sequence that was typed, prefix included.
        sequence: String,
        /// The command the snapshot binds it to.
        command: String,
    },
    /// The chord began a sequence that is not finished: the host holds the state and
    /// the next chord decides.
    Prefix {
        /// What has been typed so far, canonical.
        sequence: String,
    },
    /// The one chord that reaches the core in every engine mode, which is how an
    /// insert mode is escaped.  The core decides what it *means*; in every scheme
    /// there is one, so the host needs no policy here.
    Leader,
    /// The key aborted a pending prefix and is consumed without running a command
    /// or reaching the page.  This is `C-g` while a prefix is half-typed: the
    /// Emacs `keyboard-quit' reflex cancels the sequence instead of completing it.
    Cancelled,
    /// The page gets the key: invariant 3's fast path, and the answer for every
    /// unbound chord.
    Engine,
}

impl Route {
    /// The route's name, as a test's failure message and a trace print it.
    #[must_use]
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Chrome => "chrome",
            Self::Command { .. } => "command",
            Self::Prefix { .. } => "prefix",
            Self::Leader => "leader",
            Self::Cancelled => "cancelled",
            Self::Engine => "engine",
        }
    }
}

impl std::fmt::Display for Route {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.name())
    }
}

/// The routing table, with the one piece of state the table needs.
///
/// A router is built from a validated [`Snapshot`] and lives as long as the keymap it
/// came from: the core pushes a new snapshot on every change (the key routing), so a new
/// snapshot is a new router and the pending sequence it inherited is gone -- which is
/// right, because a prefix half-typed against the old grammar has no meaning in the
/// new one.
#[derive(Clone, Debug)]
pub struct Router {
    snapshot: Snapshot,
    pending: Option<String>,
}

impl Router {
    /// A router that routes by `snapshot`.
    ///
    /// The snapshot is validated here as well as in [`Snapshot::from_json`], because
    /// a host that built one in memory should meet the same refusals a decoded one
    /// gets; doing it twice is cheap and keeps the constructor total.
    ///
    /// # Errors
    ///
    /// [`crate::SnapshotError`], one variant per disagreement.
    pub fn new(snapshot: Snapshot) -> Result<Self, crate::SnapshotError> {
        snapshot.check()?;
        Ok(Self {
            snapshot,
            pending: None,
        })
    }

    /// The snapshot this router routes by.
    #[must_use]
    pub fn snapshot(&self) -> &Snapshot {
        &self.snapshot
    }

    /// The mode the snapshot's bindings apply in.
    #[must_use]
    pub fn mode(&self) -> EngineMode {
        self.snapshot.engine_mode()
    }

    /// The sequence half-typed, if one is.
    #[must_use]
    pub fn pending(&self) -> Option<&str> {
        self.pending.as_deref()
    }

    /// Forget a half-typed sequence.
    ///
    /// The caller uses it when the grammar cannot continue for a reason the keys do
    /// not say: focus moved, a prompt opened, the window was recreated, or the chrome
    /// consumed an escape meant to cancel.  A `C-g` in normal mode with no prefix
    /// pending is a normal-mode command when the snapshot binds it, not this method;
    /// with a prefix pending, [`Router::route`] cancels the prefix itself and answers
    /// [`Route::Cancelled`] without running the bound command.
    pub fn cancel(&mut self) {
        self.pending = None;
    }

    /// Route one chord, given which part of the window has the keyboard.
    ///
    /// The mode is the snapshot's, because a snapshot *is* one mode's grammar: a host
    /// that needs the `insert` rows routes them with the `insert` snapshot, which has
    /// no bindings and no prefixes and therefore answers `Engine` for everything but
    /// the leader.  That is why this method takes a focus and a chord and not a mode.
    pub fn route(&mut self, focus: Focus, chord: &Chord) -> Route {
        match focus {
            Focus::Chrome => {
                // The chrome's own grammar (the prompt's editing keys, `C-x C-c`)
                // consumes the key, and whatever it decides to run reaches the core
                // through a command event the chrome builds.  No prefix of the
                // engine's grammar survives the change of focus.
                self.pending = None;
                Route::Chrome
            }
            Focus::Engine => {
                // The leader is one policy for every engine mode, not three mode
                // branches that repeat it.  It is how a typing page is escapable
                // and how a normal map can still say “escape” without binding it.
                let canonical = chord.canonical();
                if canonical == self.snapshot.leader {
                    self.pending = None;
                    return Route::Leader;
                }
                if canonical == "C-g" {
                    match self.mode() {
                        EngineMode::Insert | EngineMode::Passthrough => {
                            self.pending = None;
                            return Route::Leader;
                        }
                        EngineMode::Normal if self.pending.is_some() => {
                            self.pending = None;
                            return Route::Cancelled;
                        }
                        EngineMode::Normal => {}
                    }
                }
                match self.mode() {
                    EngineMode::Insert | EngineMode::Passthrough => {
                        self.pending = None;
                        Route::Engine
                    }
                    EngineMode::Normal => self.route_normal(chord),
                }
            }
        }
    }

    /// Every chord the core's grammar claims at this instant, canonically spelled.
    ///
    /// The caller that needs a *predicate* rather than an answer -- the window's input
    /// method, which has to know whether a key is the core's before it hands the key to
    /// its own composition -- asks this instead of routing and then undoing the answer:
    /// routing mutates the pending prefix, and a preview must not.  It is the same
    /// grammar as [`Router::route`] by construction and asserted against it in
    /// `tests/routing.rs`, so the two can never disagree about a chord's owner.
    ///
    /// The leader is always in the set: it reaches the core in every engine mode
    /// (`Route::Leader`).  `C-g` is also claimed whenever it would abort rather than go
    /// to the page: in `insert` and `passthrough` it is the leader, and in a normal
    /// mode with a prefix pending it cancels the prefix (`Route::Cancelled`).  In a
    /// normal mode with nothing pending the set holds the next chord of every binding
    /// and prefix; `C-g` is in it only when the snapshot binds it.
    #[must_use]
    pub fn claimed_next(&self) -> Vec<String> {
        let mut claimed = std::collections::BTreeSet::new();
        claimed.insert(self.snapshot.leader.clone());
        if self.mode() != EngineMode::Normal || self.pending.is_some() {
            claimed.insert("C-g".to_owned());
        }
        if self.mode() == EngineMode::Normal {
            let sequences = self
                .snapshot
                .bindings
                .keys()
                .chain(self.snapshot.prefixes.iter());
            match self.pending.as_deref() {
                None => {
                    for sequence in sequences {
                        if !sequence.contains(' ') {
                            claimed.insert(sequence.clone());
                        }
                    }
                }
                Some(pending) => {
                    let under = format!("{pending} ");
                    for sequence in sequences {
                        let Some(rest) = sequence.strip_prefix(&under) else {
                            continue;
                        };
                        if !rest.contains(' ') {
                            claimed.insert(rest.to_owned());
                        }
                    }
                }
            }
        }
        claimed.into_iter().collect()
    }

    /// Route a pointer or a wheel event: the key routing's last row, which is always the
    /// engine.
    ///
    /// It takes nothing and is a method so that the caller does not have to know that
    /// the answer is constant: a host that routed a click by asking the core would be
    /// the bug this row exists to name.
    #[must_use]
    pub fn pointer(&self) -> Route {
        Route::Engine
    }

    /// The `normal` row: bound chord, prefix, or the page.
    fn route_normal(&mut self, chord: &Chord) -> Route {
        let typed = match &self.pending {
            Some(pending) => format!("{pending} {}", chord.canonical()),
            None => chord.canonical(),
        };
        if let Some(command) = self.snapshot.command(&typed) {
            self.pending = None;
            return Route::Command {
                sequence: typed,
                command: command.to_owned(),
            };
        }
        if self.snapshot.is_prefix(&typed) {
            self.pending = Some(typed.clone());
            return Route::Prefix { sequence: typed };
        }
        // Not a continuation and not a beginning: the prefix is abandoned and the
        // chord is routed as if nothing were pending, so the page receives the key
        // the user pressed rather than losing it with the sequence.
        self.pending = None;
        Route::Engine
    }
}
