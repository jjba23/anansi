// anansi-chrome -- the state tests: what a mode line says, and when two states differ.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The state half of M0-08's acceptance: the mode line built from `(url, title, load)`
//! has the spans this crate claims, and two states built from the same facts are the same
//! state.
//!
//! It is asserted directly and not through a backend, because the claim is about the
//! *value*: a state that lost a span (probe (b) of the task) must fail here even if some
//! renderer happened to draw something plausible.  What a backend then does with the spans
//! is the headless backend's business (`tests/repaint.rs`) and GTK's (`tests/native.rs`).

use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

use anansi_chrome::{
    ChromeLayout, ChromeState, Echo, EchoKind, Interface, ModeLine, NavButtonPlacement, Prompt,
    PromptRow, Span, SpanRole, StripPosition, WhichKey, WhichKeyRow,
};
use anansi_view::LoadState;

/// The facts every test in this file starts from.
const URL: &str = "https://example.org/";
const TITLE: &str = "Example Domain";

/// The state built from [`URL`], [`TITLE`] and a finished load.
fn finished() -> ChromeState {
    ChromeState::mode_line(URL, TITLE, LoadState::Finished)
}

/// A value's hash, so that equality and hashing can both be asserted.
fn hash_of<T: Hash>(value: &T) -> u64 {
    let mut hasher = DefaultHasher::new();
    value.hash(&mut hasher);
    hasher.finish()
}

#[test]
fn a_chrome_layout_is_part_of_the_state_and_crosses_the_wire() {
    let browser = finished();
    assert_eq!(browser.layout(), ChromeLayout::default());
    assert_eq!(browser.layout().interface(), Interface::Browser);
    assert_eq!(browser.layout().strip_position(), StripPosition::Horizontal);
    assert_eq!(browser.layout().strip_width(), 20);

    let emacs = ChromeLayout::new(Interface::Emacs, StripPosition::Left, 28, 40, "x");
    let styled = browser.clone().with_layout(emacs.clone());
    assert_eq!(styled.layout(), emacs);
    assert_ne!(
        styled, browser,
        "a different arrangement is a visible change"
    );
    assert_eq!(emacs.strip_title_max_chars(), 40);
    assert_eq!(emacs.strip_close_glyph(), "x");

    let wire = serde_json::to_string(&styled).expect("chrome state is JSON");
    assert!(wire.contains(
        "\"layout\":{\"interface\":\"emacs\",\"strip-position\":\"left\",\"strip-width\":28,\"strip-title-max-chars\":40,\"strip-close-glyph\":\"x\"}"
    ));
    let back: ChromeState = serde_json::from_str(&wire).expect("the state reads back whole");
    assert_eq!(back, styled);

    // A state from before `chrome.layout` has no layout field, and draws the
    // browser arrangement instead of failing.
    let older: ChromeState =
        serde_json::from_str(r#"{"mode_line":{"spans":[]},"echo":{"kind":"none","spans":[]}}"#)
            .expect("a state without a layout is readable");
    assert_eq!(older.layout(), ChromeLayout::default());
}

#[test]
fn a_layout_can_place_the_back_and_forward_buttons() {
    let plain = finished();
    assert_eq!(
        plain.layout().back_button(),
        NavButtonPlacement::Off,
        "no button is drawn until the core places one"
    );
    assert_eq!(plain.layout().forward_button(), NavButtonPlacement::Off);

    let placed = ChromeLayout::default()
        .with_back_button(NavButtonPlacement::StripStart)
        .with_forward_button(NavButtonPlacement::ModeLineEnd);
    assert_eq!(placed.back_button(), NavButtonPlacement::StripStart);
    assert_eq!(placed.forward_button(), NavButtonPlacement::ModeLineEnd);
    let state = plain.clone().with_layout(placed.clone());
    let wire = serde_json::to_string(&state).expect("chrome state is JSON");
    assert!(
        wire.contains("\"back-button\":\"strip-start\""),
        "the back placement is on the wire: {wire}"
    );
    assert!(
        wire.contains("\"forward-button\":\"mode-line-end\""),
        "the forward placement is on the wire: {wire}"
    );
    let back: ChromeState = serde_json::from_str(&wire).expect("the state reads back whole");
    assert_eq!(back, state);

    // A layout that leaves both buttons off keeps the older wire shape byte for
    // byte, so a core before the rows and a configured-off one are one state.
    let plain_wire = serde_json::to_string(&plain).expect("chrome state is JSON");
    assert!(!plain_wire.contains("back-button"));
    assert!(!plain_wire.contains("forward-button"));
}

#[test]
fn nav_button_placements_round_trip_by_name() {
    for placement in [
        NavButtonPlacement::Off,
        NavButtonPlacement::StripStart,
        NavButtonPlacement::StripEnd,
        NavButtonPlacement::ModeLineStart,
        NavButtonPlacement::ModeLineEnd,
        NavButtonPlacement::EchoStart,
        NavButtonPlacement::EchoEnd,
    ] {
        let json = serde_json::to_string(&placement).expect("a placement is JSON");
        assert_eq!(json, format!("\"{}\"", placement.name()));
        let back: NavButtonPlacement = serde_json::from_str(&json).expect("and reads back");
        assert_eq!(back, placement);
    }
}

#[test]
fn a_which_key_panel_is_part_of_the_state_and_changes_it() {
    let plain = finished();
    assert!(plain.which_key().is_none(), "no prefix is pending yet");
    let panel = WhichKey::new(
        "C-x",
        vec![
            WhichKeyRow::new("C-f", "open", false),
            WhichKeyRow::new("t", "", true),
        ],
    );
    assert_eq!(panel.max_chars(), 72);
    assert_eq!(panel.max_rows(), 12);
    assert_eq!(panel.max_lines(), 14);
    let capped = WhichKey::new("C-x", Vec::new()).with_limits(40, 3, 5);
    assert_eq!(
        (capped.max_chars(), capped.max_rows(), capped.max_lines()),
        (40, 3, 5)
    );
    let hinting = plain.clone().with_which_key(Some(panel.clone()));
    assert_eq!(hinting.which_key(), Some(&panel));
    assert_ne!(hinting, plain, "a hint is a visible state change");
    assert_eq!(
        hinting.clone().with_which_key(None),
        plain,
        "clearing the hint returns exactly the previous state"
    );
    assert!(hinting.which_key().expect("a panel").rows()[1].group());
}

#[test]
fn the_mode_line_has_the_three_spans_this_crate_claims() {
    let state = finished();

    assert_eq!(
        state.mode_line_spans(),
        [
            Span::new(SpanRole::Load, "finished"),
            Span::new(SpanRole::Title, TITLE),
            Span::new(SpanRole::Url, URL),
        ],
        "the mode line of a finished load is the load state, the title and the URL, in that order"
    );

    // The spans are asserted one by one as well, so a failure says *which* part of the
    // mode line moved instead of printing one long vector.
    let spans = state.mode_line_spans();
    assert_eq!(spans[0].role(), SpanRole::Load);
    assert_eq!(spans[0].text(), "finished");
    assert_eq!(spans[1].role(), SpanRole::Title);
    assert_eq!(spans[1].text(), TITLE);
    assert_eq!(spans[2].role(), SpanRole::Url);
    assert_eq!(spans[2].text(), URL);

    assert!(state.echo_spans().is_empty(), "nothing is echoed yet");
    assert_eq!(state.echo_kind(), EchoKind::None);
}

#[test]
fn every_load_state_is_shown_with_the_protocols_own_word() {
    for load in LoadState::ALL {
        let state = ChromeState::mode_line(URL, TITLE, load);
        let span = state
            .mode_line_spans()
            .iter()
            .find(|span| span.role() == SpanRole::Load)
            .expect("every mode line has a load span");
        assert_eq!(
            span.text(),
            load.name(),
            "the load span must use the protocol's spelling ({}), not a second vocabulary",
            load.name()
        );
    }
}

#[test]
fn two_states_from_the_same_facts_are_equal() {
    assert_eq!(
        finished(),
        finished(),
        "the same URL, title and load state must build the same state"
    );
    assert_eq!(
        hash_of(&finished()),
        hash_of(&finished()),
        "equal states must hash equally, so a state can be a map key without surprises"
    );
}

#[test]
fn a_changed_title_url_or_load_state_is_a_change() {
    let base = finished();

    assert_ne!(
        base,
        ChromeState::mode_line(URL, "Example", LoadState::Finished),
        "a changed title must be a change of state"
    );
    assert_ne!(
        base,
        ChromeState::mode_line("https://example.org/other", TITLE, LoadState::Finished),
        "a changed URL must be a change of state"
    );
    assert_ne!(
        base,
        ChromeState::mode_line(URL, TITLE, LoadState::Started),
        "a changed load state must be a change of state"
    );
    assert_ne!(
        base,
        ChromeState::mode_line(URL, TITLE, LoadState::Failed),
        "a failed load must be a change of state"
    );
}

#[test]
fn an_empty_title_is_a_title_of_length_zero_and_not_a_missing_span() {
    let untitled = ChromeState::mode_line(URL, "", LoadState::Finished);

    assert_eq!(
        untitled.mode_line_spans().len(),
        3,
        "all three spans are always present, so that a title becoming empty is a change"
    );
    assert_eq!(untitled.mode_line_spans()[1].role(), SpanRole::Title);
    assert_eq!(untitled.mode_line_spans()[1].text(), "");
    assert_ne!(
        untitled,
        ChromeState::mode_line(URL, "late title", LoadState::Finished),
        "a page that sets its title after the load finished is a repaint"
    );
}

#[test]
fn an_empty_echo_line_does_not_change_the_comparison_when_nothing_else_does() {
    let base = finished();

    // An echo built from no text is "nothing echoed", however it was asked for: the
    // normalisation is what keeps the comparison meaning "the frame differs".
    assert_eq!(base, base.clone().with_message(""));
    assert_eq!(base, base.clone().with_error(""));
    assert_eq!(
        base,
        base.clone().with_echo(Echo::new(EchoKind::Message, ""))
    );
    assert_eq!(base, base.clone().with_echo(Echo::nothing()));
    assert_eq!(
        base,
        ChromeState::from_parts(
            ModeLine::from_facts(URL, TITLE, LoadState::Finished),
            Echo::nothing()
        ),
        "building the echo area explicitly must not make a second spelling of 'nothing'"
    );
}

#[test]
fn an_echoed_message_and_an_echoed_error_are_different_states() {
    let message = finished().with_message("saved");
    let error = finished().with_error("saved");

    assert_ne!(
        message, error,
        "the same text read as a message and as an error is two pictures"
    );
    assert_eq!(message.echo_kind(), EchoKind::Message);
    assert_eq!(error.echo_kind(), EchoKind::Error);
    assert_eq!(
        message.echo_spans(),
        [Span::new(SpanRole::Echo, "saved")],
        "an echoed line is one span of role Echo, and the kind says how to read it"
    );
    assert_eq!(message.echo().text(), "saved");
    assert_eq!(error.echo().text(), "saved");
    assert_ne!(*message.echo(), Echo::nothing());
}

#[test]
fn the_mode_line_can_grow_a_span_without_a_new_constructor() {
    // M1-01 adds the mode name; the row already has the operation it needs, and the state
    // it produces is still one comparable value.
    let mode_line = ModeLine::from_facts(URL, TITLE, LoadState::Finished)
        .with(Span::new(SpanRole::Mode, "normal"));
    let state = ChromeState::from_parts(mode_line.clone(), Echo::nothing());

    assert_eq!(state.mode_line_spans().len(), 4);
    assert_eq!(state.mode_line_spans()[3].text(), "normal");
    assert_eq!(
        state,
        ChromeState::from_parts(mode_line, Echo::nothing()),
        "the same dropped-in span is the same state"
    );
    assert!(ModeLine::empty().is_empty());
}

/// A prompt with one marked row and a preview, with every field the chrome can
/// draw exercised.
fn prompt() -> Prompt {
    Prompt::new(
        "Open URL",
        "codeberg",
        1,
        vec![
            PromptRow::new("1", "Codeberg")
                .with_detail("a forge")
                .with_annotation("history")
                .with_attribute("source", "history"),
            PromptRow::new("2", "Codeberg Docs")
                .with_detail("documentation")
                .with_marked(true),
        ],
    )
    .with_total(7)
    .with_preview("https://codeberg.org/")
}

#[test]
fn a_prompt_is_a_value_and_its_fields_are_the_cores() {
    let value = prompt();

    assert_eq!(value.title(), "Open URL");
    assert_eq!(value.input(), "codeberg");
    assert_eq!(value.selected(), 1);
    assert_eq!(value.rows().len(), 2);
    assert_eq!(value.rows()[0].id(), "1");
    assert_eq!(value.rows()[0].title(), "Codeberg");
    assert_eq!(value.rows()[0].detail(), "a forge");
    assert_eq!(value.rows()[0].annotation(), "history");
    assert_eq!(value.total(), 7);
    assert_eq!(
        value.rows()[0]
            .attributes()
            .get("source")
            .map(String::as_str),
        Some("history")
    );
    assert!(!value.rows()[0].marked());
    assert!(value.rows()[1].marked());
    assert_eq!(value.preview(), Some("https://codeberg.org/"));

    // Two prompts built from the same snapshots are the same state, hash
    // included: a host can compare and cache a prompt without a widget.
    assert_eq!(value, prompt());
    assert_eq!(hash_of(&value), hash_of(&prompt()));
    assert_ne!(value, value.clone().with_preview("https://example.org/"));
}

#[test]
fn an_open_prompt_changes_the_chrome_state_and_a_closed_one_is_none() {
    let base = finished();
    assert_eq!(base.prompt(), None);

    let open = base.clone().with_prompt(Some(prompt()));
    assert_ne!(base, open);
    assert_eq!(open.prompt().map(Prompt::title), Some("Open URL"));
    assert_eq!(open.prompt(), Some(&prompt()));
    assert_ne!(hash_of(&base), hash_of(&open));

    // Closing the prompt returns to the exact state before it opened: an
    // absent prompt is one representation, not an empty prompt with different
    // equality.
    assert_eq!(open.with_prompt(None), base);
}
