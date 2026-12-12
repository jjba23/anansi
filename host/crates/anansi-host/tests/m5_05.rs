// anansi-host -- clearing site data through the public API.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M5-05 at the host's door: `view.command clear-storage` reaches an engine that
//! claims the capability and answers the counts it removed.  An engine without it
//! is refused by name, and an origin that is not canonical is refused by field.
//!
//! The host is driven by the scripted double, named explicitly
//! ([`Browser::with_engine`]) rather than read from `ANANSI_ENGINE`: a shared test
//! process may not set the variable, and naming the engine is what lets these tests
//! seed its site data and read its own record.  No test opens a socket or touches a
//! profile; Chromium's clear is M6-01's.  A download-safety test lives in
//! `downloads.rs`, beside the opener it protects.

use anansi_engine_mock::{MockEngine, Page, Received, Script, without};
use anansi_host::browser::{Browser, Engines};
use anansi_ipc::{ErrorBody, ErrorKind};
use anansi_view::{EngineCapability, StorageReport};
use serde_json::{Value, json};

/// The URL the double's one page answers for.
const URL: &str = "https://example.org/";

/// The double's scripted page and no answers.
fn scripted() -> Script {
    Script::new().with_page(Page::new(URL, "Example Domain"))
}

/// A host driving `engine`, with one view created.
fn hosting(engine: MockEngine) -> (Browser, MockEngine) {
    let mut browser = Browser::with_engine(Engines::Mock(engine.clone()));
    assert_eq!(
        browser
            .create_for(Some("mock"))
            .expect("the mock host can attach a mock view"),
        json!({ "view": "v1" })
    );
    (browser, engine)
}

/// One `view.command clear-storage` on the host's one view.
fn clear(browser: &mut Browser, arguments: Value) -> Result<Value, ErrorBody> {
    browser.command(
        &json!({ "view": "v1", "command": "clear-storage", "arguments": arguments }),
        &mut Vec::new(),
    )
}

/// Every origin the double was asked to clear, with the counts it answered.
fn clears(engine: &MockEngine) -> Vec<(String, StorageReport)> {
    engine
        .record()
        .entries()
        .iter()
        .filter_map(|entry| match entry {
            Received::ClearedStorage {
                origin, cleared, ..
            } => Some((origin.clone(), *cleared)),
            _ => None,
        })
        .collect()
}

#[test]
fn a_clear_reaches_the_engine_and_answers_what_it_removed() {
    let report = StorageReport::new(2, 3, 4, 5);
    let (mut browser, engine) = hosting(MockEngine::new(scripted()).with_site_data(report));

    let answer = clear(&mut browser, json!({ "origin": "https://example.org" }))
        .expect("an engine with the storage capability clears a canonical origin");
    assert_eq!(
        answer,
        json!({
            "origin": "https://example.org",
            "cookies": 2,
            "localStorage": 3,
            "cache": 4,
            "serviceWorkers": 5,
        }),
        "the answer carries each count under the name the core reads"
    );
    assert_eq!(
        clears(&engine),
        vec![("https://example.org".to_owned(), report)],
        "the engine was asked for exactly the origin the request named"
    );
    assert_eq!(
        browser.downloads().entries().len(),
        0,
        "a site-data clear is not a download"
    );
}

#[test]
fn a_second_clear_answers_nothing_because_nothing_is_left() {
    let (mut browser, _engine) =
        hosting(MockEngine::new(scripted()).with_site_data(StorageReport::new(1, 0, 0, 0)));
    clear(&mut browser, json!({ "origin": "https://example.org" })).expect("the first clear works");
    let answer = clear(&mut browser, json!({ "origin": "https://example.org" }))
        .expect("a second clear is still a request the engine accepts");
    assert_eq!(answer["cookies"], 0);
    assert_eq!(
        answer["origin"], "https://example.org",
        "the answer still names the site, so a person reads which store is empty"
    );
}

#[test]
fn an_engine_without_the_storage_capability_is_refused_by_name() {
    let (mut browser, engine) = hosting(MockEngine::with_capabilities(
        scripted(),
        without(EngineCapability::Storage),
    ));

    let refusal = clear(&mut browser, json!({ "origin": "https://example.org" }))
        .expect_err("an engine that cannot clear must not answer a report");

    assert_eq!(refusal.kind, ErrorKind::CapabilityMissing);
    assert!(
        refusal.message.contains("does not support storage"),
        "the sentence names the missing capability, got {:?}",
        refusal.message
    );
    assert_eq!(
        refusal.reason.as_deref(),
        Some("storage"),
        "the reason is the capability's own name, which is what the core acts on"
    );
    assert!(
        clears(&engine).is_empty(),
        "a refusal reaches no engine clear at all"
    );
}

#[test]
fn an_origin_that_is_not_canonical_is_refused_by_the_field_it_wronged() {
    let (mut browser, _engine) = hosting(MockEngine::new(scripted()));

    for origin in [
        "example.org",
        "ftp://example.org",
        "https://example.org/login",
        "https://example.org/?q=1",
        "https://example.org/#top",
        "https://user@example.org",
        "https://example.org ",
    ] {
        let refusal = clear(&mut browser, json!({ "origin": origin }))
            .expect_err("an origin with a path, query or user name is not an origin");
        assert_eq!(refusal.kind, ErrorKind::Malformed, "origin {origin:?}");
        assert_eq!(
            refusal.reason.as_deref(),
            Some("origin"),
            "origin {origin:?}"
        );
    }

    let missing = clear(&mut browser, json!({})).expect_err("a clear needs an origin");
    assert_eq!(missing.kind, ErrorKind::Malformed);
    assert_eq!(missing.reason.as_deref(), Some("origin"));
}
