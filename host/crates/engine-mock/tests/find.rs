// navigisto-engine-mock -- the scripted double's own tests, for a find.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M2-04 for the double: what a find counts, which match it moves to, and what it leaves
//! behind.
//!
//! The double's page is its title -- it has no body, no DOM and no HTML parser (README.org,
//! Section 9) -- so a count here is the number of occurrences of the query in the title its
//! script gave the URL.  That is why every case below is a title and a query and nothing
//! else: a test that expected a count from a page body would be expecting a parser this
//! crate must never grow.
//!
//! Two properties are asserted that a one-off count would miss: that a repeated search
//! moves one match and wraps instead of recounting from the start, and that a scroll
//! between two searches leaves that state exactly where it was (a find is a property of
//! the page, and a scroll is not a new page).

use navigisto_engine_mock::{
    MockEngine, Page, Received, Script, capabilities, capability, without,
};
use navigisto_view::{
    Engine, EngineCapability, EngineError, FindRequest, Rect, Scale, ScrollEvent, Size, Support,
    ViewEvent, ViewId,
};

/// The URL the pages below are scripted at.
const URL: &str = "https://example.org/";

/// The view every test drives.
fn view() -> ViewId {
    ViewId::new(1)
}

/// A view 640 by 360 points.
fn rect() -> Rect {
    Rect::from_size(Size::new(640, 360))
}

/// A display scale of two.
fn scale() -> Scale {
    Scale::new(2.0).expect("2.0 is a scale")
}

/// The events the double has queued, drained in order.
fn drain(engine: &mut MockEngine) -> Vec<ViewEvent> {
    let mut out = Vec::new();
    engine.drain_events(&mut out);
    out
}

/// A double whose one page has `title`, attached and loaded: the state a find starts from.
///
/// The load's own events and frames are drained here, because they are not what these
/// tests are about: after this call, the only report left to read is a find's.
fn page(title: &str) -> MockEngine {
    let engine = MockEngine::new(Script::new().with_page(Page::new(URL, title)));
    let mut control = engine.clone();
    control
        .attach(view(), rect(), scale())
        .expect("the double attaches to any view it is given");
    control.navigate(view(), URL).expect("a scripted URL loads");
    let _ = drain(&mut control);
    while control
        .take_frame(view())
        .expect("a frame can be taken")
        .is_some()
    {}
    engine
}

/// One find's report, as the double queued it.
#[derive(Debug, PartialEq, Eq)]
struct Report {
    query: String,
    matches: u32,
    active: u32,
    final_update: bool,
}

/// One find on the double's one view, and the report it queued for it.
fn find(engine: &MockEngine, request: &FindRequest) -> Report {
    let mut caller = engine.clone();
    caller
        .find(view(), request)
        .expect("the double searches the page it is on");
    let events = drain(&mut caller);
    let report = events
        .iter()
        .find_map(|event| match event {
            ViewEvent::FindChanged {
                query,
                matches,
                active,
                final_update,
                ..
            } => Some(Report {
                query: query.clone(),
                matches: *matches,
                active: *active,
                final_update: *final_update,
            }),
            _ => None,
        })
        .expect("a find queues one report of what it counted");
    assert_eq!(
        events
            .iter()
            .filter(|event| matches!(event, ViewEvent::FindChanged { .. }))
            .count(),
        1,
        "a find queues one report and not a series: the double knows its whole page at once"
    );
    report
}

/// The number of matches one find reports on a fresh double.
fn count(title: &str, request: &FindRequest) -> u32 {
    find(&page(title), request).matches
}

#[test]
fn a_find_counts_the_pages_title_which_is_all_the_page_a_double_has() {
    // "Example Domain" has two "e"s, one of them capital.  A find that starts case
    // insensitively -- which is what a find bar starts with -- counts both.
    assert_eq!(count("Example Domain", &FindRequest::new("e")), 2);
    assert_eq!(count("Example Domain", &FindRequest::new("example")), 1);
    assert_eq!(
        count("Example Domain", &FindRequest::new("domain")),
        1,
        "a suffix of a word is a match: the double compares text, not words"
    );
    assert_eq!(
        count("Example Domain", &FindRequest::new("nothing of the sort")),
        0
    );
}

#[test]
fn a_match_case_find_distinguishes_the_case_a_plain_one_folds() {
    assert_eq!(count("Example Domain", &FindRequest::new("E")), 2);
    assert_eq!(
        count(
            "Example Domain",
            &FindRequest::new("E").with_match_case(true)
        ),
        1,
        "only the capital E of \"Example\" is an E when the case is matched"
    );
    assert_eq!(
        count(
            "Example Domain",
            &FindRequest::new("example").with_match_case(true)
        ),
        0,
        "a lowercase query does not match a capital word when the case is matched"
    );
}

#[test]
fn matches_do_not_overlap() {
    assert_eq!(
        count("aaaa", &FindRequest::new("aa")),
        2,
        "four a's hold two non-overlapping pairs, not three"
    );
}

#[test]
fn a_repeated_search_moves_one_match_and_wraps() {
    // Two matches, so the forward report is 1, 2, 1, 2 and the count is the page's.
    let engine = page("Example Domain");
    for active in [1, 2, 1, 2] {
        let report = find(&engine, &FindRequest::new("a"));
        assert_eq!(
            report.matches, 2,
            "the count is the page's, not the ordinal's"
        );
        assert_eq!(report.active, active, "a repeated search moves one match");
        assert!(report.final_update);
    }
}

#[test]
fn a_backwards_search_starts_at_the_last_match_and_walks_back() {
    // "m" is in "Example" and in "Domain": two matches, and backwards starts at the
    // second one, because that is the last match from the end of the page.
    let engine = page("Example Domain");
    for active in [2, 1, 2] {
        let report = find(&engine, &FindRequest::new("m").backwards());
        assert_eq!(report.matches, 2);
        assert_eq!(report.active, active);
    }
}

#[test]
fn a_search_for_different_text_starts_again() {
    let engine = page("Example Domain");
    assert_eq!(find(&engine, &FindRequest::new("a")).active, 1);
    assert_eq!(
        find(&engine, &FindRequest::new("a")).active,
        2,
        "the same text advances"
    );
    assert_eq!(
        find(&engine, &FindRequest::new("e")).active,
        1,
        "a new query starts at the first match going forward"
    );
    assert_eq!(
        find(&engine, &FindRequest::new("m").backwards()).active,
        2,
        "and at the last match going backwards"
    );
}

#[test]
fn a_page_with_no_match_is_on_no_match() {
    let engine = page("Example Domain");
    for direction in [true, false] {
        let report = find(&engine, &FindRequest::new("zebra").forward(direction));
        assert_eq!(report.matches, 0);
        assert_eq!(report.active, 0, "there is no match to be on");
        assert!(report.final_update);
    }
}

#[test]
fn an_empty_query_stops_the_find_and_reports_no_match() {
    let engine = page("Example Domain");
    assert_eq!(find(&engine, &FindRequest::new("a")).active, 1);
    assert_eq!(find(&engine, &FindRequest::new("a")).active, 2);

    assert_eq!(
        find(&engine, &FindRequest::new("")),
        Report {
            query: String::new(),
            matches: 0,
            active: 0,
            final_update: true,
        },
        "a stopped find reports zero matches and no active match, settled"
    );

    assert_eq!(
        find(&engine, &FindRequest::new("a")).active,
        1,
        "the clear left no state behind, so the next search starts at the first match"
    );
}

#[test]
fn a_clear_reaches_the_record_as_a_find_with_an_empty_query() {
    // A core that cancels a search sends a find, not a different command: the engine is
    // told to stop, which is the one thing only the engine can do.
    let engine = page("Example Domain");
    let _ = find(&engine, &FindRequest::new(""));
    let record = engine.record();
    assert_eq!(
        record
            .entries()
            .iter()
            .filter(|entry| matches!(entry, Received::Found { .. }))
            .collect::<Vec<&Received>>(),
        vec![&Received::Found {
            view: view(),
            query: String::new(),
            forward: true,
            match_case: false,
        }]
    );
    assert_eq!(
        record.inputs().count(),
        0,
        "a find is a command, not an input event: nothing in the input path may see it"
    );
}

#[test]
fn a_find_reaches_the_record_with_its_query_and_flags() {
    let engine = page("Example Domain");
    let _ = find(
        &engine,
        &FindRequest::new("Do").backwards().with_match_case(true),
    );
    assert_eq!(
        engine
            .record()
            .entries()
            .iter()
            .filter(|entry| matches!(entry, Received::Found { .. }))
            .collect::<Vec<&Received>>(),
        vec![&Received::Found {
            view: view(),
            query: "Do".to_owned(),
            forward: false,
            match_case: true,
        }],
        "the engine's own account of the call, in the request's own words"
    );
}

#[test]
fn a_scroll_between_two_searches_leaves_the_count_where_it_was() {
    let engine = page("Example Domain");
    assert_eq!(find(&engine, &FindRequest::new("a")).active, 1);

    let mut caller = engine.clone();
    caller
        .scroll(view(), &ScrollEvent::changed(0.0, 240.0))
        .expect("the page takes a scroll");
    assert!(
        !drain(&mut caller)
            .iter()
            .any(|event| matches!(event, ViewEvent::FindChanged { .. })),
        "a scroll is not a find: it reports no count of its own"
    );

    let report = find(&engine, &FindRequest::new("a"));
    assert_eq!(
        report.matches, 2,
        "the page still has two matches after a scroll"
    );
    assert_eq!(
        report.active, 2,
        "and the search advanced from where it was, so the scroll kept the match state"
    );
}

#[test]
fn a_find_paints_nothing() {
    let engine = page("Example Domain");
    let _ = find(&engine, &FindRequest::new("a"));
    let mut caller = engine.clone();
    assert!(
        caller
            .take_frame(view())
            .expect("a frame can be taken")
            .is_none(),
        "a find moves no page state that is drawn, so it queues no frame"
    );
}

#[test]
fn destroying_a_view_forgets_its_find() {
    let engine = page("Example Domain");
    assert_eq!(find(&engine, &FindRequest::new("a")).active, 1);
    assert_eq!(find(&engine, &FindRequest::new("a")).active, 2);

    let mut caller = engine.clone();
    caller.destroy(view()).expect("the view can be destroyed");
    caller
        .attach(view(), rect(), scale())
        .expect("the double attaches to any view it is given");
    caller.navigate(view(), URL).expect("a scripted URL loads");
    let _ = drain(&mut caller);

    assert_eq!(
        find(&engine, &FindRequest::new("a")).active,
        1,
        "a new page has no find state, so the first search of it starts at the first match"
    );
}

#[test]
fn a_double_built_without_find_refuses_it_by_capability() {
    let engine = MockEngine::with_capabilities(
        Script::new().with_page(Page::new(URL, "Example Domain")),
        without(EngineCapability::Find),
    );
    let mut control = engine.clone();
    control
        .attach(view(), rect(), scale())
        .expect("the double attaches to any view it is given");
    match control.find(view(), &FindRequest::new("e")) {
        Err(EngineError::Unsupported { capability, reason }) => {
            assert_eq!(capability, EngineCapability::Find);
            assert!(
                !reason.is_empty(),
                "a capability that is absent is named with a sentence, never a silent no"
            );
        }
        other => panic!("a double built without find answered {other:?}"),
    }
}

#[test]
fn a_find_on_a_view_the_double_does_not_have_names_it() {
    let mut engine = MockEngine::new(Script::new().with_page(Page::new(URL, "Example Domain")));
    match engine.find(ViewId::new(9), &FindRequest::new("e")) {
        Err(EngineError::NoView { view: named }) => assert_eq!(named, ViewId::new(9)),
        other => panic!("a find about an unattached view answered {other:?}"),
    }
}

#[test]
fn the_double_claims_that_it_can_find() {
    assert_eq!(capability(EngineCapability::Find), Support::Yes);
    assert!(capabilities().supports(EngineCapability::Find));
}
