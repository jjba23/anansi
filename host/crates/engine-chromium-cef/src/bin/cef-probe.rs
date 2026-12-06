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
            "skipped: NAVIGISTO_VIDEO names no readable WebM, so playback is not on this run's menu (README.org, Section 9)"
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

/// A page whose only content is a video, from the fixture `NAVIGISTO_VIDEO` names.
///
/// The bytes are inlined as a `data:` URL so the run needs no server and no
/// network, and the fixture is generated (`maak cef` uses `ffmpeg`) rather than
/// committed: a binary in the tree is a binary nobody can read in a diff.
fn video_page() -> Option<String> {
    let path = std::env::var_os("NAVIGISTO_VIDEO")?;
    let bytes = std::fs::read(path).ok()?;
    if bytes.is_empty() {
        return None;
    }
    Some(format!(
        "data:text/html,<title>navigisto video</title><video id=v width=160 height=120 autoplay src=\"data:video/webm;base64,{}\"</video>",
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
        if let Ok(seconds) = reported.parse::<f64>() {
            if seconds > 0.2 {
                return Some(seconds);
            }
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
