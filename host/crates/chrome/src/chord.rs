// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! `C-x C-c`: the one chord M0 owes, as a pure function (README.org, Sections 5.4 and 11,
//! M0-08).
//!
//! M0-08 names `C-x C-c` as the chrome's one piece of key grammar, and this module is it:
//! a [`ChordRecogniser`] that takes one [`KeyChord`] at a time and answers with a
//! [`ChromeCommand`].  It is a state machine with two states (a prefix is half-typed or it
//! is not), it allocates nothing, it reaches nothing, and it is tested as a table
//! (`tests/chords.rs`).
//!
//! # Why the recogniser decides nothing
//!
//! README.org, Section 5.4 gives key routing to the core's *compiled* keymap: the core
//! pushes a snapshot of bindings, prefixes and passthroughs, and the host executes it.
//! That is M1-03's job, and until it exists the chrome needs exactly one binding so that a
//! window can be closed from the keyboard.  So the recogniser answers a value and stops:
//! it does not quit, does not call a core, does not know what a command is and does not
//! know which key is bound to what.  The caller decides.
//!
//! *In M0 the host answers [`ChromeCommand::Quit`] by sending the core's `quit` to the
//! core*; wiring the chord to that is the input router's task (M1-03), which also owns
//! replacing this recogniser with the compiled keymap.  It is a seam here, not a stub:
//! the recogniser's table is the shape the router will consume.
//!
//! # The three answers
//!
//! [`ChromeCommand::Quit`] is the chord being complete.  [`ChromeCommand::Forward`] is a
//! key that belongs to the page -- invariant 3, "unbound keys go to the engine" -- and it
//! is what *every* key produces except the two in the sequence.  [`ChromeCommand::Prefix`]
//! is the first `C-x`: it is neither a command (nothing has been asked for yet) nor a page
//! key (the core's grammar has taken it), and a recogniser that reported `Forward` for it
//! would be sending half of a browser chord into the page while it waits for the other
//! half.
//!
//! # Escape, and a prefix that goes nowhere
//!
//! Section 5.4's table binds prefixes in the core; a prefix in Emacs is cancelled by
//! `Escape` (or `C-g`).  Here any key after `C-x` that is not `C-c` cancels the prefix and
//! goes to the page, and [`KeyChord::Escape`] is the spelling for the cancel key so that
//! the table reads like the grammar instead of like a character class.  Cancelling is
//! free: there is one boolean of state, and it is cleared whatever happens.

/// One key chord, as the recogniser reads it.
///
/// It is deliberately small: the chord recogniser needs to tell a Control chord from a
/// plain character, to name the cancel key, and to be handed everything else.  Adding a
/// modifier here would be the start of a keymap, and the keymap is the core's (M1-03).
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum KeyChord {
    /// Control held with a character, case-insensitively as the toolkit reports it.
    ///
    /// The character is used as given: `Control('c')` and `Control('C')` are two chords,
    /// because turning them into one is a decision about modifiers (shift) that this
    /// layer has not been told about.
    Control(char),
    /// A character with no modifier.
    Unmodified(char),
    /// The cancel key.
    ///
    /// It is its own variant rather than `Unmodified('\u{1b}')` because the table of a key
    /// grammar should name the cancel key by its name, and because a later recogniser
    /// with a `Cancel` command would need to tell it from a character.
    Escape,
    /// Any other key: a named key with no modifier (a function key, `Tab`, `Return`), or
    /// a chord with a modifier this recogniser does not read.
    ///
    /// Everything here goes to the page, which is invariant 3's fast path: the chrome
    /// reads two chords and must not become the place where unbound keys stop.
    Other,
}

/// What the recogniser made of the key it was given.
///
/// Three values, and the caller does the rest: send the core's `quit`, forward the key to
/// the page, or do nothing because the grammar is still being typed.  See the module
/// documentation for why the third one exists and who owns the wiring.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ChromeCommand {
    /// The complete `C-x C-c` sequence was typed.  In M0 the host sends the core's
    /// `quit`; the input router of M1-03 owns that wiring.
    Quit,
    /// The key belongs to the page (README.org, invariant 3).
    Forward,
    /// The key began a chord that is not complete yet, so it belongs to neither the page
    /// nor a command: the next chord decides.
    Prefix,
}

impl ChromeCommand {
    /// The command's name, as a test's failure message and a log line print it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Quit => "quit",
            Self::Forward => "forward",
            Self::Prefix => "prefix",
        }
    }
}

impl std::fmt::Display for ChromeCommand {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(self.name())
    }
}

/// The chord recogniser: `C-x`, then `C-c`, and everything else goes to the page.
///
/// One boolean of state, and no memory of anything else.  [`ChordRecogniser::feed`] is the
/// whole grammar; [`ChordRecogniser::is_pending`] says whether a prefix is half-typed, for
/// a caller that shows the prefix in an echo line or cancels it on focus loss.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ChordRecogniser {
    prefix: bool,
}

impl ChordRecogniser {
    /// A recogniser with no prefix half-typed.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Read one chord and answer what to do with it.
    ///
    /// The table, in full:
    ///
    /// | Chord             | While no prefix is half-typed | While `C-x` is pending    |
    /// | ----------------- | ----------------------------- | ------------------------- |
    /// | `C-x`             | `Prefix`                      | `Forward`, prefix cleared |
    /// | `C-c`             | `Forward`                     | `Quit`, prefix cleared    |
    /// | any other Control | `Forward`                     | `Forward`, prefix cleared |
    /// | `Unmodified(_)`   | `Forward`                     | `Forward`, prefix cleared |
    /// | `Escape`          | `Forward`                     | `Forward`, prefix cleared |
    /// | `Other`           | `Forward`                     | `Forward`, prefix cleared |
    ///
    /// A second `C-x` does not start a new prefix: it was typed while one was pending, so
    /// it is not the first key of a sequence and it goes to the page.  The state after it
    /// is "no prefix", which is what makes `C-x`, `C-x`, `C-c` forward the last one.
    pub fn feed(&mut self, chord: KeyChord) -> ChromeCommand {
        let pending = self.prefix;
        self.prefix = false;
        match (pending, chord) {
            (false, KeyChord::Control('x')) => {
                self.prefix = true;
                ChromeCommand::Prefix
            }
            (true, KeyChord::Control('c')) => ChromeCommand::Quit,
            _ => ChromeCommand::Forward,
        }
    }

    /// Whether a prefix is half-typed.
    #[must_use]
    pub fn is_pending(&self) -> bool {
        self.prefix
    }

    /// Forget a half-typed prefix.
    ///
    /// A caller uses it when the sequence cannot continue for a reason the keys do not
    /// say: focus moved to another window, a prompt opened, the chrome was recreated.
    pub fn cancel(&mut self) {
        self.prefix = false;
    }
}
