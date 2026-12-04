// navigisto-chrome -- the state tests: what a mode line says, and when two states differ.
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

use navigisto_chrome::{ChromeState, Echo, EchoKind, ModeLine, Span, SpanRole};
use navigisto_view::LoadState;

/// The facts every test in this file starts from.
const URL: &str = "https://example.org/";
const TITLE: &str = "Example Domain";

/// The state built from [`URL`], [`TITLE`] and a finished load.
fn finished() -> ChromeState {
    ChromeState::mode_line(URL, TITLE, LoadState::Finished)
}

/// The state's hash, so that equality and hashing can both be asserted.
fn hash_of(state: &ChromeState) -> u64 {
    let mut hasher = DefaultHasher::new();
    state.hash(&mut hasher);
    hasher.finish()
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
