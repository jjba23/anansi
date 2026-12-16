// anansi-host -- a real page driven through the `frame` backend, with its screenshot asserted.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M6-04 (#4): the headless frame path with a real engine behind it.
//!
//! `host/crates/view-frame` proves the backend contract with the scripted double on
//! every `maak ci`: attach, present, resize, scale, focus, the six input paths, the
//! capability table and the serialised screen's lines.  What that cannot prove is the
//! line #4 left open -- *"CI drives a page through it and asserts a screenshot"* --
//! because the scripted double renders nothing: there are no pixels to look at.
//!
//! This binary puts a real engine behind the same backend.  It attaches a
//! `WebKitEngine` to a `FrameBackend` over the `Screencast` surface, navigates a
//! `data:` page, waits for the frame the engine takes, presents it, reads the bitmap
//! the adapter downloaded, types into the page's field through the backend, resizes
//! through the backend, and asserts what each step produced: the frame and bitmap are
//! the contract's `device_size`, the page's own background colour is in the pixels, the
//! typed text is in the field, the resized frame carries the new size, and the
//! serialised screen has one line per presentation naming the view, the frame and the
//! rectangle.  No display server is started by this test; the adapter's own view needs
//! a mapped GTK surface, which is what `maak conformance-webkit`'s `xvfb-run` gives it
//! (ADR-064).
//!
//! # Skip, not pass
//!
//! Built without the `webkit-runtime` feature (what `maak ci` does, so the gate needs
//! no WebKit), or run where GTK cannot open a display, or where no WebKitGTK is
//! linked, this binary prints the named reason and exits successfully -- the same
//! shape `tests/cef_popup.rs` has.  `maak conformance-webkit` is what runs it with the
//! feature on, and the CI *WebKit conformance* job runs that task.
//!
//! # Why `harness = false`
//!
//! WebKitGTK is GTK 4: the thread that called `gtk_init` owns the default main
//! context, and the adapter pumps it from every engine call (ADR-064).  A libtest
//! case runs on a worker thread, so the engine is built, driven and dropped on the
//! process's main thread here, the way the probe and the bench harness do it.

fn main() {
    #[cfg(not(feature = "webkit-runtime"))]
    println!(
        "skipped: this test binary was built without the webkit-runtime feature, so it cannot drive a real WebKit page through the frame backend (maak ci builds it without the engine; maak conformance-webkit enables the feature)"
    );
    #[cfg(feature = "webkit-runtime")]
    match engine_check::run() {
        Ok(engine_check::Outcome::Passed(report)) => println!("{report}"),
        Ok(engine_check::Outcome::Skipped(reason)) => println!("skipped: {reason}"),
        Err(reason) => {
            eprintln!("FAIL: {reason}");
            std::process::exit(1);
        }
    }
}

/// The check itself, compiled only where WebKitGTK is linked.
///
/// Without the `webkit-runtime` feature `WebKitEngine` is the adapter's
/// always-compiled stub, which answers only that it cannot drive WebKit; the
/// engine's own methods -- `navigate`, `take_frame`, `take_bitmap`, `evaluate` --
/// exist only with the feature, so the code that calls them lives behind the same
/// gate (the same shape `host/crates/engine-webkit/tests/conformance.rs` has, whose
/// test target requires the feature).
#[cfg(feature = "webkit-runtime")]
mod engine_check {
    /// What went wrong, or why this machine could not take part.
    pub(super) enum Outcome {
        /// The check ran and passed; the string is the line a CI log reads.
        Passed(String),
        /// The check could not run here, for a named reason.
        Skipped(String),
    }

    use std::path::PathBuf;
    use std::time::{Duration, Instant};

    use anansi_engine_webkit::WebKitEngine;
    use anansi_view::{
        Bitmap, Damage, Engine, KeyEvent, KeyState, LoadState, Modifiers, Point, PointerButton,
        PointerEvent, Rect, Scale, Size, ViewBackend, ViewEvent, ViewId, device_size,
    };
    use anansi_view_frame::{FrameBackend, Screencast};

    /// The rectangle the page is attached at: 640×360 logical points at scale 1.
    const RECT: Rect = Rect::from_size(Size::new(640, 360));

    /// The rectangle the page is resized to, so the next frame's size is a second fact.
    const RESIZED: Rect = Rect::from_size(Size::new(480, 270));

    /// How long any one step waits for the engine before failing.
    const DEADLINE: Duration = Duration::from_secs(30);

    /// How finely a wait polls the engine.
    const POLL: Duration = Duration::from_millis(5);

    /// The page: a red background and one field at the top-left corner where a click
    /// lands and typed text is inserted.
    ///
    /// The colour is written as `rgb(255,0,0)` and not as `#ff0000`: a `#` in a `data:`
    /// URL starts the URL's fragment, and the page would have arrived with a `red`
    /// background instead.
    const PAGE: &str = "data:text/html,<title>anansi view-frame</title><body style='margin:0;background:rgb(255,0,0)'><input id=field style='position:absolute;left:0;top:0;width:200px;height:40px'>";

    /// What the test evaluates to read the field back.
    const FIELD_VALUE: &str = "document.getElementById('field').value";

    /// The point a click lands on: inside the field.
    const FIELD_POINT: Point = Point::new(20, 20);

    /// The text the test types.
    const TYPED: &str = "framed";

    /// The view the whole check drives.
    const VIEW: ViewId = ViewId::new(1);

    /// Drive one real page through the frame backend, asserting every step.
    pub(super) fn run() -> Result<Outcome, String> {
        let mut engine = match WebKitEngine::new() {
            Ok(engine) => engine,
            Err(reason) => {
                // A build with the feature and a machine with no display cannot map the
                // GTK surface a snapshot needs (ADR-064), and a build without WebKitGTK
                // says so in its own sentence.  Either way it is a named skip.
                return Ok(Outcome::Skipped(reason.to_owned()));
            }
        };
        // The backend takes its engine by value and never hands it back, so the test
        // keeps a handle of its own: `WebKitEngine` is a clone of the one GTK world, which
        // is how this test reads the bitmap the frame names and evaluates the field.
        let screen = temp_path();
        let surface = Screencast::create(&screen).map_err(|error| {
            format!(
                "the screencast {} cannot be opened: {error}",
                screen.display()
            )
        })?;
        let mut backend = FrameBackend::new(surface);

        backend
            .attach(VIEW, Box::new(engine.clone()), RECT, Scale::ONE)
            .map_err(|error| format!("attaching {VIEW} to the frame backend failed: {error}"))?;
        if !backend.is_attached(VIEW) {
            return Err("the backend reported the view unattached after attaching it".to_owned());
        }

        engine
            .navigate(VIEW, PAGE)
            .map_err(|error| format!("navigate failed: {error}"))?;
        wait_loaded(&mut backend, VIEW, PAGE)?;

        // The engine's own frame, presented through the backend: the whole point of the
        // exercise is that the frame travels the display path a headless run would use.
        let frame = wait_frame(&mut engine, VIEW)?;
        let bitmap = engine
            .take_bitmap(VIEW, frame.serial())
            .ok_or_else(|| format!("the frame of {VIEW} had no downloadable bitmap"))?;
        let presented = backend
            .present(frame, RECT, Scale::ONE, Damage::Full)
            .map_err(|error| {
                format!("presenting a frame through the frame backend failed: {error}")
            })?;
        assert_frame(
            &bitmap,
            presented.size,
            device_size(RECT, Scale::ONE),
            "the first frame",
        )?;

        // The page's background is in the pixels: the screenshot is the page's own
        // rendering and not an empty buffer the right size.
        let background = pixel(
            &bitmap,
            presented.size,
            presented.size.width / 2,
            presented.size.height - 8,
        );
        if !(background[2] >= 200 && background[1] <= 60 && background[0] <= 60) {
            return Err(format!(
                "the page's red background is not in the frame: the pixel at the middle of the bottom edge is b={} g={} r={} a={}",
                background[0], background[1], background[2], background[3]
            ));
        }

        // Input reaches the engine through the same contract the window path uses: the
        // view is focused, the field is focused inside the page, and then a click, a key
        // and text go through the backend.
        //
        // The page's own editing focus is set by script for the reason the budget harness
        // records: the adapter's `pointer` dispatches DOM events rather than a GTK input
        // event, so a synthetic click does not move the page's editing focus the way a
        // real one does (M9-09's `measure_input_to_frame`).
        backend
            .focus(VIEW, true)
            .map_err(|error| format!("focusing through the backend failed: {error}"))?;
        engine
            .evaluate(VIEW, "document.getElementById('field').focus()")
            .map_err(|error| format!("focusing the field failed: {error}"))?;
        backend
            .pointer(
                VIEW,
                &PointerEvent::pressed(FIELD_POINT, PointerButton::Primary),
            )
            .map_err(|error| format!("a press through the backend failed: {error}"))?;
        backend
            .pointer(
                VIEW,
                &PointerEvent::released(FIELD_POINT, PointerButton::Primary),
            )
            .map_err(|error| format!("a release through the backend failed: {error}"))?;
        backend
            .key(
                VIEW,
                &KeyEvent {
                    key: "a".to_owned(),
                    state: KeyState::Pressed,
                    repeat: false,
                    modifiers: Modifiers::NONE,
                    native_code: None,
                },
            )
            .map_err(|error| format!("a key through the backend failed: {error}"))?;
        backend
            .text(VIEW, TYPED)
            .map_err(|error| format!("text through the backend failed: {error}"))?;
        let typed = wait_value(&mut backend, &mut engine, TYPED)?;

        // A resize through the backend reaches the engine and sizes the next frame.
        backend
            .resize(VIEW, RESIZED)
            .map_err(|error| format!("a resize through the backend failed: {error}"))?;
        let resized = wait_frame(&mut engine, VIEW)?;
        let resized_bitmap = engine
            .take_bitmap(VIEW, resized.serial())
            .ok_or_else(|| format!("the resized frame of {VIEW} had no downloadable bitmap"))?;
        let presented_resized = backend
            .present(resized, RESIZED, Scale::ONE, Damage::Full)
            .map_err(|error| format!("presenting the resized frame failed: {error}"))?;
        let expected = device_size(RESIZED, Scale::ONE);
        assert_frame(
            &resized_bitmap,
            presented_resized.size,
            expected,
            "the resized frame",
        )?;
        if presented_resized.size != expected {
            return Err(format!(
                "the resized frame is {}, not the contract's {expected}",
                presented_resized.size
            ));
        }

        // The serialised screen: one line per present, and the file is the artifact.
        backend.surface_mut().flush().map_err(|error| {
            format!("the screencast {} did not flush: {error}", screen.display())
        })?;
        let lines = std::fs::read_to_string(&screen).map_err(|error| {
            format!(
                "the screencast {} cannot be read: {error}",
                screen.display()
            )
        })?;
        let lines: Vec<&str> = lines.lines().collect();
        if lines.len() != 2 {
            return Err(format!(
                "the screencast has {} line(s), not one per present (2): {lines:?}",
                lines.len()
            ));
        }
        if !lines[0].contains("view 1 frame") || !lines[0].contains("640x360 at 0,0") {
            return Err(format!(
                "the first screencast line is not the first presentation: {:?}",
                lines[0]
            ));
        }
        if !lines[1].contains("480x270 at 0,0") {
            return Err(format!(
                "the second screencast line is not the resized presentation: {:?}",
                lines[1]
            ));
        }

        backend
            .destroy(VIEW)
            .map_err(|error| format!("destroying {VIEW} through the backend failed: {error}"))?;
        if backend.is_attached(VIEW) {
            return Err(
                "the backend still reports the view attached after destroying it".to_owned(),
            );
        }
        let _ = std::fs::remove_file(&screen);

        Ok(Outcome::Passed(format!(
            "a real WebKit page was driven through the frame backend: {}x{} frame presented (the page's background and the typed {typed:?} in its field), resized to {}x{}, two screencast lines written to {}",
            presented.size.width,
            presented.size.height,
            presented_resized.size.width,
            presented_resized.size.height,
            screen.display()
        )))
    }

    /// A fresh path for this run's screencast, in the temporary directory.
    fn temp_path() -> PathBuf {
        std::env::temp_dir().join(format!(
            "anansi-view-frame-{}.screencast",
            std::process::id()
        ))
    }

    /// Wait until `view` reports `url`'s load finished, reading the events through the
    /// backend -- the path a headless caller polls.
    fn wait_loaded<S: anansi_view::Surface>(
        backend: &mut FrameBackend<S>,
        view: ViewId,
        url: &str,
    ) -> Result<(), String> {
        let deadline = Instant::now() + DEADLINE;
        let mut events = Vec::new();
        loop {
            backend.poll_events(&mut events);
            for event in &events {
                match event {
                    ViewEvent::LoadChanged {
                        view: seen,
                        state: LoadState::Finished,
                        url: reported,
                        ..
                    } if *seen == view && reported == url => return Ok(()),
                    ViewEvent::LoadChanged {
                        view: seen,
                        state: LoadState::Failed,
                        url: reported,
                        error,
                    } if *seen == view && reported == url => {
                        return Err(format!(
                            "{view} failed to load {url}: {}",
                            error
                                .clone()
                                .unwrap_or_else(|| "no reason given".to_owned())
                        ));
                    }
                    _ => {}
                }
            }
            if Instant::now() >= deadline {
                return Err(format!(
                    "{view} did not finish loading {url} within {DEADLINE:?}"
                ));
            }
            std::thread::sleep(POLL);
        }
    }

    /// Poll `take_frame` until the engine hands one over.
    fn wait_frame(engine: &mut WebKitEngine, view: ViewId) -> Result<anansi_view::Frame, String> {
        let deadline = Instant::now() + DEADLINE;
        loop {
            match engine.take_frame(view).map_err(|error| error.to_string())? {
                Some(frame) => return Ok(frame),
                None if Instant::now() >= deadline => {
                    return Err(format!("{view} produced no frame within {DEADLINE:?}"));
                }
                None => std::thread::sleep(POLL),
            }
        }
    }

    /// Wait until the page's field holds the typed text.
    ///
    /// The engine's input is asynchronous -- a text event becomes an editing command
    /// the web process applies -- so the value is polled until it has the text or the
    /// deadline passes.  Every engine call pumps the GLib context, which is what lets
    /// the web process's reply arrive while this loop waits.
    fn wait_value(
        backend: &mut FrameBackend<Screencast>,
        engine: &mut WebKitEngine,
        typed: &str,
    ) -> Result<String, String> {
        let deadline = Instant::now() + DEADLINE;
        loop {
            let mut discard = Vec::new();
            backend.poll_events(&mut discard);
            let value = engine
                .evaluate(VIEW, FIELD_VALUE)
                .map_err(|error| format!("evaluating the field failed: {error}"))?;
            if value.ends_with(typed) || Instant::now() >= deadline {
                if value.ends_with(typed) {
                    return Ok(value);
                }
                return Err(format!(
                    "the field holds {value:?} after {DEADLINE:?}, not the typed {typed:?}"
                ));
            }
            std::thread::sleep(POLL);
        }
    }

    /// Require a frame's bitmap to be the contract's size and not an empty buffer.
    fn assert_frame(
        bitmap: &Bitmap,
        presented: Size,
        expected: Size,
        which: &str,
    ) -> Result<(), String> {
        if presented != expected {
            return Err(format!(
                "{which} is {presented}, not the contract's {expected}"
            ));
        }
        if bitmap.size() != presented {
            return Err(format!(
                "{which}'s bitmap is {}, not the presented {presented}",
                bitmap.size()
            ));
        }
        if bitmap.bytes().iter().all(|byte| *byte == 0) {
            return Err(format!("{which}'s bitmap is entirely zero"));
        }
        Ok(())
    }

    /// The premultiplied BGRA pixel at `(x, y)`.
    fn pixel(bitmap: &Bitmap, size: Size, x: u32, y: u32) -> [u8; 4] {
        let offset = ((y * size.width + x) * 4) as usize;
        let bytes = bitmap.bytes();
        [
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ]
    }
}
