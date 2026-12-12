// anansi-engine-mock -- clearing one origin's site data, spec for the double.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M5-05's engine half: a clear answers what it removed, a second clear removes
//! nothing, and a double built without the capability refuses by name.
//!
//! The double has no cookie jar, so the counts are scripted with
//! [`MockEngine::with_site_data`].  That is the point of a scripted engine: the
//! clear's *shape* -- the origin it names, the report it answers, what it records
//! and what a second call says -- is testable without a profile on disk.

use anansi_engine_mock::{MockEngine, Received, Script, without};
use anansi_view::{
    Engine as _, EngineCapability, EngineError, Rect, Scale, Size, StorageReport, ViewId,
};

/// A view at `(0, 0)`, 640 by 360 points.
fn rect() -> Rect {
    Rect::from_size(Size::new(640, 360))
}

/// Attach `engine` to one view and answer its id.
fn attached(engine: &mut MockEngine) -> ViewId {
    let view = ViewId::new(1);
    engine
        .attach(view, rect(), Scale::ONE)
        .expect("the double attaches any view");
    view
}

#[test]
fn a_clear_answers_what_it_removed_and_then_reports_nothing() {
    let report = StorageReport::new(2, 3, 4, 5);
    let mut engine = MockEngine::new(Script::new()).with_site_data(report);
    let view = attached(&mut engine);

    assert_eq!(
        engine.clear_storage(view, "https://example.org"),
        Ok(report),
        "the answer is the scripted site data, not a guess"
    );
    assert_eq!(
        engine.clear_storage(view, "https://example.org"),
        Ok(StorageReport::empty()),
        "the first clear emptied the view's store, so a second one has nothing to remove"
    );

    let cleared: Vec<(String, StorageReport)> = engine
        .record()
        .entries()
        .iter()
        .filter_map(|entry| match entry {
            Received::ClearedStorage {
                view: named,
                origin,
                cleared,
            } => {
                assert_eq!(*named, view, "the record names the view that was cleared");
                Some((origin.clone(), *cleared))
            }
            _ => None,
        })
        .collect();
    assert_eq!(
        cleared,
        vec![
            ("https://example.org".to_owned(), report),
            ("https://example.org".to_owned(), StorageReport::empty()),
        ],
        "every clear is recorded with the origin and the counts it answered"
    );
}

#[test]
fn a_double_without_the_storage_capability_refuses_by_name() {
    let mut engine =
        MockEngine::with_capabilities(Script::new(), without(EngineCapability::Storage));
    let view = attached(&mut engine);

    match engine.clear_storage(view, "https://example.org") {
        Err(EngineError::Unsupported { capability, reason }) => {
            assert_eq!(capability, EngineCapability::Storage);
            assert!(
                !reason.is_empty(),
                "a capability refusal must say what the engine lacks"
            );
        }
        other => panic!("expected an Unsupported naming storage, got {other:?}"),
    }
    assert!(
        !engine
            .record()
            .entries()
            .iter()
            .any(|entry| matches!(entry, Received::ClearedStorage { .. })),
        "a refusal reaches no clear at all"
    );
}

#[test]
fn a_clear_for_a_view_the_double_does_not_have_names_the_view() {
    let mut engine = MockEngine::new(Script::new());
    let absent = ViewId::new(9);
    assert_eq!(
        engine.clear_storage(absent, "https://example.org"),
        Err(EngineError::NoView { view: absent })
    );
}
