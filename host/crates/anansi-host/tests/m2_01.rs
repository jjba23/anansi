// anansi-host -- the prompt through the public API.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M2-01 at the host's door: a `prompt` snapshot applied by [`Browser`].
//!
//! The chrome's own tests assert what a prompt value looks like and how it is
//! drawn; this file proves the part a different crate can depend on: the core's
//! JSON snapshot becomes the prompt the chrome reads, with its rows, selection,
//! marks and preview intact, and a malformed snapshot leaves the previous one
//! alone. A prompt with no rows is open with no match, not closed.

use anansi_host::browser::Browser;
use anansi_ipc::{ErrorKind, EventName};
use serde_json::{Value, json};

fn snapshot(input: &str, rows: Value) -> Value {
    json!({
        "event": "prompt",
        "title": "Open URL",
        "input": input,
        "selected": 0,
        "rows": rows
    })
}

#[test]
fn a_core_prompt_becomes_the_value_the_chrome_draws() {
    let mut browser = Browser::new();
    assert!(
        browser.prompt().is_none(),
        "no prompt before the core states one"
    );

    browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Open URL",
                "input": "code",
                "selected": 1,
                "rows": [
                    {
                        "id": "bookmark-1",
                        "title": "Codeberg",
                        "detail": "forge",
                        "marked": true,
                        "attributes": { "kind": "bookmark" }
                    },
                    { "id": "history-1", "title": "Code" }
                ],
                "preview": "https://codeberg.org/"
            }),
        )
        .expect("a well-formed prompt is applied");

    let prompt = browser.prompt().expect("the prompt is open");
    assert_eq!(prompt.title(), "Open URL");
    assert_eq!(prompt.input(), "code");
    assert_eq!(prompt.selected(), 1);
    assert_eq!(prompt.preview(), Some("https://codeberg.org/"));
    assert_eq!(prompt.rows().len(), 2);
    assert_eq!(prompt.rows()[0].id(), "bookmark-1");
    assert_eq!(prompt.rows()[0].title(), "Codeberg");
    assert_eq!(prompt.rows()[0].detail(), "forge");
    assert!(prompt.rows()[0].marked());
    assert_eq!(
        prompt.rows()[0]
            .attributes()
            .get("kind")
            .map(String::as_str),
        Some("bookmark")
    );
    assert!(!prompt.rows()[1].marked());
}

#[test]
fn an_empty_prompt_is_open_and_a_malformed_one_changes_nothing() {
    let mut browser = Browser::new();
    browser
        .apply_event(
            EventName::Prompt,
            &snapshot("kept", json!([{ "id": "kept", "title": "Kept" }])),
        )
        .expect("the first prompt is applied");

    browser
        .apply_event(EventName::Prompt, &snapshot("nothing", json!([])))
        .expect("an open prompt may have no matching rows");
    let prompt = browser.prompt().expect("the prompt stayed open");
    assert_eq!(prompt.input(), "nothing");
    assert!(prompt.rows().is_empty());

    let refusal = browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Open URL",
                "input": "bad",
                "selected": -1,
                "rows": []
            }),
        )
        .expect_err("a negative selection is not the schema's prompt");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert!(
        refusal.message.contains("prompt"),
        "the refusal names the event, got {:?}",
        refusal.message
    );

    let prompt = browser.prompt().expect("a refusal leaves the prompt alone");
    assert_eq!(prompt.input(), "nothing");
    assert!(prompt.rows().is_empty());
}

#[test]
fn a_prompt_whose_title_or_selection_cannot_be_drawn_is_refused() {
    let mut browser = Browser::new();
    browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "",
                "input": "",
                "selected": 0,
                "rows": []
            }),
        )
        .expect_err("an empty title is not a prompt the chrome can name");

    let refusal = browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Open URL",
                "input": "",
                "selected": 2,
                "rows": [{ "id": "one", "title": "One" }]
            }),
        )
        .expect_err("a selection past the rows cannot be drawn");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert_eq!(
        refusal.reason.as_deref(),
        Some("selected"),
        "the refusal names the field, got {refusal:?}"
    );
    assert!(browser.prompt().is_none());
}

#[test]
fn two_rows_with_one_id_are_refused_by_the_host() {
    let mut browser = Browser::new();
    let refusal = browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Open URL",
                "input": "",
                "selected": 0,
                "rows": [
                    { "id": "same", "title": "One" },
                    { "id": "same", "title": "Two" }
                ]
            }),
        )
        .expect_err("a row id names one row");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert_eq!(refusal.reason.as_deref(), Some("rows"));
    assert!(browser.prompt().is_none());
}

#[test]
fn a_prompt_close_forgets_the_prompt_and_is_harmless_twice() {
    let mut browser = Browser::new();
    browser
        .apply_event(
            EventName::Prompt,
            &snapshot("open", json!([{ "id": "row", "title": "Row" }])),
        )
        .expect("the prompt is open");
    assert!(browser.prompt().is_some());

    browser
        .apply_event(EventName::PromptClose, &json!({ "event": "prompt.close" }))
        .expect("the core may close its prompt");
    assert!(
        browser.prompt().is_none(),
        "closing forgets the rows instead of leaving a stale prompt"
    );

    browser
        .apply_event(EventName::PromptClose, &json!({ "event": "prompt.close" }))
        .expect("closing a closed prompt is a no-op");
    assert!(browser.prompt().is_none());
}

#[test]
fn a_menu_prompt_keeps_its_style_and_anchor_and_needs_one() {
    let mut browser = Browser::new();
    let refusal = browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Context menu",
                "input": "",
                "selected": 0,
                "style": "menu",
                "rows": [{ "id": "context:reload", "title": "Reload" }]
            }),
        )
        .expect_err("a menu prompt without an anchor cannot open at a point");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert_eq!(refusal.reason.as_deref(), Some("anchor"));
    assert!(browser.prompt().is_none());

    let stray_anchor = browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Open URL",
                "input": "",
                "selected": 0,
                "anchor": { "x": 17, "y": 29 },
                "rows": [{ "id": "open:url", "title": "Open" }]
            }),
        )
        .expect_err("an ordinary prompt cannot carry a menu anchor");
    assert_eq!(stray_anchor.kind, ErrorKind::Malformed);
    assert_eq!(stray_anchor.reason.as_deref(), Some("anchor"));
    let negative_anchor = browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Context menu",
                "input": "",
                "selected": 0,
                "style": "menu",
                "anchor": { "x": -1, "y": 4 },
                "rows": [{ "id": "context:reload", "title": "Reload" }]
            }),
        )
        .expect_err("a menu anchor must be a non-negative frame point");
    assert_eq!(negative_anchor.kind, ErrorKind::Malformed);
    assert_eq!(negative_anchor.reason.as_deref(), Some("anchor"));
    assert_eq!(
        browser
            .apply_event(
                EventName::Prompt,
                &json!({
                    "event": "prompt",
                    "title": "Open URL",
                    "input": "",
                    "selected": 0,
                    "style": "prompt",
                    "anchor": { "x": 17, "y": 29 },
                    "rows": [{ "id": "open:url", "title": "Open" }]
                }),
            )
            .expect_err("a styled bottom prompt cannot carry an anchor either")
            .reason
            .as_deref(),
        Some("anchor")
    );
    assert!(browser.prompt().is_none());

    browser
        .apply_event(
            EventName::Prompt,
            &json!({
                "event": "prompt",
                "title": "Context menu",
                "input": "",
                "selected": 0,
                "style": "menu",
                "anchor": { "x": 17, "y": 29 },
                "rows": [{ "id": "context:reload", "title": "Reload" }]
            }),
        )
        .expect("a menu prompt with an anchor is accepted");
    let prompt = browser.prompt().expect("the menu is open");
    assert!(prompt.is_menu());
    let anchor = prompt.anchor().expect("the menu keeps its anchor");
    assert_eq!((anchor.x(), anchor.y()), (17, 29));
}
