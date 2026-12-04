// navigisto-chrome -- the chord table: C-x C-c and what everything else does.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M0-08's `C-x C-c`, asserted as a table (README.org, Sections 5.4 and 11, M0-08).
//!
//! The recogniser is a pure function over a two-state machine, so the test is a table and
//! not a scenario: one row per chord sequence, each row naming the chords, every answer,
//! and whether a prefix is still half-typed afterwards.  A table is the shape the input
//! router will consume (M1-03), and it is also the only way to notice that a rule about
//! the *second* key was never written.
//!
//! Probe (c) of the task (make `C-x C-c` answer `Forward`) fails the first row of
//! [`the_chord_table`] and the two-state rows around it, and nothing else in this crate.

use navigisto_chrome::{ChordRecogniser, ChromeCommand, KeyChord};

/// One row of the table: the chords typed, what each answered, and whether a prefix is
/// half-typed when the row ends.
struct Row {
    /// What the row is testing, in a sentence a failure can print.
    what: &'static str,
    /// The chords, in the order the user typed them.
    chords: &'static [KeyChord],
    /// What each chord answered, one per chord.
    answers: &'static [ChromeCommand],
    /// Whether a prefix is still half-typed at the end of the row.
    pending: bool,
}

/// The table.  Every rule of the recogniser appears at least once.
const ROWS: &[Row] = &[
    Row {
        what: "C-x C-c quits",
        chords: &[KeyChord::Control('x'), KeyChord::Control('c')],
        answers: &[ChromeCommand::Prefix, ChromeCommand::Quit],
        pending: false,
    },
    Row {
        what: "C-x b forwards b to the page and clears the prefix",
        chords: &[KeyChord::Control('x'), KeyChord::Unmodified('b')],
        answers: &[ChromeCommand::Prefix, ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "C-x then a non-chord forwards the second key and resets the machine",
        chords: &[KeyChord::Control('x'), KeyChord::Other],
        answers: &[ChromeCommand::Prefix, ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "C-x then Escape cancels the prefix and the Escape belongs to the page",
        chords: &[KeyChord::Control('x'), KeyChord::Escape],
        answers: &[ChromeCommand::Prefix, ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "a bare C-c forwards",
        chords: &[KeyChord::Control('c')],
        answers: &[ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "a bare C-x starts a prefix and is not a command",
        chords: &[KeyChord::Control('x')],
        answers: &[ChromeCommand::Prefix],
        pending: true,
    },
    Row {
        what: "a modifier-less x then c forwards twice",
        chords: &[KeyChord::Unmodified('x'), KeyChord::Unmodified('c')],
        answers: &[ChromeCommand::Forward, ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "a modifier-less x does not start a prefix",
        chords: &[KeyChord::Unmodified('x')],
        answers: &[ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "a bare Escape forwards",
        chords: &[KeyChord::Escape],
        answers: &[ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "a bare non-chord forwards",
        chords: &[KeyChord::Other],
        answers: &[ChromeCommand::Forward],
        pending: false,
    },
    Row {
        what: "C-x C-x forwards the second C-x instead of starting a new prefix",
        chords: &[
            KeyChord::Control('x'),
            KeyChord::Control('x'),
            KeyChord::Control('c'),
        ],
        answers: &[
            ChromeCommand::Prefix,
            ChromeCommand::Forward,
            ChromeCommand::Forward,
        ],
        pending: false,
    },
    Row {
        what: "after a quit the machine is idle again",
        chords: &[
            KeyChord::Control('x'),
            KeyChord::Control('c'),
            KeyChord::Control('c'),
        ],
        answers: &[
            ChromeCommand::Prefix,
            ChromeCommand::Quit,
            ChromeCommand::Forward,
        ],
        pending: false,
    },
    Row {
        what: "another Control chord cancels the prefix",
        chords: &[KeyChord::Control('x'), KeyChord::Control('g')],
        answers: &[ChromeCommand::Prefix, ChromeCommand::Forward],
        pending: false,
    },
];

#[test]
fn the_chord_table() {
    for row in ROWS {
        let mut recogniser = ChordRecogniser::new();
        assert!(
            !recogniser.is_pending(),
            "{}: a new recogniser has no prefix half-typed",
            row.what
        );

        for (index, chord) in row.chords.iter().enumerate() {
            let answer = recogniser.feed(*chord);
            assert_eq!(
                Some(&answer),
                row.answers.get(index),
                "{}: chord {} of {} ({chord:?}) answered {}, which is not in the table",
                row.what,
                index + 1,
                row.chords.len(),
                answer
            );
        }

        assert_eq!(
            recogniser.is_pending(),
            row.pending,
            "{}: after the row the prefix must be {}",
            row.what,
            if row.pending { "half-typed" } else { "cleared" }
        );
    }
}

#[test]
fn cancelling_a_half_typed_prefix_needs_no_key() {
    // A caller cancels when the sequence cannot continue, and the next C-c must be a bare
    // C-c: forwarding it, not quitting.
    let mut recogniser = ChordRecogniser::new();
    assert_eq!(
        recogniser.feed(KeyChord::Control('x')),
        ChromeCommand::Prefix
    );
    recogniser.cancel();
    assert!(!recogniser.is_pending());
    assert_eq!(
        recogniser.feed(KeyChord::Control('c')),
        ChromeCommand::Forward,
        "a cancelled prefix must not leave a pending Quit behind"
    );
}

#[test]
fn the_recogniser_is_the_same_machine_however_it_is_asked() {
    // Two recognisers fed the same chords answer the same, which is what makes the table
    // a description of a value and not of a moment.
    let typed = [
        KeyChord::Control('x'),
        KeyChord::Control('c'),
        KeyChord::Unmodified('j'),
        KeyChord::Other,
    ];
    let mut first = ChordRecogniser::default();
    let mut second = ChordRecogniser::new();
    let answers: Vec<ChromeCommand> = typed.iter().map(|chord| first.feed(*chord)).collect();
    let again: Vec<ChromeCommand> = typed.iter().map(|chord| second.feed(*chord)).collect();

    assert_eq!(answers, again);
    assert_eq!(first, second, "equal histories leave equal machines");
    assert_eq!(
        answers,
        vec![
            ChromeCommand::Prefix,
            ChromeCommand::Quit,
            ChromeCommand::Forward,
            ChromeCommand::Forward
        ]
    );
    assert_eq!(ChromeCommand::Quit.name(), "quit");
    assert_eq!(ChromeCommand::Forward.to_string(), "forward");
}
