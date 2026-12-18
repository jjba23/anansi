// anansi-engine-chromium-cef -- the real-browser probe (M0-06).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Drive one real Chromium through the engine contract and report what it did.
//!
//! It is a binary, not a `#[test]`: CEF must own the thread that initialised it,
//! and libtest runs tests on worker threads.  `maak cef` runs it when
//! `ANANSI_CEF` names a distribution, and says so when it does not, which is
//! README.md the testing and CI chapter's "skipped with a named reason".  A direct run of this
//! binary still needs the distribution's shared libraries, so the skip-safe
//! entry point is `cef-stop-probe`: plain `std`, it checks `ANANSI_CEF` before
//! loading CEF and then runs this binary with `--stop-only`.
//!
//! `--stop-only` keeps the load-already-in-progress proof separate from the
//! M0-06 checks, so the stop probe can be run and read on its own.

use std::time::{Duration, Instant};

#[path = "cef-probe/stop.rs"]
mod stop;

use anansi_engine_chromium_cef::{
    ChromiumEngine, EXAMPLE_ANSWER, EXAMPLE_FIND_MATCHES, EXAMPLE_FIND_QUERY, EXAMPLE_SCRIPT,
    EXAMPLE_URL, bootstrap,
};
use anansi_view::{
    Engine, EngineCapability, FindRequest, ImeEvent, KeyEvent, LoadState, Point, PointerButton,
    PointerEvent, Rect, Scale, Size, ViewEvent, ViewId,
};

fn main() {
    // The same gate `maak cef` applies, repeated here for a direct run.  It is
    // before bootstrap because a machine without a distribution has nothing to
    // initialise; the line is the named skip README.md, the testing and CI chapter asks for.
    if std::env::var_os("ANANSI_CEF").is_none() {
        println!(
            "skipped: ANANSI_CEF is not set, so this machine has no pinned CEF distribution to drive (ADR-041; the CEF-runtime probe is not on this run's menu)"
        );
        return;
    }
    let stop_only = std::env::args()
        .skip(1)
        .any(|argument| argument == "--stop-only");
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
    std::process::exit(run(stop_only));
}

/// Every check, with the reason each one failed.
struct Report {
    failures: Vec<&'static str>,
}

impl Report {
    /// Report one check and say whether it passed, for the few callers that
    /// must not continue into a wait after a setup failure.
    fn check(&mut self, name: &'static str, outcome: Result<(), String>) -> bool {
        match outcome {
            Ok(()) => {
                println!("pass: {name}");
                true
            }
            Err(reason) => {
                println!("FAIL: {name} -- {reason}");
                self.failures.push(name);
                false
            }
        }
    }

    fn finish(self, success: &str) -> i32 {
        if self.failures.is_empty() {
            println!("{success}");
            0
        } else {
            println!(
                "{} check(s) failed: {}",
                self.failures.len(),
                self.failures.join(", ")
            );
            1
        }
    }
}

/// Wait until the page's `window.innerWidth` satisfies PREDICATE, and say what
/// it last was when it never does.
///
/// `set_zoom_level` changes the page's layout scale, not its pixels: at 150% the
/// same view is about two thirds as many CSS pixels wide.  CEF applies the level
/// on its own thread, so the first evaluation after the call can still see the
/// old width; polling the page is the engine-visible proof the probe needs.
fn wait_for_inner_width(
    engine: &mut ChromiumEngine,
    view: ViewId,
    predicate: impl Fn(f64) -> bool,
    what: &str,
) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        let width = engine
            .evaluate(view, "window.innerWidth")
            .map_err(|error| error.to_string())?
            .parse::<f64>()
            .map_err(|error| format!("innerWidth was not a number: {error}"))?;
        if predicate(width) {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "{what} never reached the expected width (last {width})"
            ));
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn run(stop_only: bool) -> i32 {
    let mut report = Report {
        failures: Vec::new(),
    };
    // M0-11's engine-side numbers, gathered here so ADR-034 can quote a
    // measurement instead of an impression.
    let mut video: Option<(f64, f64)> = None;

    let mut engine = match ChromiumEngine::new() {
        Ok(engine) => engine,
        Err(reason) => {
            println!("FAIL: the adapter did not start -- {reason}");
            return 1;
        }
    };

    if stop_only {
        return run_stop_only(&mut engine);
    }

    let capabilities = engine.capabilities();
    report.check(
        "the engine says who it is",
        (engine.name() == "chromium")
            .then_some(())
            .ok_or_else(|| format!("it calls itself {:?}", engine.name())),
    );
    for capability in [
        EngineCapability::Navigate,
        EngineCapability::Reload,
        EngineCapability::Stop,
        EngineCapability::Zoom,
        EngineCapability::Evaluate,
        EngineCapability::ForwardedInput,
        EngineCapability::Frames,
        EngineCapability::AccessibilityTree,
        EngineCapability::Devtools,
    ] {
        report.check(
            "a capability it needs is reported",
            capabilities
                .supports(capability)
                .then_some(())
                .ok_or_else(|| format!("{} is absent: {}", capability.name(), capabilities)),
        );
    }

    let (view, rect, scale) = open_view(&mut report, &mut engine);
    let navigation_started = Instant::now();
    report.check(
        "a real page is asked for",
        engine
            .navigate(view, EXAMPLE_URL)
            .map_err(|error| error.to_string()),
    );

    let events = wait_for_load(&mut engine);
    let load_ms = navigation_started.elapsed().as_secs_f64() * 1000.0;
    report.check(
        "the load reports it started",
        has_load_state(&events, LoadState::Started),
    );
    report.check(
        "the load finished",
        has_load_state(&events, LoadState::Finished),
    );
    report.check(
        "every load event names a URL",
        events
            .iter()
            .all(|event| match event {
                ViewEvent::LoadChanged { url, .. } => !url.is_empty(),
                ViewEvent::UrlChanged { .. }
                | ViewEvent::TitleChanged { .. }
                | ViewEvent::Crashed { .. }
                | ViewEvent::NewTabRequest { .. }
                | ViewEvent::PermissionRequest { .. }
                | ViewEvent::FindChanged { .. } => true,
            })
            .then_some(())
            .ok_or_else(|| format!("a load event had an empty URL in {events:?}")),
    );
    report.check(
        "the page's title came through",
        events
            .iter()
            .any(
                |event| matches!(event, ViewEvent::TitleChanged { title, .. } if title == "anansi"),
            )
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

    // M7-03: the page's accessibility tree is Chromium's own, and it carries the
    // heading the page has by role and name.
    report.check(
        "the page's accessibility tree carries its heading by role and name",
        wait_for_a11y(&mut engine, view, "heading", "anansi"),
    );

    // The engine capability matrix: DevTools opens as its own window, associated with this
    // windowless view, and CEF reports it while the embedder pumps work.
    report.check(
        "devtools opens for the loaded view",
        engine
            .open_devtools(view)
            .map_err(|error| error.to_string()),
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
        "the page can be zoomed and Chromium lays it out smaller",
        engine
            .set_zoom(view, 1.5)
            .map_err(|error| error.to_string())
            .and_then(|()| {
                wait_for_inner_width(&mut engine, view, |width| width < 700.0, "a zoomed page")
            }),
    );
    report.check(
        "the page still evaluates after a zoom",
        engine
            .evaluate(view, "1 + 1")
            .map_err(|error| error.to_string())
            .and_then(|answer| {
                (answer == "2")
                    .then_some(())
                    .ok_or_else(|| format!("the page answered {answer:?}"))
            }),
    );
    // The rest of the probe sends input at the view's own size, so the page is
    // put back where it started: a check that changed the state for the checks
    // after it would make their failures mean the wrong thing.
    report.check(
        "zooming back restores the page's own size",
        engine
            .set_zoom(view, 1.0)
            .map_err(|error| error.to_string())
            .and_then(|()| {
                wait_for_inner_width(&mut engine, view, |width| width > 700.0, "a page at 100%")
            }),
    );

    // The page's text is searched through Chromium's own find.  The count is the
    // engine's -- the body has the word once and the document's title, which holds it
    // too, is not rendered, so a count of one is the engine's answer and not a count of
    // characters (M2-04).
    report.check(
        "the page's text is found, with the engine's match count",
        wait_for_find(&mut engine, view, EXAMPLE_FIND_QUERY).and_then(|(matches, active)| {
            // Whether a fresh search marks its first match active is the engine's
            // business -- Chromium reports the count and moves on the next pass -- so the
            // count is what this check owns, and the ordinal may only name a match the
            // page has.
            (matches == EXAMPLE_FIND_MATCHES && active <= matches)
                .then_some(())
                .ok_or_else(|| format!("the page reported {active} of {matches} matches"))
        }),
    );
    // The same query again is a *next*: the engine keeps the page's match state, so a
    // repeated search wraps to the same single match instead of losing the count.
    report.check(
        "a repeated search keeps the match the page has",
        wait_for_find(&mut engine, view, EXAMPLE_FIND_QUERY).and_then(|(matches, active)| {
            (matches == EXAMPLE_FIND_MATCHES && active >= 1)
                .then_some(())
                .ok_or_else(|| format!("the second search reported {active} of {matches}"))
        }),
    );
    // The stop is the protocol's empty query: Chromium clears its selection and answers
    // no matches, and the adapter reports that answer itself because `StopFinding` calls
    // no handler.
    report.check(
        "an empty query stops the find and reports no match",
        engine
            .find(view, &FindRequest::new(""))
            .map_err(|error| error.to_string())
            .and_then(|()| {
                let events = drain_events(&mut engine);
                events
                    .iter()
                    .rev()
                    .find_map(|event| match event {
                        ViewEvent::FindChanged {
                            query,
                            matches,
                            active,
                            final_update,
                            ..
                        } if query.is_empty() => Some((*matches, *active, *final_update)),
                        _ => None,
                    })
                    .ok_or_else(|| format!("no stop report arrived: {events:?}"))
                    .and_then(|(matches, active, final_update)| {
                        (matches == 0 && active == 0 && final_update)
                            .then_some(())
                            .ok_or_else(|| {
                                format!(
                                    "the stop reported {active} of {matches}, final {final_update}"
                                )
                            })
                    })
            }),
    );

    let frame_started = Instant::now();
    let first_frame = wait_for_frame(&mut engine, view, rect, scale);
    let first_frame_ms = frame_started.elapsed().as_secs_f64() * 1000.0;
    report.check(
        "a frame of the view's size arrives",
        match first_frame {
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
    let typed_at = Instant::now();
    // The key-to-page pair: how long the page takes to show the text that was
    // forwarded, measured by asking the page itself rather than by trusting the
    // call that delivered it.
    let mut key_to_page = None;
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        engine.drain_events(&mut Vec::new());
        if let Ok(answer) = engine.evaluate(view, "document.getElementById('field').value")
            && answer.contains("hi")
        {
            key_to_page = Some(typed_at.elapsed().as_secs_f64() * 1000.0);
            break;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    report.check(
        "the page shows what was typed into it",
        key_to_page
            .map(|_| ())
            .ok_or_else(|| "the field never showed the typed text".to_owned()),
    );
    // Video: the page's own decoder, driven through the same engine.
    match video_page() {
        None => println!(
            "skipped: ANANSI_VIDEO names no readable WebM, so playback is not on this run's menu (README.md, the testing and CI chapter)"
        ),
        Some(page) => {
            report.check(
                "a page with a video loads",
                engine
                    .navigate(view, &page)
                    .map_err(|error| error.to_string()),
            );
            let _ = wait_for_load(&mut engine);
            // Muted on purpose: the browser's autoplay policy blocks a video with
            // sound until the user asks for it, and a probe that tripped that policy
            // would be testing the policy and not the engine.
            let played = engine
                .evaluate(
                    view,
                    "(function(){var v=document.getElementById('v');v.muted=true;v.play();return v.readyState})()",
                )
                .map_err(|error| error.to_string());
            let playback_started = Instant::now();
            report.check("the page starts its video", played.map(|_| ()));
            let played = wait_for_playback(&mut engine, view)
                .map(|seconds| (seconds, playback_started.elapsed().as_secs_f64()));
            report.check(
                "the video actually plays",
                match played {
                    Some((seconds, wall)) => {
                        println!(
                            "pass: played {seconds:.2} s of media in {wall:.2} s of wall time"
                        );
                        Ok(())
                    }
                    None => Err("the video never advanced past 0.2 s".to_owned()),
                },
            );
            video = played;
        }
    }

    stop::check(&mut report, &mut engine, view);

    report.check(
        "the view is destroyed",
        engine.destroy(view).map_err(|error| error.to_string()),
    );

    let timing =
        |value: Option<f64>| value.map_or_else(|| "null".to_owned(), |value| format!("{value:.3}"));
    println!(
        "timings: {{\"load_ms\":{load_ms:.3},\"first_frame_ms\":{first_frame_ms:.3},\"key_to_page_ms\":{},\"video_media_s\":{},\"video_wall_s\":{}}}",
        timing(key_to_page),
        timing(video.map(|(media, _)| media)),
        timing(video.map(|(_, wall)| wall))
    );

    report.finish("the Chromium adapter passed every check")
}

/// Attach the probe's one view and give it its rectangle and focus.
fn open_view(report: &mut Report, engine: &mut ChromiumEngine) -> (ViewId, Rect, Scale) {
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
    (view, rect, scale)
}

/// The stop-only run: attach a view and prove an in-progress load ends.
fn run_stop_only(engine: &mut ChromiumEngine) -> i32 {
    let mut report = Report {
        failures: Vec::new(),
    };
    let (view, _, _) = open_view(&mut report, engine);
    // CEF creates its browser asynchronously behind the first navigation.  Load
    // one page and drain it so the stop check starts from the same state as the
    // full probe, rather than racing browser creation with an HTTP request.
    report.check(
        "the probe's starting page is asked for",
        engine
            .navigate(view, EXAMPLE_URL)
            .map_err(|error| error.to_string()),
    );
    let started = wait_for_load(engine);
    report.check(
        "the probe's starting page loads",
        has_load_state(&started, LoadState::Finished),
    );
    let _ = drain_events(engine);
    stop::check(&mut report, engine, view);
    report.check(
        "the view is destroyed",
        engine.destroy(view).map_err(|error| error.to_string()),
    );
    report.finish("the CEF-runtime stop probe passed every check")
}

fn drain_events(engine: &mut ChromiumEngine) -> Vec<ViewEvent> {
    let mut events = Vec::new();
    engine.drain_events(&mut events);
    events
}

/// Ask the page for `query` and wait for the engine's settled count.
///
/// CEF counts as it searches, so the report arrives through the find handler rather than
/// from the call: this waits for the one whose `final_update` is set, which is the number
/// a person reads.  A timeout says what it saw instead of hanging, because a probe that
/// never returns is worse than one that fails.
fn wait_for_find(
    engine: &mut ChromiumEngine,
    view: ViewId,
    query: &str,
) -> Result<(u32, u32), String> {
    engine
        .find(view, &FindRequest::new(query))
        .map_err(|error| error.to_string())?;
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut events = Vec::new();
    loop {
        engine.drain_events(&mut events);
        if let Some((matches, active)) = events.iter().rev().find_map(|event| match event {
            ViewEvent::FindChanged {
                view: reported,
                query: reported_query,
                matches,
                active,
                final_update,
            } if *reported == view && reported_query == query && *final_update => {
                Some((*matches, *active))
            }
            _ => None,
        }) {
            return Ok((matches, active));
        }
        if Instant::now() >= deadline {
            return Err(format!("no settled find report arrived: {events:?}"));
        }
        std::thread::sleep(Duration::from_millis(20));
    }
}

fn terminal_load(event: &ViewEvent) -> Option<LoadState> {
    match event {
        ViewEvent::LoadChanged {
            state: state @ (LoadState::Finished | LoadState::Failed),
            ..
        } => Some(*state),
        ViewEvent::LoadChanged { .. }
        | ViewEvent::UrlChanged { .. }
        | ViewEvent::TitleChanged { .. }
        | ViewEvent::Crashed { .. }
        | ViewEvent::NewTabRequest { .. }
        | ViewEvent::PermissionRequest { .. }
        | ViewEvent::FindChanged { .. } => None,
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

/// A page whose only content is a video, from the fixture `ANANSI_VIDEO` names.
///
/// The bytes are inlined as a `data:` URL so the run needs no server and no
/// network, and the fixture is generated (`maak cef` uses `ffmpeg`) rather than
/// committed: a binary in the tree is a binary nobody can read in a diff.
fn video_page() -> Option<String> {
    let path = std::env::var_os("ANANSI_VIDEO")?;
    let bytes = std::fs::read(path).ok()?;
    if bytes.is_empty() {
        return None;
    }
    Some(format!(
        "data:text/html,<title>anansi video</title><video id=v width=160 height=120 autoplay src=\"data:video/webm;base64,{}\"</video>",
        base64(&bytes)
    ))
}

/// Standard base64, which is all a `data:` URL needs and one page of code.
fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            chunk.get(1).copied().unwrap_or(0),
            chunk.get(2).copied().unwrap_or(0),
        ];
        let n = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        for index in 0..4 {
            if index <= chunk.len() {
                out.push(ALPHABET[((n >> (18 - 6 * index)) & 0x3f) as usize] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// Ask the page how far its video has played until it moves or time runs out.
fn wait_for_playback(engine: &mut ChromiumEngine, view: ViewId) -> Option<f64> {
    let deadline = Instant::now() + Duration::from_secs(20);
    while Instant::now() < deadline {
        let reported = engine
            .evaluate(view, "document.getElementById('v').currentTime")
            .ok()?;
        if let Ok(seconds) = reported.parse::<f64>()
            && seconds > 0.2
        {
            return Some(seconds);
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    None
}

/// Ask for a frame until one arrives: OSR paints only after a resize and an
/// invalidation, and CEF decides when.
fn wait_for_frame(
    engine: &mut ChromiumEngine,
    view: ViewId,
    rect: Rect,
    scale: Scale,
) -> Option<anansi_view::Frame> {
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

/// Ask for the view's accessibility tree until it carries a node with this role
/// and this name (M7-03).
///
/// The renderer publishes its AX tree a moment after a load, and a page's tree
/// changes as the page does, so the probe asks until the node is there and says
/// what it last saw when it never is.
fn wait_for_a11y(
    engine: &mut ChromiumEngine,
    view: ViewId,
    role: &str,
    name: &str,
) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut last = String::from("no export was asked for");
    while Instant::now() < deadline {
        match engine.accessibility_tree(view) {
            Ok(text) => match serde_json::from_str::<serde_json::Value>(&text) {
                Ok(tree) => {
                    if a11y_has(&tree, role, name) {
                        return Ok(());
                    }
                    last = format!("the export has no {role} named {name:?} yet: {text}");
                }
                Err(error) => last = format!("the export is not JSON: {error}"),
            },
            Err(error) => last = format!("accessibility_tree failed: {error}"),
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    Err(last)
}

/// Whether an accessibility export has a node with this role and this name.
fn a11y_has(tree: &serde_json::Value, role: &str, name: &str) -> bool {
    let node_role = tree
        .get("role")
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default();
    let node_name = tree
        .get("name")
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default();
    if node_role == role && node_name == name {
        return true;
    }
    tree.get("children")
        .and_then(serde_json::Value::as_array)
        .is_some_and(|children| children.iter().any(|child| a11y_has(child, role, name)))
}
