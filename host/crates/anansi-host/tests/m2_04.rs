// anansi-host -- the find through the public API.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M2-04 at the host's door: `view.command find`, the two ways of answering it, and the
//! `view.find-changed` report that reaches the core.
//!
//! The clauses this file proves are the ones a core and an engine adapter depend on:
//! that a literal find reaches the *engine's own* find and its count crosses to the wire
//! as an event (not as the answer, because a real engine counts as it searches); that an
//! empty query travels the same way as a clear; that a scroll between two searches loses
//! nothing; that a regular expression, and a literal find on an engine that cannot search,
//! are searched with the host's one content script; and that an engine which can do
//! neither is refused by capability, with the capability's own name in the reason.
//!
//! The host here is driven by the scripted double, named explicitly
//! ([`Browser::with_engine`]) rather than read from `ANANSI_ENGINE`: a shared test
//! process may not set the variable, and a test that read it would pass or fail depending
//! on who ran it.  Naming the engine is also what lets these tests read the engine's own
//! record of what it was asked (README.md, the testing and CI chapter: assert the contract, not the
//! implementation).

use anansi_chrome::{PageEvent, PageInput};
use anansi_engine_mock::{
    MockEngine, Page, Received, Script, capability as mock_capability, without,
};
use anansi_host::browser::{Browser, Engines};
use anansi_host::find::{content_script, parse_answer};
use anansi_ipc::{ErrorBody, ErrorKind, EventName, Outgoing};
use anansi_view::{EngineCapabilities, EngineCapability, ScrollEvent, Support, ViewId};
use serde_json::{Value, json};

/// The URL the double's one page answers for.
const URL: &str = "https://example.org/";

/// The title of that page, which is the double's whole page: a find counts in this text.
const TITLE: &str = "Example Domain";

/// The double's scripted page and no answers: the scenario every literal find uses.
fn scripted() -> Script {
    Script::new().with_page(Page::new(URL, TITLE))
}

/// A host driving a double scripted with `script`, with one view created and the page
/// loaded in it.
fn host(script: Script) -> (Browser, MockEngine) {
    hosting(MockEngine::new(script))
}

/// A host driving `engine`, with one view created and the scripted page loaded in it.
fn hosting(engine: MockEngine) -> (Browser, MockEngine) {
    let mut browser = Browser::with_engine(Engines::Mock(engine.clone()));
    assert_eq!(
        browser
            .create_for(Some("mock"))
            .expect("the mock host can attach a mock view"),
        json!({ "view": "v1" })
    );
    let mut events = Vec::new();
    browser
        .command(
            &json!({
                "view": "v1",
                "command": "navigate",
                "arguments": { "url": URL }
            }),
            &mut events,
        )
        .expect("a scripted page loads");
    (browser, engine)
}

/// One `view.command` on the host's one view: the answer and the events it carried.
fn command(
    browser: &mut Browser,
    command: &str,
    arguments: Value,
) -> Result<(Value, Vec<Outgoing>), ErrorBody> {
    let mut events = Vec::new();
    let answer = browser.command(
        &json!({ "view": "v1", "command": command, "arguments": arguments }),
        &mut events,
    )?;
    Ok((answer, events))
}

/// One find on the host's one view.
fn search(browser: &mut Browser, arguments: Value) -> Result<(Value, Vec<Outgoing>), ErrorBody> {
    command(browser, "find", arguments)
}

/// The `view.find-changed` report the host queued for the core, read the way the serving
/// loop reads it: the frame clock drains the engine and [`Browser::take_events`] hands over
/// what the host made of it.
fn reported(browser: &mut Browser) -> Outgoing {
    browser.tick();
    browser
        .take_events()
        .into_iter()
        .find(|event| event.name == EventName::ViewFindChanged)
        .expect("the find's count reached the host, and the host queued it for the core")
}

/// Every call the double recorded as a find, in order.
fn finds(engine: &MockEngine) -> Vec<Received> {
    engine
        .record()
        .entries()
        .iter()
        .filter(|entry| matches!(entry, Received::Found { .. }))
        .cloned()
        .collect()
}

/// The last script the double was asked to evaluate, when it was asked for one.
fn evaluated(engine: &MockEngine) -> Option<String> {
    engine
        .record()
        .entries()
        .iter()
        .rev()
        .find_map(|entry| match entry {
            Received::Evaluated { script, .. } => Some(script.clone()),
            _ => None,
        })
}

#[test]
fn a_find_reaches_the_engines_own_find_and_its_count_reaches_the_core() {
    let (mut browser, engine) = host(scripted());
    let (answer, events) =
        search(&mut browser, json!({ "query": "a" })).expect("the mock's page can be searched");
    assert_eq!(answer, json!({}), "a find is accepted, never awaited");
    assert!(
        events.is_empty(),
        "the engine's count is an event, not the answer to the find: {events:?}"
    );

    // The engine's own account: it was asked, not the content script on its behalf.
    assert_eq!(
        finds(&engine),
        vec![Received::Found {
            view: ViewId::new(1),
            query: "a".to_owned(),
            forward: true,
            match_case: false,
        }]
    );
    assert_eq!(
        evaluated(&engine),
        None,
        "an engine that can find is not handed a script"
    );

    let report = reported(&mut browser);
    assert_eq!(
        report.payload,
        json!({
            "view": "v1",
            "query": "a",
            "matches": 2,
            "active": 1,
            "final": true,
        }),
        "the page's two a's, on the first match, settled"
    );
}

#[test]
fn the_flags_the_core_sent_reach_the_engines_find() {
    let (mut browser, engine) = host(scripted());
    let _ = search(
        &mut browser,
        json!({ "query": "Do", "forward": false, "matchCase": true }),
    )
    .expect("a backward, case-sensitive find is a find");
    assert_eq!(
        finds(&engine),
        vec![Received::Found {
            view: ViewId::new(1),
            query: "Do".to_owned(),
            forward: false,
            match_case: true,
        }],
        "the direction and the case rule are the request's, and the engine is told both"
    );
    let report = reported(&mut browser);
    assert_eq!(report.payload["matches"], 1);
    assert_eq!(
        report.payload["active"], 1,
        "backwards, a first search starts at the last match: there is one"
    );
}

#[test]
fn an_empty_query_reaches_the_engine_as_a_clear() {
    let (mut browser, engine) = host(scripted());
    let _ = search(&mut browser, json!({ "query": "a" })).expect("a find");
    let first = reported(&mut browser);
    assert_eq!(first.payload["matches"], 2);

    let (answer, _) = search(&mut browser, json!({ "query": "" }))
        .expect("an empty query stops the find instead of being refused");
    assert_eq!(answer, json!({}));
    assert_eq!(
        finds(&engine).last(),
        Some(&Received::Found {
            view: ViewId::new(1),
            query: String::new(),
            forward: true,
            match_case: false,
        }),
        "the engine is told to stop, which only it can do"
    );

    let cleared = reported(&mut browser);
    assert_eq!(
        cleared.payload,
        json!({
            "view": "v1",
            "query": "",
            "matches": 0,
            "active": 0,
            "final": true,
        }),
        "a stopped find reports zero matches and no active match"
    );
}

#[test]
fn a_scroll_before_a_second_search_changes_nothing() {
    let (mut browser, _engine) = host(scripted());
    let _ = search(&mut browser, json!({ "query": "a" })).expect("a find");
    assert_eq!(reported(&mut browser).payload["matches"], 2);

    // The scroll travels the input path a page's own gesture takes: the host does not
    // keep a find of its own, so the only state a scroll could disturb is the engine's.
    browser.input(&PageInput::new(
        ViewId::new(1),
        PageEvent::Scroll(ScrollEvent::changed(0.0, 240.0)),
    ));

    let _ = search(&mut browser, json!({ "query": "a" })).expect("the second find");
    let again = reported(&mut browser);
    assert_eq!(
        again.payload["matches"], 2,
        "the page still has two matches after a scroll"
    );
    assert_eq!(
        again.payload["active"], 2,
        "and the search advanced from where it was, so the scroll lost neither number"
    );
}

#[test]
fn an_engine_that_cannot_find_is_searched_with_the_content_script() {
    // The script the host will send, built exactly as the host builds it, is what the
    // double is told to answer: a test that hand-wrote the answer would be testing its
    // own literal instead of the host's script.
    let script = content_script("a", true, false, false);
    let engine = MockEngine::with_capabilities(
        scripted().with_answer(&script, "{\"matches\":4,\"active\":2}"),
        without(EngineCapability::Find),
    );
    let (mut browser, engine) = hosting(engine);

    let (answer, events) =
        search(&mut browser, json!({ "query": "a" })).expect("the page answered the script");
    assert_eq!(answer, json!({}), "a find is accepted, never awaited");

    assert_eq!(
        evaluated(&engine).as_deref(),
        Some(script.as_str()),
        "the page was searched with the host's one content script, built from the request"
    );
    assert!(
        finds(&engine).is_empty(),
        "an engine built without find must never be sent a find: {:?}",
        finds(&engine)
    );

    let report = events
        .iter()
        .find(|event| event.name == EventName::ViewFindChanged)
        .expect("the count the page answered is queued for the core");
    assert_eq!(
        report.payload,
        json!({
            "view": "v1",
            "query": "a",
            "matches": 4,
            "active": 2,
            "final": true,
        }),
        "the numbers are the page's answer, not a count the host invented"
    );
}

#[test]
fn a_regex_find_goes_through_the_content_script_even_when_the_engine_can_find() {
    // No engine's native find takes a regular expression (README.md, the engine capability matrix), so
    // the engine's own find is not asked even though this one claims it.
    let pattern = "E.*e";
    let script = content_script(pattern, true, false, true);
    let (mut browser, engine) =
        host(scripted().with_answer(&script, "{\"matches\":3,\"active\":1}"));

    let (answer, events) =
        search(&mut browser, json!({ "query": pattern, "regex": true })).expect("a regex find");
    assert_eq!(answer, json!({}));

    assert_eq!(
        evaluated(&engine).as_deref(),
        Some(script.as_str()),
        "a regular expression is searched by the page, with the regex flag set"
    );
    assert!(
        finds(&engine).is_empty(),
        "the engine's literal find was not asked: {:?}",
        finds(&engine)
    );

    let report = events
        .iter()
        .find(|event| event.name == EventName::ViewFindChanged)
        .expect("the regex count is queued for the core");
    assert_eq!(report.payload["query"], pattern);
    assert_eq!(report.payload["matches"], 3);
    assert_eq!(report.payload["active"], 1);
    assert_eq!(report.payload["final"], true);
}

#[test]
fn an_engine_that_can_neither_find_nor_evaluate_is_refused_by_capability() {
    // A double with both capabilities taken away: there is no third way to search a
    // page, so the answer is a named capability and not a silent no-op (invariant 6).
    let capabilities = EngineCapabilities::declare(|capability| match capability {
        EngineCapability::Find | EngineCapability::Evaluate => Support::No {
            reason: "this engine can neither search its page nor run a script in it",
        },
        other => mock_capability(other),
    });
    let (mut browser, engine) = hosting(MockEngine::with_capabilities(scripted(), capabilities));

    let refusal = search(&mut browser, json!({ "query": "a" }))
        .expect_err("an engine with neither capability cannot be asked to search");
    assert_eq!(
        refusal.kind,
        ErrorKind::CapabilityMissing,
        "got {refusal:?}"
    );
    assert!(
        refusal.message.contains("cannot search the page"),
        "the sentence says what the engine cannot do, got {:?}",
        refusal.message
    );
    assert!(
        refusal.message.contains("find"),
        "and names the capability it lacks, got {:?}",
        refusal.message
    );
    assert_eq!(
        refusal.reason.as_deref(),
        Some("find"),
        "the reason is the capability's own name, which is what a core acts on"
    );
    assert!(
        finds(&engine).is_empty()
            && engine
                .record()
                .entries()
                .iter()
                .all(|entry| !matches!(entry, Received::Evaluated { .. })),
        "a refusal reaches no engine call at all"
    );
}

#[test]
fn a_malformed_find_request_is_refused_by_the_field_it_wronged() {
    let (mut browser, engine) = host(scripted());

    let refusal = search(&mut browser, json!({ "query": "a", "forward": "yes" }))
        .expect_err("a flag that is not a boolean is not a flag");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert_eq!(refusal.reason.as_deref(), Some("forward"));
    assert!(
        refusal.message.contains("forward"),
        "the sentence names the field, got {:?}",
        refusal.message
    );

    for arguments in [json!({}), json!({ "query": 7 })] {
        let refusal = search(&mut browser, arguments.clone())
            .expect_err("a find needs a query, and an empty one is still a query");
        assert_eq!(
            refusal.kind,
            ErrorKind::Malformed,
            "{arguments} gave {refusal:?}"
        );
        assert_eq!(refusal.reason.as_deref(), Some("query"), "{arguments}");
    }

    for (field, value) in [("matchCase", json!("true")), ("regex", json!(1))] {
        let mut arguments = json!({ "query": "a" });
        arguments[field] = value;
        let refusal = search(&mut browser, arguments).expect_err("a non-boolean flag is refused");
        assert_eq!(
            refusal.kind,
            ErrorKind::Malformed,
            "{field} gave {refusal:?}"
        );
        assert_eq!(refusal.reason.as_deref(), Some(field));
    }

    assert!(
        finds(&engine).is_empty(),
        "a malformed request never reaches the engine: {:?}",
        finds(&engine)
    );
}

#[test]
fn a_page_that_answers_something_else_is_a_malformed_find_script() {
    let script = content_script("a", true, false, false);
    let engine = MockEngine::with_capabilities(
        scripted().with_answer(&script, "not the report"),
        without(EngineCapability::Find),
    );
    let (mut browser, _engine) = hosting(engine);
    let refusal = search(&mut browser, json!({ "query": "a" }))
        .expect_err("a page that answers something else is a broken find, not a count");
    assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
    assert_eq!(refusal.reason.as_deref(), Some("find-script"));
    assert!(
        refusal.message.contains("not the report"),
        "the sentence names what the page answered, got {:?}",
        refusal.message
    );
}

#[test]
fn the_content_script_is_one_line_and_a_bad_answer_is_refused() {
    // The query is the awkward case: quotes, a backslash and a newline.  A JSON string
    // literal is a JavaScript string literal, which is why it is embedded that way.
    let query = "a \"quoted\" find\\ with a line\nbreak";
    let script = content_script(query, false, true, true);
    assert!(
        !script.contains('\n'),
        "a script travels inside one IPC line, so it has no newline in it"
    );
    assert!(
        script.contains(&serde_json::to_string(query).expect("a string is a JSON string")),
        "the query is embedded as a JSON string literal: {script}"
    );
    assert!(
        script.contains("forward=false")
            && script.contains("matchCase=true")
            && script.contains("regex=true"),
        "the flags are JavaScript literals, not re-parsed text: {script}"
    );
    assert!(
        script.starts_with("(function(){") && script.ends_with("})()"),
        "the value of the script is its report, which is what evaluate hands back"
    );

    assert_eq!(parse_answer("{\"matches\":4,\"active\":2}"), Ok((4, 2)));
    assert_eq!(
        parse_answer(" {\"matches\":0,\"active\":0}\n"),
        Ok((0, 0)),
        "a page may pad its answer; the numbers are what matter"
    );
    for bad in [
        "not json",
        "{\"matches\":4}",
        "{\"matches\":2,\"active\":3}",
        "{\"matches\":0,\"active\":1}",
        "{\"matches\":-1,\"active\":0}",
        "{\"matches\":1.5,\"active\":1}",
    ] {
        let refusal = parse_answer(bad).expect_err("that is not the report the script promises");
        assert!(
            refusal.contains("find script"),
            "the sentence names the script that answered, got {refusal:?}"
        );
        assert!(
            refusal.contains("active") || refusal.contains("matches"),
            "and the field that was wrong, got {refusal:?}"
        );
    }
}
