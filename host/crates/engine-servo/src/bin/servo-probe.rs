// anansi-engine-servo -- the real-Servo probe (M12, ADR-082).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Drive one real `libservo` page through the engine contract and report what it
//! did (M12, ADR-082).
//!
//! Servo is experimental and never a release gate: the probe is this adapter's
//! evidence for every `yes` in its Section 3.6 audit and every gap it claims.
//! `maak servo-probe` builds it with `servo-runtime`; a build without the feature
//! cannot build the binary at all (`required-features`), and `maak servo-probe`
//! says so with a named skip.
//!
//! It is a binary, not a `#[test]`, because libservo's embedder is `Rc`-based and
//! drives its own event loop on the thread that initialised it, and libtest runs
//! tests on threads it spawns.

use std::io::Write as _;
use std::path::PathBuf;
use std::time::{Duration, Instant};

// libservo's SpiderMonkey teardown aborts on a process exit after the work is
// done (`pthread_mutex_destroy failed: Device or resource busy` in a background
// runtime thread).  Like the CEF capture probe, this binary exits through
// `_exit` once it has printed its result: nothing is left to flush but stdout,
// which is flushed first.
unsafe extern "C" {
    fn _exit(status: i32) -> !;
}

use anansi_engine_servo::{EXAMPLE_ANSWER, EXAMPLE_SCRIPT, EXAMPLE_URL, ServoEngine, bootstrap};
use anansi_view::{
    Engine, EngineCapability, EngineError, KeyEvent, KeyState, LoadState, PointerButton,
    PointerEvent, Rect, Scale, Size, ViewEvent, ViewId,
};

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

/// Drain events until `predicate` holds, or the deadline passes.
fn wait_for_events(
    engine: &mut ServoEngine,
    timeout: Duration,
    predicate: impl Fn(&[ViewEvent]) -> bool,
) -> Vec<ViewEvent> {
    let deadline = Instant::now() + timeout;
    let mut events = Vec::new();
    loop {
        engine.drain_events(&mut events);
        if predicate(&events) || Instant::now() >= deadline {
            return events;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Ask the engine for a frame until one is produced, or the deadline passes.
fn wait_for_frame(
    engine: &mut ServoEngine,
    view: ViewId,
    timeout: Duration,
) -> Option<(anansi_view::Frame, anansi_view::Bitmap)> {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if let Ok(Some(frame)) = engine.take_frame(view)
            && let Some(bitmap) = engine.take_bitmap(view, frame.serial())
        {
            return Some((frame, bitmap));
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    None
}

/// Wait for `script` to answer a number below `ceiling` (used after a zoom, when
/// the page lays itself out at the new scale asynchronously).
fn wait_for_width(
    engine: &mut ServoEngine,
    view: ViewId,
    predicate: impl Fn(f64) -> bool,
    what: &str,
) -> Result<(), String> {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let answer = engine
            .evaluate(view, "window.innerWidth")
            .map_err(|error| error.to_string())?;
        let width = answer
            .parse::<f64>()
            .map_err(|error| format!("innerWidth answered {answer:?}: {error}"))?;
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

fn main() {
    if let Err(reason) = bootstrap() {
        println!("skipped: {reason}");
        return;
    }
    let mut engine = match ServoEngine::new() {
        Ok(engine) => engine,
        Err(reason) => {
            println!("skipped: {reason}");
            return;
        }
    };
    let mut report = Report {
        failures: Vec::new(),
    };

    report.check(
        "the engine says who it is",
        (engine.name() == "servo")
            .then_some(())
            .ok_or_else(|| format!("it calls itself {:?}", engine.name())),
    );
    let capabilities = engine.capabilities();
    for capability in [
        EngineCapability::Navigate,
        EngineCapability::Reload,
        EngineCapability::Zoom,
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
    let rect = Rect::from_size(Size::new(640, 480));
    let scale = Scale::new(1.0).expect("1.0 is a scale");
    let attached = engine
        .attach(view, rect, scale)
        .map_err(|error| error.to_string())
        .is_ok();
    report.check(
        "a view attaches on a software rendering surface",
        attached
            .then_some(())
            .ok_or_else(|| "attach failed".to_owned()),
    );
    if !attached {
        let _ = report.finish("the Servo probe could not attach a view");
        std::process::exit(1);
    }

    report.check(
        "a real page is asked for",
        engine
            .navigate(view, EXAMPLE_URL)
            .map_err(|error| error.to_string()),
    );
    let events = wait_for_events(&mut engine, Duration::from_secs(30), |events| {
        events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished,
                    url,
                    ..
                } if url == EXAMPLE_URL
            )
        })
    });
    report.check(
        "the load reports it started",
        events
            .iter()
            .any(|event| {
                matches!(
                    event,
                    ViewEvent::LoadChanged {
                        state: LoadState::Started,
                        ..
                    }
                )
            })
            .then_some(())
            .ok_or_else(|| format!("no started event in {events:?}")),
    );
    report.check(
        "the load finished",
        events
            .iter()
            .any(|event| {
                matches!(
                    event,
                    ViewEvent::LoadChanged {
                        state: LoadState::Finished,
                        ..
                    }
                )
            })
            .then_some(())
            .ok_or_else(|| format!("no finished event in {events:?}")),
    );
    report.check(
        "the page's title came through",
        events
            .iter()
            .any(|event| matches!(event, ViewEvent::TitleChanged { title, .. } if title == "anansi servo"))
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
        "the page can be zoomed and Servo lays it out smaller",
        engine
            .set_zoom(view, 1.5)
            .map_err(|error| error.to_string())
            .and_then(|()| {
                wait_for_width(&mut engine, view, |width| width < 500.0, "a zoomed page")
            }),
    );
    report.check(
        "zooming back restores the page's own size",
        engine
            .set_zoom(view, 1.0)
            .map_err(|error| error.to_string())
            .and_then(|()| {
                wait_for_width(&mut engine, view, |width| width > 600.0, "a page at 100%")
            }),
    );

    let frame = wait_for_frame(&mut engine, view, Duration::from_secs(20));
    report.check(
        "a frame of the view's size arrives and more than one colour is in it",
        frame
            .as_ref()
            .map(|(frame, bitmap)| {
                let size = bitmap.size();
                if frame.size() != size || size != Size::new(640, 480) {
                    return Err(format!(
                        "the frame is {}x{}, not 640x480",
                        size.width, size.height
                    ));
                }
                let mut colours = std::collections::HashSet::new();
                for pixel in bitmap.bytes().as_chunks::<4>().0 {
                    colours.insert([pixel[0], pixel[1], pixel[2], pixel[3]]);
                    if colours.len() > 1 {
                        break;
                    }
                }
                if colours.len() < 2 {
                    return Err("the frame is one colour".to_owned());
                }
                Ok(())
            })
            .unwrap_or_else(|| Err("no frame arrived within the deadline".to_owned())),
    );

    report.check(
        "a key reaches the page",
        (|| {
            engine
                .evaluate(view, "document.getElementById('field').focus()")
                .map_err(|error| error.to_string())?;
            engine
                .key(
                    view,
                    &KeyEvent {
                        key: "b".to_owned(),
                        state: KeyState::Pressed,
                        repeat: false,
                        modifiers: anansi_view::Modifiers::NONE,
                        native_code: None,
                    },
                )
                .map_err(|error| error.to_string())?;
            engine
                .key(
                    view,
                    &KeyEvent {
                        key: "b".to_owned(),
                        state: KeyState::Released,
                        repeat: false,
                        modifiers: anansi_view::Modifiers::NONE,
                        native_code: None,
                    },
                )
                .map_err(|error| error.to_string())?;
            let mut last = String::new();
            let deadline = Instant::now() + Duration::from_secs(5);
            while Instant::now() < deadline {
                last = engine
                    .evaluate(view, "document.getElementById('field').value")
                    .map_err(|error| error.to_string())?;
                if last.contains('b') {
                    return Ok(());
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(format!(
                "the field never showed the typed key (last {last:?})"
            ))
        })(),
    );

    report.check(
        "typed text reaches the page's field",
        (|| {
            engine
                .evaluate(view, "document.getElementById('field').focus()")
                .map_err(|error| error.to_string())?;
            engine
                .text(view, "anansi")
                .map_err(|error| error.to_string())?;
            let mut last = String::new();
            let deadline = Instant::now() + Duration::from_secs(5);
            while Instant::now() < deadline {
                last = engine
                    .evaluate(view, "document.getElementById('field').value")
                    .map_err(|error| error.to_string())?;
                if last.contains("anansi") {
                    return Ok(());
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(format!("the field answered {last:?}"))
        })(),
    );

    report.check(
        "the pointer reaches the page",
        (|| {
            let position = anansi_view::Point::new(20, 20);
            engine
                .pointer(view, &PointerEvent::moved(position))
                .map_err(|error| error.to_string())?;
            engine
                .pointer(
                    view,
                    &PointerEvent {
                        action: anansi_view::PointerAction::Pressed,
                        position,
                        button: Some(PointerButton::Primary),
                        modifiers: anansi_view::Modifiers::NONE,
                    },
                )
                .map_err(|error| error.to_string())
        })(),
    );

    report.check(
        "a screenshot is written as a 24-bit BMP",
        (|| {
            let path: PathBuf =
                std::env::temp_dir().join(format!("anansi-servo-probe-{}.bmp", std::process::id()));
            engine
                .save_screenshot(view, &path)
                .map_err(|error| error.to_string())?;
            let bytes = std::fs::read(&path).map_err(|error| error.to_string())?;
            let _ = std::fs::remove_file(&path);
            if bytes.len() < 54 || !bytes.starts_with(b"BM") {
                return Err(format!(
                    "the file starts with {:?}, not a BMP header",
                    bytes.get(..2).unwrap_or(&bytes)
                ));
            }
            let bits = u16::from_le_bytes([bytes[28], bytes[29]]);
            if bits != 24 {
                return Err(format!("the BMP is {bits} bits per pixel, not 24"));
            }
            Ok(())
        })(),
    );

    report.check(
        "stop refuses by name on this experimental adapter",
        match engine.stop(view) {
            Err(EngineError::Unsupported { capability, .. }) => (capability
                == EngineCapability::Stop)
                .then_some(())
                .ok_or_else(|| format!("stop refused with {capability} named instead")),
            other => Err(format!("stop answered {other:?}, not a named refusal")),
        },
    );

    report.check(
        "a document-start preload refuses by name",
        match engine.set_preload_scripts(view, &["window.__anansi='x'".to_owned()]) {
            Err(EngineError::Unsupported { capability, .. }) => (capability
                == EngineCapability::Preload)
                .then_some(())
                .ok_or_else(|| format!("preload refused with {capability} named instead")),
            other => Err(format!("preload answered {other:?}, not a named refusal")),
        },
    );

    report.check(
        "the view is destroyed",
        engine.destroy(view).map_err(|error| error.to_string()),
    );

    let code = report.finish("the experimental Servo adapter passed every check");
    let _ = std::io::stdout().flush();
    // SAFETY: `_exit` ends the process without running destructors; the probe has
    // printed its result, flushed it, and owns no state that needs unwinding.
    unsafe { _exit(code) }
}
