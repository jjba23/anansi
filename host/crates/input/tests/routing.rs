// navigisto-input -- README.org, Section 5.4's routing table, as a table.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Every row of Section 5.4's routing table, asserted.
//!
//! The milestone's *done when* is "a routing test table passes for every row", and
//! this file is that table: six tests, one per row, plus the prefix state that the
//! rows imply.  The snapshot is built in memory rather than decoded, because what is
//! being proved here is the *table* -- the decoding is `tests/snapshot.rs`'s subject
//! -- and a test that failed because a fixture moved would hide which of the two had
//! broken.

use std::collections::BTreeMap;

use navigisto_input::{Chord, EngineMode, Focus, Key, Route, Router, Snapshot};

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
    }
}

/// An `insert` snapshot: no bindings and no prefixes, because in an insert mode the
/// grammar is the page's.
fn insert() -> Snapshot {
    Snapshot {
        mode: "insert".to_owned(),
        bindings: BTreeMap::new(),
        prefixes: Vec::new(),
        passthrough: vec!["C-z".to_owned()],
        leader: "ESC".to_owned(),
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

/// `z`.
fn plain_z() -> Chord {
    Chord::new(Key::Char('z'))
}

#[test]
fn chrome_or_prompt_keeps_every_key() {
    // Section 5.4, row 1: "chrome/prompt | any | chrome -> core".  Every kind of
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
    // Section 5.4, row 2: "engine, insert | any except the leader | engine directly".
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
    // Section 5.4, row 3: "engine, normal | bound chord or prefix | core".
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
    // Section 5.4, row 4: "engine, normal | unbound chord | engine directly".
    let mut router = router(normal());
    for (chord, name) in [(plain_f(), "f"), (plain_z(), "C-z"), (escape(), "ESC")] {
        assert_eq!(
            router.route(Focus::Engine, &chord),
            Route::Engine,
            "{name} is not bound, and an unbound key belongs to the page"
        );
    }
}

#[test]
fn a_passthrough_mode_page_keeps_every_key_but_the_leader() {
    // Section 5.4, row 5: "engine, passthrough | any except the leader | engine".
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
    // Section 5.4, row 6: "pointer/wheel over page | any | engine directly".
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
