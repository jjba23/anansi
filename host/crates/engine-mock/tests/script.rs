// anansi-engine-mock -- the scripted double's own tests.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The double, tested as an engine: what it replays, what it refuses and what it records.
//!
//! These tests use the mock the way an engine adapter's own tests will be written -- one
//! call at a time, against a script -- so that the harness in `view-native/tests/` can
//! trust it as an engine rather than as a convenience.  Nothing here asserts a pixel: the
//! double has none to assert (README.md, the testing and CI chapter: engine tests assert semantics, not
//! pixels).

use anansi_engine_mock::{
    Input, LoadOutcome, MockEngine, Page, Received, Script, capabilities, without,
};
use anansi_view::{
    Engine, EngineCapability, EngineError, ImeEvent, KeyEvent, LoadState, Point, PointerButton,
    PointerEvent, Rect, Scale, ScrollEvent, Size, ViewEvent, ViewId, WheelEvent,
};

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

/// The scenario most tests use: one good page, one that fails, one answer.
fn scripted() -> Script {
    Script::new()
        .with_page(Page::new("https://example.org/", "Example Domain"))
        .with_page(Page::failing(
            "https://example.org/gone",
            "the fixture says this host does not resolve",
        ))
        .with_answer("document.title", "Example Domain")
}

/// A double with `view()` attached and its first frame taken, which is the state every
/// test that cares about events or input starts from.
fn attached() -> (MockEngine, MockEngine) {
    let engine = MockEngine::new(scripted());
    let control = engine.clone();
    let mut backend_side = engine;
    backend_side
        .attach(view(), rect(), scale())
        .expect("the double attaches to any view it is given");
    let _ = backend_side
        .take_frame(view())
        .expect("an attached view has a first frame")
        .expect("the first frame is queued by attach");
    (backend_side, control)
}

/// The events the double has queued, drained in order.
fn drain(engine: &mut MockEngine) -> Vec<ViewEvent> {
    let mut out = Vec::new();
    engine.drain_events(&mut out);
    out
}

#[test]
fn a_scripted_page_reports_its_url_title_and_load_in_the_engines_order() {
    let (mut engine, control) = attached();
    control
        .clone()
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");

    let events = drain(&mut engine);
    assert_eq!(
        events,
        vec![
            ViewEvent::LoadChanged {
                view: view(),
                state: LoadState::Started,
                url: "https://example.org/".to_owned(),
                error: None,
            },
            ViewEvent::UrlChanged {
                view: view(),
                url: "https://example.org/".to_owned(),
            },
            ViewEvent::TitleChanged {
                view: view(),
                title: "Example Domain".to_owned(),
            },
            ViewEvent::LoadChanged {
                view: view(),
                state: LoadState::Finished,
                url: "https://example.org/".to_owned(),
                error: None,
            },
        ],
        "the order is the order a real engine reports and the core has to cope with"
    );
    assert_eq!(
        control.record().entries().first(),
        Some(&Received::Attached {
            view: view(),
            rect: rect(),
            scale: scale(),
        })
    );
}

#[test]
fn a_reload_replays_the_page_the_view_is_on() {
    let (mut engine, control) = attached();
    control
        .clone()
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");
    let _ = drain(&mut engine);

    control
        .clone()
        .reload(view())
        .expect("a loaded view can be reloaded");
    assert!(
        control
            .record()
            .entries()
            .contains(&Received::Reloaded { view: view() }),
        "the reload arrived as a reload, got {:?}",
        control.record()
    );
    let events = drain(&mut engine);
    assert_eq!(
        events.first(),
        Some(&ViewEvent::LoadChanged {
            view: view(),
            state: LoadState::Started,
            url: "https://example.org/".to_owned(),
            error: None,
        }),
        "a reload starts a load of the page the view is on"
    );
    assert_eq!(
        events.last(),
        Some(&ViewEvent::LoadChanged {
            view: view(),
            state: LoadState::Finished,
            url: "https://example.org/".to_owned(),
            error: None,
        }),
        "and reports how that load ended"
    );
    assert!(
        !events
            .iter()
            .any(|event| matches!(event, ViewEvent::UrlChanged { .. })),
        "a reload is not a navigation, so it reports no URL change"
    );
}

#[test]
fn a_reload_after_a_url_change_reloads_the_new_url() {
    let (mut engine, control) = attached();
    control
        .clone()
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");
    let _ = drain(&mut engine);

    // A redirect or a history push changes the page the view is on without a
    // navigation.  The reload must follow that URL, not the one first asked for.
    control.emit(ViewEvent::UrlChanged {
        view: view(),
        url: "https://example.org/gone".to_owned(),
    });
    let _ = drain(&mut engine);

    control
        .clone()
        .reload(view())
        .expect("the view still has a page to reload");
    let events = drain(&mut engine);
    assert!(
        events.iter().any(|event| matches!(
            event,
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                url,
                ..
            } if url.as_str() == "https://example.org/gone"
        )),
        "the reload must use the URL the page reported last, got {events:?}"
    );
}

#[test]
fn a_reload_without_a_page_is_refused_by_name() {
    let (_engine, control) = attached();
    match control.clone().reload(view()) {
        Err(EngineError::Refused { reason }) => assert!(
            reason.contains("nothing to reload"),
            "the refusal must say what is missing, got {reason:?}"
        ),
        other => panic!("a view that never navigated has nothing to reload, got {other:?}"),
    }
}

#[test]
fn a_stop_records_the_cancellation_and_ends_the_pages_load() {
    let (mut engine, control) = attached();
    control
        .clone()
        .hold_load(view())
        .expect("a held load is a test control on an attached view");
    control
        .clone()
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL starts a load");
    let loading = drain(&mut engine);
    assert_eq!(
        loading,
        vec![
            ViewEvent::LoadChanged {
                view: view(),
                state: LoadState::Started,
                url: "https://example.org/".to_owned(),
                error: None,
            },
            ViewEvent::UrlChanged {
                view: view(),
                url: "https://example.org/".to_owned(),
            },
            ViewEvent::TitleChanged {
                view: view(),
                title: "Example Domain".to_owned(),
            },
        ],
        "a held load reports that it started and what the page is, and no end"
    );

    control.clone().stop(view()).expect("a view can be stopped");
    assert!(
        control
            .record()
            .entries()
            .contains(&Received::Stopped { view: view() }),
        "the stop arrived as a stop, got {:?}",
        control.record()
    );
    assert_eq!(
        drain(&mut engine),
        vec![ViewEvent::LoadChanged {
            view: view(),
            state: LoadState::Finished,
            url: "https://example.org/".to_owned(),
            error: None,
        }],
        "stopping the load ends it, and reports no URL change"
    );
}

#[test]
fn stopping_a_page_that_already_finished_reports_no_second_end() {
    let (mut engine, control) = attached();
    control
        .clone()
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");
    let _ = drain(&mut engine);

    control.clone().stop(view()).expect("a view can be stopped");
    assert!(
        drain(&mut engine).is_empty(),
        "a finished load has nothing left to cancel, so it reports no second finished"
    );
}

#[test]
fn a_held_load_finishes_when_the_page_says_so() {
    let (mut engine, control) = attached();
    control
        .clone()
        .hold_load(view())
        .expect("a held load is a test control on an attached view");
    control
        .clone()
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL starts a load");
    let _ = drain(&mut engine);

    control
        .clone()
        .finish_load(view())
        .expect("the held load can complete without a stop");
    assert_eq!(
        drain(&mut engine),
        vec![ViewEvent::LoadChanged {
            view: view(),
            state: LoadState::Finished,
            url: "https://example.org/".to_owned(),
            error: None,
        }],
        "finishing a held load reports the end the page reached"
    );
}

#[test]
fn stopping_a_view_with_no_page_is_a_no_op() {
    let (_engine, control) = attached();
    control
        .clone()
        .stop(view())
        .expect("there is no load to cancel, but the stop is still accepted");
    assert!(
        control
            .record()
            .entries()
            .contains(&Received::Stopped { view: view() }),
        "the double records the stop even when it has nothing to cancel"
    );
}

#[test]
fn a_zoom_is_recorded_and_changes_no_page_state() {
    let (_engine, control) = attached();
    control
        .clone()
        .set_zoom(view(), 1.5)
        .expect("a positive factor is a zoom the double can record");
    assert!(
        control.record().entries().contains(&Received::Zoomed {
            view: view(),
            factor: 1.5,
        }),
        "the factor arrived as a zoom, got {:?}",
        control.record()
    );
    assert!(
        control.record().entries().iter().all(|entry| !matches!(
            entry,
            Received::Navigated { .. } | Received::Reloaded { .. }
        )),
        "a zoom is not a navigation or a reload"
    );
}

#[test]
fn a_url_the_script_does_not_know_fails_rather_than_reaching_a_network() {
    let (mut engine, control) = attached();
    control
        .clone()
        .navigate(view(), "https://nowhere.example/")
        .expect("navigating is accepted; the load is what fails");

    let events = drain(&mut engine);
    let failure = events
        .iter()
        .find_map(|event| match event {
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                error,
                url,
                ..
            } => Some((url.clone(), error.clone())),
            _ => None,
        })
        .expect("an unscripted URL produces a failed load");
    assert_eq!(failure.0, "https://nowhere.example/");
    let reason = failure.1.expect("the failure carries its reason");
    assert!(
        reason.contains("no page") && reason.contains("no network"),
        "the reason must say what the double cannot do, got {reason:?}"
    );
}

#[test]
fn a_failing_page_carries_the_scripts_reason_in_the_load_event() {
    let (mut engine, control) = attached();
    control
        .clone()
        .navigate(view(), "https://example.org/gone")
        .expect("a scripted failure is still a scripted navigation");

    let events = drain(&mut engine);
    assert_eq!(
        events.last(),
        Some(&ViewEvent::LoadChanged {
            view: view(),
            state: LoadState::Failed,
            url: "https://example.org/gone".to_owned(),
            error: Some("the fixture says this host does not resolve".to_owned()),
        })
    );
    match scripted()
        .page("https://example.org/gone")
        .map(|page| page.load().clone())
    {
        Some(LoadOutcome::Failed { reason }) => {
            assert_eq!(reason, "the fixture says this host does not resolve")
        }
        other => panic!("the script should hold a failing page, got {other:?}"),
    }
}

#[test]
fn evaluate_answers_the_scripted_result_and_refuses_anything_else() {
    let (_, control) = attached();
    assert_eq!(
        control
            .clone()
            .evaluate(view(), "document.title")
            .expect("the script answers this expression"),
        "Example Domain"
    );

    let error = control
        .clone()
        .evaluate(view(), "document.querySelectorAll('a').length")
        .expect_err("a script the double was not given an answer for is refused");
    match &error {
        EngineError::Refused { reason } => assert!(
            reason.contains("no answer"),
            "the refusal must say the double has nothing scripted, got {reason:?}"
        ),
        other => panic!("expected the double to refuse by name, got {other:?}"),
    }

    let record = control.record();
    let evaluated: Vec<&str> = record
        .entries()
        .iter()
        .filter_map(|entry| match entry {
            Received::Evaluated { script, .. } => Some(script.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(
        evaluated,
        vec!["document.title", "document.querySelectorAll('a').length"],
        "both evaluations are recorded, the refused one included"
    );
}

#[test]
fn every_input_is_recorded_in_the_order_it_arrived() {
    let (mut engine, control) = attached();
    let pointer = PointerEvent::pressed(Point::new(12, 34), PointerButton::Primary);
    let wheel = WheelEvent::new(0, -1);
    let key = KeyEvent::pressed("a");
    let ime = ImeEvent::commit("域");

    engine.pointer(view(), &pointer).expect("input is accepted");
    engine.wheel(view(), &wheel).expect("input is accepted");
    engine.key(view(), &key).expect("input is accepted");
    engine.text(view(), "Ex").expect("input is accepted");
    engine.ime(view(), &ime).expect("input is accepted");
    engine
        .scroll(view(), &ScrollEvent::changed(0.0, 12.5))
        .expect("input is accepted");

    let record = control.record();
    let inputs: Vec<&Input> = record.inputs().collect();
    assert_eq!(
        inputs.iter().map(|input| input.name()).collect::<Vec<_>>(),
        vec!["pointer", "wheel", "key", "text", "ime", "scroll"]
    );
    assert_eq!(inputs[0], &Input::Pointer(pointer));
    assert_eq!(inputs[1], &Input::Wheel(wheel));
    assert_eq!(inputs[2], &Input::Key(key));
    assert_eq!(inputs[3], &Input::Text("Ex".to_owned()));
    assert_eq!(inputs[4], &Input::Ime(ime));
    assert_eq!(inputs[5], &Input::Scroll(ScrollEvent::changed(0.0, 12.5)));
    assert_eq!(
        record.len(),
        7,
        "one attach and six inputs, and nothing else got them"
    );
}

#[test]
fn an_engine_built_without_forwarded_input_refuses_input_by_name() {
    let mut engine =
        MockEngine::with_capabilities(scripted(), without(EngineCapability::ForwardedInput));
    engine
        .attach(view(), rect(), scale())
        .expect("the engine can still show a page it cannot be typed into");
    let error = engine
        .key(view(), &KeyEvent::pressed("a"))
        .expect_err("the capability was taken away, so the input must be refused");
    match &error {
        EngineError::Unsupported { capability, reason } => {
            assert_eq!(*capability, EngineCapability::ForwardedInput);
            assert!(!reason.is_empty());
        }
        other => panic!("expected the missing capability to be named, got {other:?}"),
    }
    assert_eq!(
        engine.record().inputs().count(),
        0,
        "a refused input must not be recorded as received"
    );
}

#[test]
fn attach_rectangle_changes_and_focus_are_recorded() {
    let mut engine = MockEngine::new(scripted());
    let control = engine.clone();
    engine
        .attach(view(), rect(), scale())
        .expect("the view attaches");
    engine
        .set_view_rect(view(), Rect::from_size(Size::new(10, 10)), Scale::ONE)
        .expect("the engine can be told its rectangle");
    engine
        .focus(view(), true)
        .expect("the engine can be told focus");
    engine.destroy(view()).expect("the view can be destroyed");

    let entries = control.record();
    let commands: Vec<String> = entries
        .entries()
        .iter()
        .map(|entry| match entry {
            Received::Attached { .. } => "attached".to_owned(),
            Received::Detached { .. } => "detached".to_owned(),
            Received::RectChanged { .. } => "rect".to_owned(),
            Received::Focused { .. } => "focused".to_owned(),
            Received::Navigated { .. } => "navigated".to_owned(),
            Received::Reloaded { .. } => "reloaded".to_owned(),
            Received::Stopped { .. } => "stopped".to_owned(),
            Received::Zoomed { .. } => "zoomed".to_owned(),
            Received::Proxied { .. } => "proxied".to_owned(),
            Received::ClearedStorage { .. } => "cleared-storage".to_owned(),
            Received::PermissionApplied { .. } => "permission-applied".to_owned(),
            Received::Evaluated { .. } => "evaluated".to_owned(),
            Received::PreloadScripts { .. } => "preload".to_owned(),
            Received::Found { .. } => "found".to_owned(),
            Received::Input { .. } => "input".to_owned(),
        })
        .collect();
    assert_eq!(commands, vec!["attached", "rect", "focused", "detached"]);
    assert_eq!(
        entries.entries().get(1),
        Some(&Received::RectChanged {
            view: view(),
            rect: Rect::from_size(Size::new(10, 10)),
            scale: Scale::ONE,
        })
    );

    let error = engine
        .navigate(view(), "https://example.org/")
        .expect_err("a destroyed view cannot be navigated");
    assert_eq!(error, EngineError::NoView { view: view() });
}

#[test]
fn a_frame_is_produced_at_the_views_rectangle_in_device_pixels() {
    let mut engine = MockEngine::new(scripted());
    engine
        .attach(view(), rect(), scale())
        .expect("the view attaches");
    let frame = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("attach queues a first frame");
    assert_eq!(frame.view(), view());
    assert_eq!(
        frame.size(),
        Size::new(1280, 720),
        "640x360 points at a scale of two is 1280x720 device pixels"
    );
    assert_eq!(
        engine.take_frame(view()).expect("taking a frame succeeds"),
        None,
        "a frame is taken once"
    );

    engine
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");
    let next = engine
        .take_frame(view())
        .expect("taking a frame succeeds")
        .expect("a finished load queues a frame");
    assert_eq!(next.serial().get(), frame.serial().get() + 1);
}

#[test]
fn the_default_capability_set_is_the_doubles_own() {
    let set = capabilities();
    for capability in [
        EngineCapability::Navigate,
        EngineCapability::Reload,
        EngineCapability::Stop,
        EngineCapability::Zoom,
        EngineCapability::Evaluate,
        EngineCapability::ForwardedInput,
        EngineCapability::Frames,
    ] {
        assert!(set.supports(capability), "{capability} must be a yes");
    }
    for capability in [EngineCapability::Video, EngineCapability::AccessibilityTree] {
        assert!(
            !set.supports(capability),
            "{capability} must not be claimed: the double renders nothing"
        );
        assert!(
            set.missing(capability)
                .is_some_and(|reason| reason.len() > 40),
            "{capability} must be absent with a sentence"
        );
    }
    assert_eq!(set.support(EngineCapability::Video).state(), "no");
    assert_eq!(
        without(EngineCapability::Frames)
            .support(EngineCapability::Frames)
            .state(),
        "no"
    );
    assert_eq!(
        without(EngineCapability::Frames).support(EngineCapability::Video),
        capabilities().support(EngineCapability::Video),
        "taking one capability away leaves the rest as they were"
    );
}

#[test]
fn draining_events_twice_yields_nothing_the_second_time() {
    let (mut engine, control) = attached();
    control
        .clone()
        .navigate(view(), "https://example.org/")
        .expect("a scripted URL loads");
    assert_eq!(drain(&mut engine).len(), 4);
    assert!(drain(&mut engine).is_empty(), "an event is delivered once");
}

#[test]
fn a_script_can_answer_any_url_which_is_what_makes_the_demo_run() {
    // `maak demo` starts the real launcher, host and core with this double, so that
    // the whole pipeline is runnable before an engine adapter exists.  Two rules make
    // it a double and not a browser: a page the script *does* know still wins, and a
    // synthesised page is titled after its own URL -- the least a page can say.
    let script = Script::new()
        .with_page(Page::new("https://example.org/", "Example Domain"))
        .answering_any_url();
    assert!(script.answers_any_url());
    assert_eq!(
        script
            .page("https://example.org/")
            .map(|page| page.title().to_owned()),
        Some("Example Domain".to_owned()),
        "a scripted page is not shadowed by the fallback"
    );
    assert_eq!(
        script
            .page("https://elsewhere.example/path")
            .map(|page| page.title().to_owned()),
        Some("https://elsewhere.example/path".to_owned()),
        "an unscripted URL is answered with a page titled after it"
    );
    assert_eq!(
        script
            .page("https://elsewhere.example/path")
            .map(|page| page.load().clone()),
        Some(LoadOutcome::Finished),
        "and it loads, so the demo's transcript ends in a finished state"
    );
    assert!(
        Script::new().page("https://example.org/").is_none(),
        "a script that was not asked to answer any URL still answers nothing"
    );
}
