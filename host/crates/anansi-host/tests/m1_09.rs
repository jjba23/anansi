// anansi-host -- the tab strip through the public API.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M1-09 at the host's door: a `tab.strip` snapshot applied by [`Browser`].
//!
//! The unit tests inside `browser.rs` share the crate's private window sink and
//! fake engine.  This file proves the part a different crate can depend on: the
//! core's JSON snapshot becomes the strip value the chrome reads, with the order,
//! activity, pin and depth the core stated and none of them decided here.  It also
//! pins the two monotonicity rules a coalescible snapshot needs -- equal revisions
//! name the same strip, and a snapshot never goes backwards -- through the public
//! event door rather than a private setter.

use anansi_chrome::TabLifecycle;
use anansi_host::browser::Browser;
use anansi_ipc::{ErrorKind, EventDirection, EventName};
use serde_json::{Value, json};

fn snapshot(revision: u64, tabs: Value) -> Value {
    json!({ "event": "tab.strip", "revision": revision, "tabs": tabs })
}

fn host() -> Browser {
    Browser::new()
}

#[test]
fn a_core_strip_becomes_the_rows_the_chrome_draws() {
    let mut browser = host();
    assert_eq!(browser.strip().revision(), 0);
    assert!(browser.strip().rows().is_empty());

    browser
        .apply_event(
            EventName::TabStrip,
            &snapshot(
                4,
                json!([
                    { "id": 1, "title": "Docs", "active": false, "pinned": true, "depth": 0 },
                    { "id": 2, "title": "Child", "active": true, "pinned": false, "depth": 1 }
                ]),
            ),
        )
        .expect("a well-formed tab.strip is applied");

    let strip = browser.strip();
    assert_eq!(strip.revision(), 4);
    assert_eq!(strip.rows().len(), 2);
    assert_eq!(strip.rows()[0].id(), 1);
    assert_eq!(strip.rows()[0].title(), "Docs");
    assert!(strip.rows()[0].pinned());
    assert!(!strip.rows()[0].active());
    assert_eq!(strip.rows()[1].id(), 2);
    assert_eq!(strip.rows()[1].depth(), 1);
    assert!(strip.rows()[1].active());
    assert!(!strip.rows()[1].pinned());
}

#[test]
fn equal_revisions_name_one_strip_and_never_go_backwards() {
    let mut browser = host();
    let current = snapshot(
        7,
        json!([
            { "id": 1, "title": "A", "active": true, "pinned": false, "depth": 0 },
            { "id": 2, "title": "B", "active": false, "pinned": false, "depth": 0 }
        ]),
    );
    browser
        .apply_event(EventName::TabStrip, &current)
        .expect("the first snapshot is applied");

    browser
        .apply_event(EventName::TabStrip, &current)
        .expect("the same revision with the same rows is an unchanged strip");

    let contradiction = snapshot(
        7,
        json!([{ "id": 1, "title": "A", "active": true, "pinned": false, "depth": 0 }]),
    );
    let refusal = browser
        .apply_event(EventName::TabStrip, &contradiction)
        .expect_err("equal revisions cannot name different strips");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert!(
        refusal.message.contains("tab.strip") && refusal.message.contains("7"),
        "the sentence names the event and revision, got {:?}",
        refusal.message
    );

    let older = snapshot(
        6,
        json!([{ "id": 9, "title": "Old", "active": true, "pinned": false, "depth": 0 }]),
    );
    let refusal = browser
        .apply_event(EventName::TabStrip, &older)
        .expect_err("a coalescible snapshot never goes backwards");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");

    let strip = browser.strip();
    assert_eq!(
        strip.revision(),
        7,
        "a refused snapshot leaves the strip alone"
    );
    assert_eq!(strip.rows().len(), 2);
    assert_eq!(strip.rows()[1].title(), "B");
}

#[test]
fn a_row_outside_a_group_reads_null_and_refuses_false() {
    // The schema's `group-id` is an integer or null.  A row outside a group
    // carries `null`; a `false` there -- which is what a `#f` in the Guile core
    // becomes on the wire -- was the message that disconnected the core on the
    // first strip a page's title touched, so both halves are pinned here.
    let mut browser = host();
    browser
        .apply_event(
            EventName::TabStrip,
            &snapshot(
                1,
                json!([
                    { "id": 1, "title": "Alone", "active": true, "pinned": false, "depth": 0,
                      "kind": "tab", "collapsed": false, "has-children": false, "color": "",
                      "group-id": null, "group-name": "", "group-color": "" },
                    { "id": 2, "title": "Work", "active": false, "pinned": false, "depth": 0,
                      "kind": "group", "collapsed": false, "has-children": true, "color": "blue",
                      "group-id": 2, "group-name": "Work", "group-color": "blue" }
                ]),
            ),
        )
        .expect("a row outside a group carries null and the host reads the strip");
    assert_eq!(browser.strip().rows()[0].group_id(), None);
    assert_eq!(browser.strip().rows()[1].group_id(), Some(2));

    let refused = browser
        .apply_event(
            EventName::TabStrip,
            &snapshot(
                2,
                json!([{ "id": 1, "title": "Alone", "active": true, "pinned": false,
                         "depth": 0, "group-id": false }]),
            ),
        )
        .expect_err("false is not an integer or null");
    assert_eq!(refused.kind, ErrorKind::Malformed, "got {refused:?}");
    assert_eq!(
        browser.strip().rows().len(),
        2,
        "a refused snapshot leaves the strip alone"
    );
}

#[test]
fn a_malformed_strip_is_refused_and_changes_nothing() {
    let mut browser = host();
    browser
        .apply_event(
            EventName::TabStrip,
            &snapshot(
                2,
                json!([{ "id": 1, "title": "Kept", "active": true, "pinned": false, "depth": 0 }]),
            ),
        )
        .expect("the good snapshot is applied");

    for tabs in [
        json!("not an array"),
        json!([{ "id": 1, "title": "Missing fields" }]),
        json!([{ "id": 1, "title": "Bad depth", "active": true, "pinned": false, "depth": -1 }]),
    ] {
        let refusal = browser
            .apply_event(EventName::TabStrip, &snapshot(3, tabs.clone()))
            .expect_err("that is not the schema's tab.strip");
        assert_eq!(
            refusal.kind,
            ErrorKind::Malformed,
            "{tabs} gave {refusal:?}"
        );
        assert!(
            refusal.message.contains("tab.strip") || refusal.message.contains("tabs"),
            "the refusal names the event or the component that was wrong, got {:?}",
            refusal.message
        );
    }

    assert_eq!(browser.strip().revision(), 2);
    assert_eq!(browser.strip().rows().len(), 1);
    assert_eq!(browser.strip().rows()[0].title(), "Kept");
}

#[test]
fn a_lifecycle_reaches_the_row_and_an_old_strip_defaults_to_live() {
    let mut browser = host();
    browser
        .apply_event(
            EventName::TabStrip,
            &snapshot(
                8,
                json!([
                    { "id": 1, "title": "Kept", "active": false, "pinned": false, "depth": 0, "lifecycle": "unloaded" },
                    { "id": 2, "title": "Dead", "active": false, "pinned": false, "depth": 0, "lifecycle": "crashed" },
                    { "id": 3, "title": "Old", "active": true, "pinned": false, "depth": 0 }
                ]),
            ),
        )
        .expect("the lifecycle field is the schema's");

    assert_eq!(
        browser.strip().rows()[0].lifecycle(),
        TabLifecycle::Unloaded
    );
    assert_eq!(browser.strip().rows()[1].lifecycle(), TabLifecycle::Crashed);
    assert_eq!(
        browser.strip().rows()[2].lifecycle(),
        TabLifecycle::Live,
        "a row from a core built before the field is live, not unloaded"
    );
}

#[test]
fn the_tab_strip_is_the_cores_event_not_one_the_host_sends() {
    assert_eq!(
        EventName::TabStrip.direction(),
        EventDirection::CoreToHost,
        "the core owns tab order and activity, so the host only applies the strip"
    );
}
