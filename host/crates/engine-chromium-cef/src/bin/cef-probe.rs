// navigisto-engine-chromium-cef -- the real-browser probe (M0-06).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Drive one real Chromium through the engine contract and report what it did.
//!
//! It is a binary, not a `#[test]`: CEF must own the thread that initialised it,
//! and libtest runs tests on worker threads.  `maak cef` runs it when
//! `NAVIGISTO_CEF` names a distribution, and says so when it does not, which is
//! README.org Section 9's "skipped with a named reason".

use std::time::{Duration, Instant};

use navigisto_engine_chromium_cef::{
    ChromiumEngine, EXAMPLE_ANSWER, EXAMPLE_SCRIPT, EXAMPLE_URL, bootstrap,
};
use navigisto_view::{
    Engine, EngineCapability, ImeEvent, KeyEvent, LoadState, Point, PointerButton, PointerEvent,
    Rect, Scale, Size, ViewEvent, ViewId,
};

fn main() {
    // A child process CEF spawned to be its renderer, GPU or utility process:
    // `bootstrap` answers with the exit code this process owes CEF.
    match bootstrap() {
        Ok(Some(exit)) => std::process::exit(exit),
        Ok(None) => {}
        Err(reason) => {
            eprintln!("FAIL: CEF did not start -- {reason}");
            std::process::exit(1);
        }
    }
    std::process::exit(run());
}

/// Every check, with the reason each one failed.
struct Report {
    failures: Vec<&'static str>,
}

impl Report {
    fn check(&mut self, name: &'static str, outcome: Result<(), String>) {
        match outcome {
            Ok(()) => println!("pass: {name}"),
            Err(reason) => {
                println!("FAIL: {name} -- {reason}");
                self.failures.push(name);
            }
        }
    }
}

fn run() -> i32 {
    let mut report = Report {
        failures: Vec::new(),
    };

    let mut engine = match ChromiumEngine::new() {
        Ok(engine) => engine,
        Err(reason) => {
            println!("FAIL: the adapter did not start -- {reason}");
            return 1;
        }
    };

    let capabilities = engine.capabilities();
    report.check(
        "the engine says who it is",
        (engine.name() == "chromium")
            .then_some(())
            .ok_or_else(|| format!("it calls itself {:?}", engine.name())),
    );
    for capability in [
        EngineCapability::Navigate,
        EngineCapability::Evaluate,
        EngineCapability::ForwardedInput,
        EngineCapability::Frames,
    ] {
        report.check(
            "a capability it needs is reported",
            capabilities
                .supports(capability)
                .then_some(())
                .ok_or_else(|| format!("{} is absent: {}", capability.name(), capabilities)),
        );
    }

    let view = ViewId::new(1);
    let rect = Rect::from_size(Size::new(800, 600));
    let scale = Scale::new(1.0).expect("1.0 is a scale");
    report.check(
        "a view attaches",
        engine
            .attach(view, rect, scale)
            .map_err(|error| error.to_string()),
    );
    report.check(
        "the view is told its rectangle",
        engine
            .set_view_rect(view, rect, scale)
            .map_err(|error| error.to_string()),
    );
    report.check(
        "the view takes focus",
        engine.focus(view, true).map_err(|error| error.to_string()),
    );
    report.check(
        "a real page is asked for",
        engine
            .navigate(view, EXAMPLE_URL)
            .map_err(|error| error.to_string()),
    );

    let events = wait_for_load(&mut engine);
    report.check(
        "the load reports it started",
        has_load_state(&events, LoadState::Started),
    );
    report.check(
        "the load finished",
        has_load_state(&events, LoadState::Finished),
    );
    report.check(
        "the page's title came through",
        events
            .iter()
            .any(|event| matches!(event, ViewEvent::TitleChanged { title, .. } if title == "navigisto"))
            .then_some(())
            .ok_or_else(|| format!("no title event in {events:?}")),
    );
    report.check(
        "the page's URL came through",
        events
            .iter()
            .any(|event| matches!(event, ViewEvent::UrlChanged { url, .. } if url.starts_with("data:text/html")))
            .then_some(())
            .ok_or_else(|| format!("no URL event in {events:?}")),
    );

    report.check(
        "a script is evaluated in the page",
        engine
            .evaluate(view, EXAMPLE_SCRIPT)
            .map_err(|error| error.to_string())
            .and_then(|answer| {
                (answer == EXAMPLE_ANSWER)
                    .then_some(())
                    .ok_or_else(|| format!("the page answered {answer:?}"))
            }),
    );

    report.check(
        "a frame of the view's size arrives",
        match wait_for_frame(&mut engine, view, rect, scale) {
            Some(frame) if frame.size() == Size::new(800, 600) => Ok(()),
            Some(frame) => Err(format!("the frame is {}", frame.size())),
            None => Err("no frame within the deadline".to_owned()),
        },
    );

    // Forwarded input reaches the page: focus the field, type, read it back.
    report.check(
        "the page focuses its field",
        engine
            .evaluate(view, "document.getElementById('field').focus(), 'ok'")
            .map_err(|error| error.to_string())
            .and_then(|answer| {
                (answer == "ok")
                    .then_some(())
                    .ok_or_else(|| format!("the page answered {answer:?}"))
            }),
    );
    report.check(
        "the view has focus again after the load",
        engine.focus(view, true).map_err(|error| error.to_string()),
    );
    report.check(
        "typed text reaches the page",
        engine.text(view, "hi").map_err(|error| error.to_string()),
    );
    report.check(
        "a key reaches the page",
        engine
            .key(view, &KeyEvent::pressed("a"))
            .map_err(|error| error.to_string()),
    );
    report.check(
        "the pointer reaches the page",
        engine
            .pointer(
                view,
                &PointerEvent::pressed(Point::new(10, 10), PointerButton::Primary),
            )
            .map_err(|error| error.to_string()),
    );
    report.check(
        "the input method reaches the page",
        engine
            .ime(view, &ImeEvent::commit("\u{3053}\u{3093}"))
            .map_err(|error| error.to_string()),
    );
    // Let the message loop deliver the input before asking the page about it.
    let mut late = Vec::new();
    for _ in 0..20 {
        engine.drain_events(&mut late);
        std::thread::sleep(Duration::from_millis(5));
    }
    report.check(
        "the page shows what was typed into it",
        engine
            .evaluate(view, "document.getElementById('field').value")
            .map_err(|error| error.to_string())
            .and_then(|answer| {
                answer
                    .contains("hi")
                    .then_some(())
                    .ok_or_else(|| format!("the field holds {answer:?}"))
            }),
    );
    report.check(
        "the view is destroyed",
        engine.destroy(view).map_err(|error| error.to_string()),
    );

    if report.failures.is_empty() {
        println!("the Chromium adapter passed every check");
        0
    } else {
        println!(
            "{} check(s) failed: {}",
            report.failures.len(),
            report.failures.join(", ")
        );
        1
    }
}

/// Drain events until the load ends or the deadline passes.
fn wait_for_load(engine: &mut ChromiumEngine) -> Vec<ViewEvent> {
    let deadline = Instant::now() + Duration::from_secs(30);
    let mut events = Vec::new();
    while Instant::now() < deadline {
        engine.drain_events(&mut events);
        if events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished | LoadState::Failed,
                    ..
                }
            )
        }) {
            break;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    events
}

fn has_load_state(events: &[ViewEvent], state: LoadState) -> Result<(), String> {
    events
        .iter()
        .any(|event| matches!(event, ViewEvent::LoadChanged { state: reported, .. } if *reported == state))
        .then_some(())
        .ok_or_else(|| format!("no {state} event in {events:?}"))
}

/// Ask for a frame until one arrives: OSR paints only after a resize and an
/// invalidation, and CEF decides when.
fn wait_for_frame(
    engine: &mut ChromiumEngine,
    view: ViewId,
    rect: Rect,
    scale: Scale,
) -> Option<navigisto_view::Frame> {
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        engine.set_view_rect(view, rect, scale).ok()?;
        if let Ok(Some(frame)) = engine.take_frame(view) {
            return Some(frame);
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    None
}
