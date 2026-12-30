// anansi-input -- the snapshot the core compiles, decoded and agreed with.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The cross-language gate for the compiled keymap.
//!
//! `protocol/fixtures/keys-emacs.json` is written by the *core*:
//! `scripts/policy-snapshot.scm` prints it, and
//! `core/tests/veritas/unit/keys.scm` fails if the emacs scheme stops compiling to
//! that exact text.  This file is the other reader.  It proves three things the
//! language boundary would otherwise leave to hope:
//!
//! 1. the fixture decodes into a [`Snapshot`] and passes every structural check;
//! 2. the chord grammar on this side spells every sequence in the fixture exactly as
//!    the core spelled it -- so a lookup here cannot miss a binding there;
//! 3. the router, driven by the fixture, answers `C-x C-f` with the command the core
//!    bound it to.
//!
//! The path is taken from `CARGO_MANIFEST_DIR` because a workspace test's working
//! directory is the workspace root, not the crate's, and a fixture is one checkout
//! away however the tree is built.
//!
//! The refusals below are the other half: a snapshot is compiled on the far side of a
//! language boundary, so the host has to reject the disagreements it can see instead
//! of routing a chord nobody meant.

use std::path::PathBuf;

use anansi_input::{
    Chord, EngineMode, Focus, Key, Route, Router, Snapshot, SnapshotError, WhichKeySettings,
};

/// The fixture the core writes, as text.
fn fixture() -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../protocol/fixtures/keys-emacs.json");
    std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("{} is not readable: {error}", path.display()))
}

/// The fixture, decoded and checked.
fn checked_fixture() -> Snapshot {
    Snapshot::from_json(&fixture())
        .unwrap_or_else(|error| panic!("the core's own fixture was refused: {error}"))
}

/// A chord the toolkit would report for `C-x`.
fn control_x() -> Chord {
    Chord::new(Key::Char('x')).with_control()
}

#[test]
fn the_cores_fixture_decodes_into_the_six_fields() {
    let snapshot = checked_fixture();
    assert_eq!(snapshot.mode, "normal");
    // The emacs scheme's bindings, as the core compiles them: the
    // two that were there first, M1-01's three window commands, M1-04's stop,
    // reload and zoom, M1-07's restart, M1-08's `H` back, `L` forward and
    // `C-x h` visit-tree, M1-09's six tab commands plus M1-10's unload and
    // ADR-094's reopen under
    // `C-x t`, the tab tree's reparent, group-rename, switch, collapse, group
    // and rename chords (ADR-107), M2-03's M-x palette, M2-04's page-search chords including `C-r`
    // reverse search, M3-07's `C-x C-e` eval-expression, the later Emacs habits
    // (`C-x b` switch-buffer, `C-x C-s` save-page, and the `M-s` search prefix
    // with `M-s l` consult-open and `M-s r` consult-search), the independent-
    // buffer prefix `C-x 4` with `C-x 4 b` switch-buffer-here, `C-x 4 f`
    // open-url-new-buffer and `C-x 4 n` new-buffer, the page-end jumps `HOME`
    // and `END` with the Emacs `M-<` and `M->` spellings, and the four
    // Shift-arrow windmove chords.  A
    // `BTreeMap` is
    // sorted by the chord's spelling, which is why `C-g` comes before the `C-r`
    // and `C-s` ones and the `C-x` ones, the capital letters come before the
    // lower-case ones; within
    // `C-x t` the digits sort before `O`, and `O` before the lower-case letters.
    assert_eq!(
        snapshot.bindings,
        [
            ("C-c h".to_owned(), "hint".to_owned()),
            ("C-c j".to_owned(), "jump-heading".to_owned()),
            ("C-c n".to_owned(), "hint-new-tab".to_owned()),
            ("C-g".to_owned(), "stop".to_owned()),
            ("C-h b".to_owned(), "describe-bindings".to_owned()),
            ("C-h k".to_owned(), "describe-key".to_owned()),
            ("C-r".to_owned(), "find-in-page-backward".to_owned()),
            ("C-s".to_owned(), "find-in-page".to_owned()),
            ("C-v".to_owned(), "scroll-page-down".to_owned()),
            ("C-x 2".to_owned(), "split-window-below".to_owned()),
            ("C-x 3".to_owned(), "split-window-right".to_owned()),
            ("C-x 4 b".to_owned(), "switch-buffer-here".to_owned()),
            ("C-x 4 f".to_owned(), "open-url-new-buffer".to_owned()),
            ("C-x 4 n".to_owned(), "new-buffer".to_owned()),
            ("C-x 8 RET".to_owned(), "insert-char".to_owned()),
            ("C-x 8 e".to_owned(), "insert-emoji".to_owned()),
            ("C-x C-+".to_owned(), "zoom".to_owned()),
            ("C-x C-c".to_owned(), "quit".to_owned()),
            ("C-x C-e".to_owned(), "eval-expression".to_owned()),
            ("C-x C-f".to_owned(), "open".to_owned()),
            ("C-x C-s".to_owned(), "save-page".to_owned()),
            ("C-x b".to_owned(), "switch-buffer".to_owned()),
            ("C-x h".to_owned(), "visit-tree".to_owned()),
            ("C-x o".to_owned(), "other-window".to_owned()),
            ("C-x t 0".to_owned(), "tab-close".to_owned()),
            ("C-x t 2".to_owned(), "tab-new".to_owned()),
            ("C-x t M".to_owned(), "tab-reparent".to_owned()),
            ("C-x t O".to_owned(), "tab-previous".to_owned()),
            ("C-x t R".to_owned(), "tab-group-rename".to_owned()),
            ("C-x t RET".to_owned(), "tab-switch".to_owned()),
            ("C-x t TAB".to_owned(), "tab-toggle-collapse".to_owned()),
            ("C-x t U".to_owned(), "tab-unload".to_owned()),
            ("C-x t g".to_owned(), "tab-group".to_owned()),
            ("C-x t m".to_owned(), "tab-move".to_owned()),
            ("C-x t o".to_owned(), "tab-next".to_owned()),
            ("C-x t p".to_owned(), "tab-pin".to_owned()),
            ("C-x t r".to_owned(), "tab-rename".to_owned()),
            ("C-x t u".to_owned(), "tab-reopen".to_owned()),
            ("END".to_owned(), "scroll-to-end".to_owned()),
            ("F5".to_owned(), "reload".to_owned()),
            ("H".to_owned(), "back".to_owned()),
            ("HOME".to_owned(), "scroll-to-top".to_owned()),
            ("L".to_owned(), "forward".to_owned()),
            ("M-<".to_owned(), "scroll-to-top".to_owned()),
            ("M->".to_owned(), "scroll-to-end".to_owned()),
            ("M-c".to_owned(), "find-toggle-case".to_owned()),
            ("M-n".to_owned(), "find-next".to_owned()),
            ("M-r".to_owned(), "find-toggle-regex".to_owned()),
            ("M-s l".to_owned(), "consult-open".to_owned()),
            ("M-s r".to_owned(), "consult-search".to_owned()),
            ("M-v".to_owned(), "scroll-page-up".to_owned()),
            ("M-x".to_owned(), "execute-extended-command".to_owned()),
            ("PGDN".to_owned(), "scroll-page-down".to_owned()),
            ("PGUP".to_owned(), "scroll-page-up".to_owned()),
            ("R".to_owned(), "restart".to_owned()),
            ("S-DOWN".to_owned(), "windmove-down".to_owned()),
            ("S-LEFT".to_owned(), "windmove-left".to_owned()),
            ("S-RIGHT".to_owned(), "windmove-right".to_owned()),
            ("S-UP".to_owned(), "windmove-up".to_owned()),
            ("g".to_owned(), "reload".to_owned()),
        ]
        .into_iter()
        .collect()
    );
    assert_eq!(
        snapshot.prefixes,
        vec![
            "C-c".to_owned(),
            "C-h".to_owned(),
            "C-x".to_owned(),
            "C-x 4".to_owned(),
            "C-x 8".to_owned(),
            "C-x t".to_owned(),
            "M-s".to_owned()
        ]
    );
    assert_eq!(snapshot.passthrough, vec!["C-z".to_owned()]);
    assert_eq!(snapshot.leader, "ESC");
    assert_eq!(snapshot.which_key, WhichKeySettings::default());
    assert_eq!(snapshot.which_key.delay_ms, 600);
    assert_eq!(snapshot.which_key.max_chars, 72);
    assert_eq!(snapshot.which_key.max_rows, 12);
    assert_eq!(snapshot.which_key.max_lines, 14);
    assert_eq!(snapshot.engine_mode(), EngineMode::Normal);
}

#[test]
fn a_snapshot_without_which_key_is_on_after_the_default_pause() {
    let snapshot = Snapshot::from_json(
        r#"{"mode":"normal","bindings":{},"prefixes":[],"passthrough":[],"leader":"ESC"}"#,
    )
    .expect("a core from before which-key still routes");
    assert_eq!(snapshot.which_key, WhichKeySettings::default());
    assert!(snapshot.which_key.enabled);
    assert_eq!(snapshot.which_key.delay_ms, 600);
}

#[test]
fn a_prefix_lists_the_next_chord_and_whether_it_is_another_prefix() {
    let snapshot = checked_fixture();
    let choices = snapshot.prefix_choices("C-x");
    assert!(
        choices
            .iter()
            .any(|choice| choice.key == "C-f" && choice.command == "open" && !choice.group),
        "C-f is a command under C-x, got {choices:?}"
    );
    assert!(
        choices
            .iter()
            .any(|choice| choice.key == "t" && choice.group && choice.command.is_empty()),
        "t is another prefix, not one row per tab command, got {choices:?}"
    );
    let tabs = snapshot.prefix_choices("C-x t");
    assert_eq!(
        tabs.iter()
            .map(|choice| choice.key.as_str())
            .collect::<Vec<_>>(),
        [
            "0", "2", "M", "O", "R", "RET", "TAB", "U", "g", "m", "o", "p", "r", "u"
        ],
        "the tab prefix lists its fourteen next chords once each"
    );
    assert_eq!(tabs[2].command, "tab-reparent");
    assert_eq!(tabs[5].command, "tab-switch");
    assert_eq!(tabs[10].command, "tab-next");
    assert!(
        snapshot.prefix_choices("g").is_empty(),
        "a command has nothing under it"
    );
}

#[test]
fn a_which_key_delay_longer_than_the_core_allows_is_refused() {
    let mut snapshot = checked_fixture();
    snapshot.which_key.delay_ms = 5001;
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::BadWhichKeyDelay(5001)),
        "the host does not draw a hint later than the core says it may"
    );
    snapshot.which_key.delay_ms = 5000;
    assert!(snapshot.check().is_ok(), "the bound itself is allowed");
}

#[test]
fn a_which_key_cap_outside_its_core_row_is_refused() {
    let mut snapshot = checked_fixture();
    snapshot.which_key.max_chars = 7;
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::BadWhichKeyLimit {
            field: "max-chars",
            value: 7,
            minimum: 8,
            maximum: 200,
        }),
        "the host does not draw a row cap the core's row refuses"
    );
    snapshot.which_key.max_chars = 8;
    snapshot.which_key.max_rows = 0;
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::BadWhichKeyLimit {
            field: "max-rows",
            value: 0,
            minimum: 1,
            maximum: 64,
        })
    );
    snapshot.which_key.max_rows = 12;
    snapshot.which_key.max_lines = 65;
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::BadWhichKeyLimit {
            field: "max-lines",
            value: 65,
            minimum: 1,
            maximum: 64,
        })
    );
    snapshot.which_key.max_lines = 64;
    assert!(
        snapshot.check().is_ok(),
        "the bounds themselves are allowed"
    );
}

#[test]
fn a_snapshot_carries_the_which_key_drawing_caps() {
    let snapshot = Snapshot::from_json(
        r#"{"mode":"normal","bindings":{},"prefixes":[],"passthrough":[],"leader":"ESC","which-key":{"enabled":true,"delay-ms":100,"max-chars":40,"max-rows":3,"max-lines":5}}"#,
    )
    .expect("a snapshot with explicit caps decodes");
    assert_eq!(snapshot.which_key.max_chars, 40);
    assert_eq!(snapshot.which_key.max_rows, 3);
    assert_eq!(snapshot.which_key.max_lines, 5);
}

#[test]
fn every_sequence_the_core_spelled_is_spelled_the_same_here() {
    // The whole point: the snapshot is a map keyed by strings, so this side has to be
    // able to write the key.  If the two grammars ever drifted, every binding would
    // still *decode* and none of them would ever be found.
    let snapshot = checked_fixture();
    let mut sequences: Vec<&String> = snapshot.bindings.keys().collect();
    sequences.extend(snapshot.prefixes.iter());
    sequences.extend(snapshot.passthrough.iter());
    for sequence in sequences {
        for spelling in sequence.split(' ') {
            let chord = Chord::parse(spelling)
                .unwrap_or_else(|error| panic!("{spelling:?} is not a chord here: {error}"));
            assert_eq!(
                chord.canonical(),
                spelling,
                "{spelling:?} is how the core spells it and {chord:?} is how this side does"
            );
        }
    }
}

#[test]
fn the_router_runs_the_command_the_core_bound() {
    let mut router = Router::new(checked_fixture()).expect("the fixture is a snapshot");
    assert_eq!(router.mode(), EngineMode::Normal);
    assert_eq!(
        router.route(Focus::Engine, &control_x()),
        Route::Prefix {
            sequence: "C-x".to_owned()
        }
    );
    assert_eq!(
        router.route(Focus::Engine, &Chord::new(Key::Char('f')).with_control()),
        Route::Command {
            sequence: "C-x C-f".to_owned(),
            command: "open".to_owned()
        },
        "the fixture's C-x C-f is open, and the router found it"
    );
    assert_eq!(
        router.route(Focus::Engine, &Chord::new(Key::Char('g'))),
        Route::Command {
            sequence: "g".to_owned(),
            command: "reload".to_owned()
        },
        "an unmodified chord is a binding too, and this one is reload"
    );
    assert_eq!(
        router.route(Focus::Engine, &Chord::new(Key::Char('r')).with_control()),
        Route::Command {
            sequence: "C-r".to_owned(),
            command: "find-in-page-backward".to_owned()
        },
        "C-r opens the find prompt in reverse"
    );
    assert_eq!(
        router.route(Focus::Engine, &Chord::new(Key::Up).with_shift()),
        Route::Command {
            sequence: "S-UP".to_owned(),
            command: "windmove-up".to_owned()
        },
        "Shift-Up moves focus to the pane above"
    );
    assert_eq!(
        router.route(Focus::Engine, &control_x()),
        Route::Prefix {
            sequence: "C-x".to_owned()
        }
    );
    assert_eq!(
        router.route(Focus::Engine, &Chord::new(Key::Char('t'))),
        Route::Prefix {
            sequence: "C-x t".to_owned()
        },
        "the tab tree is a second prefix under the first"
    );
    assert_eq!(
        router.route(Focus::Engine, &Chord::new(Key::Char('o'))),
        Route::Command {
            sequence: "C-x t o".to_owned(),
            command: "tab-next".to_owned()
        },
        "and a chord after it is a tab command"
    );
}

#[test]
fn a_snapshot_whose_prefix_list_lies_is_refused() {
    let mut snapshot = checked_fixture();
    snapshot.prefixes.clear();
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::MissingPrefix("C-c".to_owned())),
        "the host would route the first half of C-c h to the page"
    );
    let mut snapshot = checked_fixture();
    snapshot.prefixes.push("M-g".to_owned());
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::UnexpectedPrefix("M-g".to_owned())),
        "the host would wait for a sequence no binding can finish"
    );
}

#[test]
fn a_snapshot_that_would_leave_the_host_guessing_is_refused() {
    let mut snapshot = checked_fixture();
    snapshot
        .bindings
        .insert("C-x".to_owned(), "reload".to_owned());
    // The longer sequence named in the error is whichever the check saw first,
    // which depends on the fixture's bindings; the prefix is the property.
    match snapshot.check() {
        Err(SnapshotError::Ambiguous { prefix, longer }) => {
            assert_eq!(prefix, "C-x");
            assert!(
                longer.starts_with("C-x "),
                "the longer sequence is under the ambiguous prefix, got {longer}"
            );
        }
        other => panic!(
            "a chord that is both bound and a prefix cannot be routed without a timeout the host does not have: {other:?}"
        ),
    }
}

#[test]
fn a_snapshot_with_one_key_and_two_owners_is_refused() {
    let mut snapshot = checked_fixture();
    snapshot.passthrough.push("C-x C-c".to_owned());
    assert!(
        matches!(snapshot.check(), Err(SnapshotError::BadPassthrough { .. })),
        "a passthrough is one chord, and a sequence is refused by the grammar before the binding is even looked at"
    );
    let mut snapshot = checked_fixture();
    snapshot
        .bindings
        .insert("C-z".to_owned(), "reload".to_owned());
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::BoundPassthrough("C-z".to_owned())),
        "a chord cannot be both the browser's and the page's"
    );
}

#[test]
fn a_snapshot_naming_a_mode_nobody_routes_is_refused() {
    let mut snapshot = checked_fixture();
    snapshot.mode = "visual".to_owned();
    assert_eq!(
        snapshot.check(),
        Err(SnapshotError::UnknownMode("visual".to_owned())),
        "the routing table has three engine modes and no fourth"
    );
    let mut snapshot = checked_fixture();
    snapshot.leader = "C-x ESC".to_owned();
    assert!(matches!(
        snapshot.check(),
        Err(SnapshotError::BadLeader { .. })
    ));
}

#[test]
fn an_unknown_field_is_ignored_so_a_newer_core_stays_loadable() {
    // The IPC's envelope rule, applied to the same kind of value: unknown fields
    // are ignored and unknown *values* are errors.
    let text = fixture().replace(
        "\"leader\":\"ESC\"",
        "\"leader\":\"ESC\",\"visual-mode\":{\"hints\":true}",
    );
    let snapshot = Snapshot::from_json(&text).expect("an extra field is not a disagreement");
    assert_eq!(snapshot.leader, "ESC");
}

#[test]
fn a_chord_is_parsed_the_way_the_core_spells_one() {
    assert_eq!(
        Chord::parse("C-x").map(|chord| chord.canonical()),
        Ok("C-x".to_owned())
    );
    assert_eq!(
        Chord::parse("m-c-x").map(|chord| chord.canonical()),
        Ok("C-M-x".to_owned()),
        "modifiers are written in the order C, M, S whatever order they were parsed in"
    );
    assert_eq!(
        Chord::parse("C-return").map(|chord| chord.canonical()),
        Ok("C-RET".to_owned()),
        "a named key is upper case"
    );
    assert_eq!(
        Chord::parse("f12").map(|chord| chord.canonical()),
        Ok("F12".to_owned()),
        "a function key is a named key too"
    );
    assert!(
        Chord::parse("C-").is_err(),
        "modifiers and no key is not a chord"
    );
    assert!(
        Chord::parse("C-C-x").is_err(),
        "one modifier named twice cannot have two meanings"
    );
    assert!(
        Chord::parse("C-bogus").is_err(),
        "a key nobody can press is refused by name"
    );
}
