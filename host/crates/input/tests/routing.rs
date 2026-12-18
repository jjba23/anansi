// anansi-input -- README.md, the key routing's routing table, as a table.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Every row of the key routing's routing table, asserted.
//!
//! The milestone's *done when* is "a routing test table passes for every row", and
//! this file is that table: one test per row, plus the prefix and scheme state
//! that the rows imply.  The snapshot is built in memory rather than decoded, because what is
//! being proved here is the *table* -- the decoding is `tests/snapshot.rs`'s subject
//! -- and a test that failed because a fixture moved would hide which of the two had
//! broken.

use std::collections::BTreeMap;

use anansi_input::{Chord, EngineMode, Focus, Key, Route, Router, Snapshot, WhichKeySettings};

/// The emacs scheme's snapshot, in the shape the core compiles: two bindings behind
/// `C-x`, one passthrough, and `ESC` as the leader.
fn normal() -> Snapshot {
    Snapshot {
        mode: "normal".to_owned(),
        bindings: BTreeMap::from([
            ("C-x C-c".to_owned(), "quit".to_owned()),
            ("C-x C-f".to_owned(), "open-url".to_owned()),
        ]),
        prefixes: vec!["C-x".to_owned()],
        passthrough: vec!["C-z".to_owned()],
        leader: "ESC".to_owned(),
        which_key: WhichKeySettings::default(),
    }
}

/// An `insert` snapshot: no bindings, no prefixes and no passthrough list,
/// because in an insert mode the grammar is the page's.
fn insert() -> Snapshot {
    Snapshot {
        mode: "insert".to_owned(),
        bindings: BTreeMap::new(),
        prefixes: Vec::new(),
        passthrough: Vec::new(),
        leader: "ESC".to_owned(),
        which_key: WhichKeySettings::default(),
    }
}

/// The vi scheme's normal map, in the shape the core compiles: a handful of its
/// letters, `i' entering insert, and `ESC' as the leader.
fn vi_normal() -> Snapshot {
    Snapshot {
        mode: "normal".to_owned(),
        bindings: BTreeMap::from([
            ("/".to_owned(), "find-in-page".to_owned()),
            ("h".to_owned(), "back".to_owned()),
            ("i".to_owned(), "insert-mode".to_owned()),
            ("j".to_owned(), "tab-next".to_owned()),
        ]),
        prefixes: Vec::new(),
        passthrough: Vec::new(),
        leader: "ESC".to_owned(),
        which_key: WhichKeySettings::default(),
    }
}

/// An insert snapshot for the vi scheme: the same page grammar, under the mode
/// `i' enters.
fn vi_insert() -> Snapshot {
    Snapshot {
        mode: "insert".to_owned(),
        bindings: BTreeMap::new(),
        prefixes: Vec::new(),
        passthrough: Vec::new(),
        leader: "ESC".to_owned(),
        which_key: WhichKeySettings::default(),
    }
}

/// A `passthrough` snapshot, for the row that is almost the same as `insert` and is
/// kept separate because the table keeps it separate.
fn passthrough() -> Snapshot {
    Snapshot {
        mode: "passthrough".to_owned(),
        bindings: BTreeMap::new(),
        prefixes: Vec::new(),
        passthrough: Vec::new(),
        leader: "ESC".to_owned(),
        which_key: WhichKeySettings::default(),
    }
}

/// A router over `snapshot`, with no prefix half-typed.
fn router(snapshot: Snapshot) -> Router {
    Router::new(snapshot).expect("the test's own snapshot is well formed")
}

/// `C-x`.
fn control_x() -> Chord {
    Chord::new(Key::Char('x')).with_control()
}

/// `f`.
fn plain_f() -> Chord {
    Chord::new(Key::Char('f'))
}

/// `C-c`.
fn control_c() -> Chord {
    Chord::new(Key::Char('c')).with_control()
}

/// `ESC`.
fn escape() -> Chord {
    Chord::new(Key::Esc)
}

/// `C-g`.
fn control_g() -> Chord {
    Chord::new(Key::Char('g')).with_control()
}

/// `z`.
fn plain_z() -> Chord {
    Chord::new(Key::Char('z'))
}

/// `/`.
fn slash() -> Chord {
    Chord::new(Key::Char('/'))
}

/// `h`.
fn plain_h() -> Chord {
    Chord::new(Key::Char('h'))
}

/// `i`.
fn plain_i() -> Chord {
    Chord::new(Key::Char('i'))
}

#[test]
fn chrome_or_prompt_keeps_every_key() {
    // The key routing, row 1: "chrome/prompt | any | chrome -> core".  Every kind of
    // chord goes to the chrome, including the ones the engine's grammar binds: a
    // prompt's `C-x` is the prompt's, and a chrome that forwarded it would leave the
    // user typing into a page while looking at a prompt.
    let mut router = router(normal());
    for (chord, name) in [
        (control_x(), "C-x"),
        (control_c(), "C-c"),
        (plain_f(), "f"),
        (plain_z(), "C-z"),
        (escape(), "ESC"),
    ] {
        assert_eq!(
            router.route(Focus::Chrome, &chord),
            Route::Chrome,
            "the chrome kept {name} and did not consult the engine's grammar"
        );
    }
    assert_eq!(
        router.pending(),
        None,
        "a change of focus killed the prefix"
    );
}

#[test]
fn an_insert_mode_page_keeps_every_key_but_the_leader() {
    // The key routing, row 2: "engine, insert | any except the leader | engine directly".
    let mut router = router(insert());
    for (chord, name) in [
        (control_x(), "C-x"),
        (control_c(), "C-c"),
        (plain_f(), "f"),
        (plain_z(), "C-z"),
    ] {
        assert_eq!(
            router.route(Focus::Engine, &chord),
            Route::Engine,
            "{name} reached the page in an insert mode, which is where typing goes"
        );
    }
    assert_eq!(
        router.route(Focus::Engine, &escape()),
        Route::Leader,
        "the leader is the one chord the core gets in every engine mode"
    );
}

#[test]
fn a_normal_mode_bound_chord_is_the_cores() {
    // The key routing, row 3: "engine, normal | bound chord or prefix | core".
    let mut router = router(normal());
    assert_eq!(
        router.route(Focus::Engine, &control_x()),
        Route::Prefix {
            sequence: "C-x".to_owned()
        },
        "a prefix is the core's grammar half-typed, not a page key"
    );
    assert_eq!(
        router.route(Focus::Engine, &control_c()),
        Route::Command {
            sequence: "C-x C-c".to_owned(),
            command: "quit".to_owned()
        },
        "the second chord completes the sequence and names the command to run"
    );
    assert_eq!(
        router.pending(),
        None,
        "a finished sequence leaves no state"
    );
    assert_eq!(
        router.route(Focus::Engine, &control_x()),
        Route::Prefix {
            sequence: "C-x".to_owned()
        },
        "and the next sequence starts from the beginning"
    );
    assert_eq!(
        router.route(Focus::Engine, &plain_f()),
        Route::Engine,
        "a second chord that does not continue the prefix goes to the page"
    );
    assert_eq!(
        router.pending(),
        None,
        "and the abandoned prefix does not survive the key it lost"
    );
}

#[test]
fn a_normal_mode_unbound_chord_is_the_pages() {
    // The key routing, row 4: "engine, normal | unbound chord | engine directly".
    let mut router = router(normal());
    for (chord, name) in [(plain_f(), "f"), (plain_z(), "C-z")] {
        assert_eq!(
            router.route(Focus::Engine, &chord),
            Route::Engine,
            "{name} is not bound, and an unbound key belongs to the page"
        );
    }
    assert_eq!(
        router.route(Focus::Engine, &escape()),
        Route::Leader,
        "the leader reaches the core in normal mode too, as every-mode means"
    );
}

#[test]
fn a_passthrough_mode_page_keeps_every_key_but_the_leader() {
    // The key routing, row 5: "engine, passthrough | any except the leader | engine".
    let mut router = router(passthrough());
    for (chord, name) in [(control_x(), "C-x"), (plain_f(), "f")] {
        assert_eq!(
            router.route(Focus::Engine, &chord),
            Route::Engine,
            "{name} reached the page, which is what handing the keyboard over means"
        );
    }
    assert_eq!(
        router.route(Focus::Engine, &escape()),
        Route::Leader,
        "the leader still reaches the core, so a passthrough mode can be left"
    );
}

#[test]
fn a_pointer_or_wheel_event_is_always_the_engines() {
    // The key routing, row 6: "pointer/wheel over page | any | engine directly".
    for snapshot in [normal(), insert(), passthrough()] {
        let router = router(snapshot.clone());
        assert_eq!(
            router.pointer(),
            Route::Engine,
            "a click or a wheel turns in a page whatever the {} mode says",
            snapshot.mode
        );
    }
}

#[test]
fn the_mode_is_the_snapshots_and_not_the_routers_opinion() {
    // The same chord, two snapshots: this is what "mode-aware routing" means, and it
    // is why a router is built per snapshot instead of being told a mode per key.
    let mut normal_router = router(normal());
    let mut insert_router = router(insert());
    assert_eq!(normal_router.mode(), EngineMode::Normal);
    assert_eq!(insert_router.mode(), EngineMode::Insert);
    assert_eq!(
        normal_router.route(Focus::Engine, &control_x()),
        Route::Prefix {
            sequence: "C-x".to_owned()
        }
    );
    assert_eq!(
        insert_router.route(Focus::Engine, &control_x()),
        Route::Engine
    );
}

#[test]
fn the_vi_scheme_routes_its_letters_and_insert_gives_them_back() {
    // The table is not an emacs table with different spellings: the vi scheme's
    // normal letters are commands, `i' enters insert, and the same letters are the
    // page's once the core says the mode is insert.
    let mut normal = router(vi_normal());
    assert_eq!(
        normal.route(Focus::Engine, &plain_h()),
        Route::Command {
            sequence: "h".to_owned(),
            command: "back".to_owned()
        },
        "h walks the visit tree in the vi normal map"
    );
    assert_eq!(
        normal.route(Focus::Engine, &slash()),
        Route::Command {
            sequence: "/".to_owned(),
            command: "find-in-page".to_owned()
        },
        "slash starts the page search"
    );
    assert_eq!(
        normal.route(Focus::Engine, &plain_i()),
        Route::Command {
            sequence: "i".to_owned(),
            command: "insert-mode".to_owned()
        },
        "i is the command that changes the next snapshot's mode"
    );
    assert_eq!(
        normal.route(Focus::Engine, &escape()),
        Route::Leader,
        "the leader reaches the core in the vi normal map too"
    );

    let mut insert = router(vi_insert());
    assert_eq!(
        insert.route(Focus::Engine, &plain_h()),
        Route::Engine,
        "after i, h is a letter the page receives"
    );
    assert_eq!(
        insert.route(Focus::Engine, &escape()),
        Route::Leader,
        "and ESC still reaches the core, so the page is escapable"
    );
}

#[test]
fn control_g_cancels_a_pending_prefix_and_leaves_insert_modes() {
    let mut normal_router = router(normal());
    assert_eq!(
        normal_router.route(Focus::Engine, &control_x()),
        Route::Prefix {
            sequence: "C-x".to_owned()
        }
    );
    assert_eq!(
        normal_router.route(Focus::Engine, &control_g()),
        Route::Cancelled,
        "C-g aborts a half-typed prefix instead of sending the prefix to the page"
    );
    assert_eq!(
        normal_router.pending(),
        None,
        "the cancelled prefix is gone"
    );
    assert_eq!(
        normal_router.route(Focus::Engine, &control_g()),
        Route::Engine,
        "with no prefix pending and no C-g binding, C-g is the page's in normal mode"
    );
    for snapshot in [insert(), passthrough()] {
        let mut router = router(snapshot);
        assert_eq!(
            router.route(Focus::Engine, &control_g()),
            Route::Leader,
            "in insert and passthrough modes C-g reaches the core as the escape leader"
        );
    }
}

#[test]
fn a_cancelled_prefix_is_forgotten() {
    let mut router = router(normal());
    assert_eq!(
        router.route(Focus::Engine, &control_x()),
        Route::Prefix {
            sequence: "C-x".to_owned()
        }
    );
    router.cancel();
    assert_eq!(router.pending(), None, "cancel emptied the state");
    assert_eq!(
        router.route(Focus::Engine, &control_f()),
        Route::Engine,
        "and the next chord is routed as the beginning of a sequence, not as a continuation"
    );
}

/// `C-f`, which continues nothing in the emacs scheme.
fn control_f() -> Chord {
    Chord::new(Key::Char('f')).with_control()
}

#[test]
fn the_claimed_set_is_exactly_what_the_router_would_claim() {
    // The window's input method asks the same grammar "is this key the core's?" before
    // it hands a key to its composition.  That question is a preview and must not
    // mutate the pending prefix, and it must agree with `route` on every chord and in
    // every state, or the window and the host would disagree about who owns a key.
    let probes = [
        control_x(),
        control_c(),
        control_f(),
        control_g(),
        plain_f(),
        plain_z(),
        plain_h(),
        slash(),
        escape(),
    ];
    let check = |router: &Router, step: &str| {
        let claimed = router.claimed_next();
        for chord in &probes {
            let mut probe = router.clone();
            let route = probe.route(Focus::Engine, chord);
            let expected = !matches!(route, Route::Engine);
            assert_eq!(
                claimed.contains(&chord.canonical()),
                expected,
                "in mode {} with {step}, {} routed {route} but the claimed set said {expected}",
                router.mode(),
                chord.canonical()
            );
        }
    };

    for snapshot in [normal(), vi_normal(), insert(), passthrough()] {
        let has_prefix = !snapshot.prefixes.is_empty();
        let mut router = router(snapshot);
        let pending = router.pending().map(str::to_owned);
        let claimed = router.claimed_next();
        assert_eq!(
            router.pending().map(str::to_owned),
            pending,
            "asking what is claimed did not move the pending prefix"
        );
        assert!(
            claimed.contains(&"ESC".to_owned()),
            "the leader reaches the core in every mode and is therefore always claimed"
        );
        check(&router, "no prefix pending");

        // The emacs scheme's C-x opens a prefix: the next chord is the one the set
        // must describe, and a chord that does not continue it is the page's again.
        if has_prefix {
            assert_eq!(
                router.route(Focus::Engine, &control_x()),
                Route::Prefix {
                    sequence: "C-x".to_owned()
                }
            );
            let claimed = router.claimed_next();
            assert_eq!(
                router.pending(),
                Some("C-x"),
                "the preview did not forget the prefix the router is in"
            );
            assert!(claimed.contains(&"C-c".to_owned()));
            assert!(claimed.contains(&"C-f".to_owned()));
            assert!(
                claimed.contains(&"C-g".to_owned()),
                "C-g is claimed while a prefix is pending because it aborts the prefix"
            );
            check(&router, "the C-x prefix pending");
        }
    }
}
