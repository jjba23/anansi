// navigisto-host -- the two events the core sends, through the public API.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M1-01 at the host's door: `view.show` and `view.focus` applied by [`Browser`].
//!
//! The clauses this file proves are the ones a caller outside the crate can see:
//! that a core event naming a view this host does not have is refused as
//! `malformed` with a sentence that names the event, and that an event the host
//! *sends* is refused the same way rather than being applied backwards.  The
//! clauses about what reaches the display backend and the engine belong to the
//! unit tests inside `browser.rs`, where the engine can be named instead of read
//! from the environment (`NAVIGISTO_ENGINE` is not something a shared test process
//! may set, and is not something this file may depend on).
//!
//! Every case here is deterministic whatever engine the machine's environment
//! names, because none of them needs a view to exist: an event about a handle this
//! host never minted is refused before the engine is consulted at all.

use navigisto_host::browser::Browser;
use navigisto_ipc::{ErrorKind, EventName};
use serde_json::json;

/// A host with no view open, whatever engine this machine's environment names.
fn host() -> Browser {
    Browser::new()
}

#[test]
fn a_view_show_for_a_view_this_host_does_not_have_is_malformed() {
    let mut browser = host();
    assert_eq!(
        browser.view_count(),
        0,
        "a fresh host has no view, which is what makes the refusal below about the handle"
    );

    let refusal = browser
        .apply_event(
            EventName::ViewShow,
            &json!({ "view": "v7", "rect": [0, 0, 1280, 400] }),
        )
        .expect_err("this host never created v7");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert!(
        refusal.message.contains("view.show"),
        "the sentence must name the event it could not apply, got {:?}",
        refusal.message
    );
    assert!(
        refusal.message.contains("v7"),
        "the sentence must name the view it was about, got {:?}",
        refusal.message
    );
    assert_eq!(
        browser.view_rect("v7"),
        None,
        "a refused event places nothing"
    );
}

#[test]
fn a_view_focus_for_a_view_this_host_does_not_have_is_malformed() {
    let mut browser = host();
    let refusal = browser
        .apply_event(
            EventName::ViewFocus,
            &json!({ "view": "v7", "focused": true }),
        )
        .expect_err("this host never created v7");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert!(
        refusal.message.contains("view.focus"),
        "got {:?}",
        refusal.message
    );
    assert_eq!(browser.view_focused("v7"), None);
}

#[test]
fn a_rect_that_is_not_a_rectangle_is_refused_by_the_field_it_wronged() {
    let mut browser = host();
    // The handle is named first in the payload and the rect is still what is wrong:
    // a bad rectangle is a bad message whatever view it was about, so it is refused
    // before the view is looked up and the sentence says which component broke the
    // schema's rule.
    for rect in [
        json!([0, 0, 1280]),
        json!([0, 0, 1280, 400, 1]),
        json!([-1, 0, 1280, 400]),
        json!([0, 0, 0, 400]),
        json!([0, 0, 1280, 0]),
        json!([0, 0, 1280.5, 400]),
    ] {
        let refusal = browser
            .apply_event(EventName::ViewShow, &json!({ "view": "v7", "rect": rect }))
            .expect_err("that is not the schema's viewRect");
        assert_eq!(
            refusal.kind,
            ErrorKind::Malformed,
            "{rect} gave {refusal:?}"
        );
        assert!(
            refusal.message.contains("view.show"),
            "{rect} must be refused by an event-naming sentence, got {:?}",
            refusal.message
        );
    }
}

#[test]
fn an_event_only_the_host_sends_is_refused_rather_than_applied_backwards() {
    let mut browser = host();
    for name in [
        EventName::ViewLoadChanged,
        EventName::ViewTitleChanged,
        EventName::ViewUrlChanged,
    ] {
        assert_eq!(
            name.direction(),
            navigisto_ipc::EventDirection::HostToCore,
            "{name} is the host's to send, which is the whole reason this refuses"
        );
        let refusal = browser
            .apply_event(
                name,
                &json!({ "view": "v7", "url": "https://example.org/" }),
            )
            .expect_err("the host does not apply the events it reports");
        assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
        assert!(
            refusal.message.contains(name.as_str()),
            "the sentence must name {name}, got {:?}",
            refusal.message
        );
    }
}

#[test]
fn a_focused_that_is_not_a_boolean_is_refused() {
    let mut browser = host();
    for payload in [
        json!({ "view": "v7", "focused": "true" }),
        json!({ "view": "v7" }),
    ] {
        let refusal = browser
            .apply_event(EventName::ViewFocus, &payload)
            .expect_err("focused is a boolean and the schema says so");
        assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
        assert!(
            refusal.message.contains("view.focus"),
            "got {:?}",
            refusal.message
        );
    }
}
