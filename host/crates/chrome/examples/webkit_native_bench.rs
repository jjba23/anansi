// anansi-chrome -- the windowed WebKit session's latency, measured (issue #48).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The windowed WebKit session's own numbers: first frame, input to paint and one
//! call's round trip across the engine-control wire (ADR-080).
//!
//! `maak bench-webkit` measures the *off-screen* WebKit adapter in the host's own
//! process (ADR-064, ADR-072): each view is a `WebKitWebView` in a minimized window,
//! and every frame is a snapshot resampled and carried through the page surface.  A
//! windowed WebKit session hosts the adapter *in* `anansi-window` (ADR-080): the
//! widget is the pane, there is no snapshot and no page surface, and every engine
//! call is one line across the window's pipe, answered on the window's 4 ms poll.
//! That trade was argued in prose; this harness measures it.
//!
//! # What is measured
//!
//! 1. **`first_frame`.**  A fresh view is attached, shown in a 1280x720 pane,
//!    navigated to a `data:` page with a red body, and the time until the red pixel
//!    appears on the window's display is one sample.  It is attach + navigate + the
//!    page's first painted frame, timed through the host's `WindowEngine` (the
//!    engine-control wire, ADR-080) the way the host calls it.
//! 2. **`input_to_paint`.**  On a loaded view with a focused field, a typed
//!    character is sent through the wire (`Engine::text`); the page's `input`
//!    handler flips the body from red to blue, and the time from before the call to
//!    the blue pixel on the display is one sample.  The handler counts its events,
//!    so the run requires every input to reach the page.
//! 3. **`call_round_trip`.**  One `evaluate` across the wire: the time from before
//!    the call to its answer is one sample, so the wire and the window's poll have
//!    a number of their own rather than a guess.
//!
//! All three are nearest-rank histograms, written to
//! `reports/bench/webkit-native.json` in the shape `reports/bench/webkit.json` uses
//! (`count`, `p50_ms`, `p95_ms`, `p99_ms`, `max_ms`).  `scripts/budget-gate.scm
//! --webkit-native` compares them against `config/budgets.scm`'s
//! `webkit-native-scenarios`.
//!
//! # How the paint is observed
//!
//! The harness opens a private `Xvfb` screen (no window manager, so the chrome
//! window is the root's only client at its top-left corner), starts the real
//! `anansi-window --engine webkit` through [`ChromeWindow`], and reads pixels with
//! Xlib's `XGetImage`/`XGetPixel` loaded at run time -- the same way the windowed
//! tests load XTest.  A pixel poll is a sub-millisecond X round trip, so the
//! reading does not swamp a number that is itself tens of milliseconds.  A
//! machine without `Xvfb` (or with no X11 library to read a pixel, or no display
//! for GTK) prints `skipped:` with the reason and writes no artifact, exactly as
//! the off-screen WebKit bench does.
//!
//! # Why this has its own `main` and re-execs itself
//!
//! `Xvfb` must be running before `anansi-window` opens its display, and the
//! harness needs to read that display from the process that owns the window.  The
//! parent starts `Xvfb`, re-executes this binary with `DISPLAY` pointing at it, and
//! stops the server on the way out; the child runs the measurements.  This is the
//! same shape `host/crates/chrome/tests/native_engine.rs` uses, and it is why
//! `std::env::set_var` is never called (unsafe in edition 2024).

use std::env;
use std::ffi::{c_char, c_int, c_uint, c_ulong, c_void};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anansi_chrome::{ChromeState, ChromeWindow, HostedEngine, Pane, WindowState};
use anansi_view::{Engine, LoadState, Rect, Scale, Size, ViewEvent, ViewId};
use serde::Serialize;

/// The variable that tells a re-run of this binary that it is the measuring child.
const CHILD_MARKER: &str = "ANANSI_NATIVE_BENCH_CHILD";

/// Where the artifact is written, beside `reports/bench/webkit.json`.
const ARTIFACT_PATH: &str = "reports/bench/webkit-native.json";

/// The pane the page lives in: the same 1280x720 rectangle the off-screen bench
/// measures, at the top-left of the window's page area.
const PANE: Rect = Rect::new(0, 0, Size::new(1280, 720));

/// The display scale every timed scenario runs at: one, like the off-screen bench.
const SCALE: Scale = Scale::ONE;

/// The screen the private Xvfb serves.  Wider and taller than the window so a
/// pixel outside the window exists for the dark checks.
const SCREEN: &str = "1400x1000x24";

/// Where a pixel inside the pane is read: away from the field at the top-left.
const INSIDE: (u32, u32) = (100, 100);

/// How many fresh views the first-frame scenario measures.
const FIRST_FRAME_SAMPLES: usize = 20;

/// How many typed inputs the input-to-paint scenario measures.
const INPUT_SAMPLES: usize = 20;

/// How many `evaluate` calls the round-trip scenario measures.
const ROUND_TRIP_SAMPLES: usize = 30;

/// How long any one measurement waits before failing.
const DEADLINE: Duration = Duration::from_secs(30);

/// How long the parent waits for Xvfb's socket to appear.
const XVFB_START: Duration = Duration::from_secs(5);

/// How long the parent gives Xvfb to stop before it is killed.
const XVFB_STOP: Duration = Duration::from_secs(3);

/// The first-frame page: a red body and a fresh title per sample, so no two
/// samples share a cache entry.  No network is touched.
fn first_frame_url(index: usize) -> String {
    format!(
        "data:text/html,<title>native bench {index}</title>\
         <body style='margin:0;background:%23ff0000'></body>"
    )
}

/// The interaction page: a red body and one field at the top-left.  The `input`
/// listener that flips the body to blue is installed by script after the load, so
/// the page itself is plain HTML and the data URL carries no script quoting.
const INTERACTION_URL: &str = "data:text/html,<title>native bench input</title>\
<body style='margin:0;background:%23ff0000'>\
<input id=f style='position:absolute;left:0;top:0;width:200px;height:40px'>\
</body>";

/// A histogram: the values, and the three numbers a budget is written against.
/// The shape is `reports/bench/webkit.json`'s, so the budget gate reads both with
/// one rule (nearest rank).
#[derive(Clone, Debug, Serialize)]
struct Histogram {
    /// How many samples the histogram was built from.
    count: usize,
    /// The median, in milliseconds.
    p50_ms: f64,
    /// The 95th percentile, in milliseconds: the number a budget is about.
    p95_ms: f64,
    /// The 99th percentile, in milliseconds.
    p99_ms: f64,
    /// The largest sample, in milliseconds.
    max_ms: f64,
}

impl Histogram {
    /// Build the histogram from raw samples, in milliseconds.
    fn of(mut samples: Vec<f64>) -> Self {
        assert!(!samples.is_empty(), "a histogram needs at least one sample");
        samples.sort_by(|left, right| left.partial_cmp(right).expect("finite samples"));
        let at = |percentile: f64| {
            let rank = ((percentile / 100.0) * samples.len() as f64).ceil() as usize;
            samples[rank.clamp(1, samples.len()) - 1]
        };
        Self {
            count: samples.len(),
            p50_ms: at(50.0),
            p95_ms: at(95.0),
            p99_ms: at(99.0),
            max_ms: *samples.last().expect("not empty"),
        }
    }
}

/// The rectangle the timed scenarios ran at, recorded so two runs are compared
/// at the same size.
#[derive(Clone, Debug, Serialize)]
struct RectRecord {
    width: u32,
    height: u32,
    scale: f64,
}

/// What the artifact says was not measured, and why.
#[derive(Clone, Debug, Serialize)]
struct Gaps {
    unmeasured: Vec<String>,
}

/// The whole artifact, in `reports/bench/webkit.json`'s style.
#[derive(Clone, Debug, Serialize)]
struct Artifact {
    generated_at_unix: u64,
    host: String,
    webkit_version: String,
    rect: RectRecord,
    /// attach + navigate + the first painted frame, per fresh view.
    first_frame: Histogram,
    /// typed text through the wire to the page's repaint, per sample.
    input_to_paint: Histogram,
    /// one `evaluate` across the engine-control wire, per call.
    call_round_trip: Histogram,
    gaps: Gaps,
}

/// Milliseconds, as a float, from a [`Duration`].
fn elapsed_ms(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

/// The state the window is shown: one mode line and the panes the core would show.
fn state(panes: Vec<Pane>) -> WindowState {
    WindowState::new(
        ChromeState::mode_line("about:native-bench", "native bench", LoadState::Finished),
        panes,
    )
}

fn main() -> ExitCode {
    if env::var_os(CHILD_MARKER).is_some() {
        return match child() {
            Ok(()) => ExitCode::SUCCESS,
            Err(reason) => {
                eprintln!("webkit-native-bench: {reason}");
                ExitCode::FAILURE
            }
        };
    }
    match parent() {
        Ok(()) => ExitCode::SUCCESS,
        Err(reason) => {
            eprintln!("webkit-native-bench: {reason}");
            ExitCode::FAILURE
        }
    }
}

/// Start a private Xvfb, re-run this binary on it, and stop the server.
fn parent() -> Result<(), String> {
    let Some(xvfb) = xvfb_program() else {
        println!(
            "skipped: `Xvfb` is not on PATH (set ANANSI_XVFB to an Xvfb binary), so the \
             windowed WebKit bench cannot open a display of its own"
        );
        return Ok(());
    };
    stage_window_program()?;
    let number = free_display()?;
    let display = format!(":{number}");
    let mut server = Command::new(&xvfb)
        .args(["-screen", "0", SCREEN, "-nolisten", "tcp"])
        .arg(&display)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| format!("Xvfb could not be started: {error}"))?;
    let result = wait_for_display(&mut server, number).and_then(|()| run_child(&display));
    stop_xvfb(&mut server, number);
    let stdout = result?;
    if !stdout.trim().is_empty() {
        print!("{stdout}");
    }
    Ok(())
}

/// Wait until Xvfb has made its socket, or fail with its own exit.
fn wait_for_display(server: &mut Child, number: u32) -> Result<(), String> {
    let socket = format!("/tmp/.X11-unix/X{number}");
    let deadline = Instant::now() + XVFB_START;
    loop {
        if let Some(status) = server
            .try_wait()
            .map_err(|error| format!("Xvfb could not be checked: {error}"))?
        {
            return Err(format!(
                "Xvfb exited with {status} before display :{number} was ready"
            ));
        }
        if Path::new(&socket).exists() {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(format!("Xvfb did not open {socket} within {XVFB_START:?}"));
        }
        sleep(Duration::from_millis(20));
    }
}

/// Run this binary as the measuring child on `display` and return its output.
fn run_child(display: &str) -> Result<String, String> {
    let program = env::current_exe().map_err(|error| format!("this binary is unknown: {error}"))?;
    let output = Command::new(&program)
        .env("DISPLAY", display)
        .env_remove("WAYLAND_DISPLAY")
        .env(CHILD_MARKER, "1")
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("the measuring child could not be started: {error}"))?;
    let stdout = String::from_utf8_lossy(&output.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    if !output.status.success() {
        return Err(format!(
            "the windowed WebKit bench failed ({}):\n{stderr}",
            output.status
        ));
    }
    Ok(stdout)
}

/// Stop the private Xvfb cleanly, so its lock and socket are removed, and kill it
/// when it does not stop in time.
fn stop_xvfb(server: &mut Child, number: u32) {
    let _ = Command::new("kill")
        .args(["-TERM", &server.id().to_string()])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
    let deadline = Instant::now() + XVFB_STOP;
    loop {
        match server.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) if Instant::now() < deadline => sleep(Duration::from_millis(20)),
            _ => {
                let _ = server.kill();
                let _ = server.wait();
                break;
            }
        }
    }
    // A server killed before it could clean up must not leave a lock behind for
    // the next run: the display number was free when this process chose it.
    let _ = std::fs::remove_file(format!("/tmp/.X{number}-lock"));
    let _ = std::fs::remove_file(format!("/tmp/.X11-unix/X{number}"));
}

/// The Xvfb binary to run, or `None` when this machine has none.
fn xvfb_program() -> Option<PathBuf> {
    if let Some(named) = env::var_os("ANANSI_XVFB") {
        let named = PathBuf::from(named);
        if named.is_file() {
            return Some(named);
        }
    }
    let path = env::var_os("PATH")?;
    env::split_paths(&path)
        .map(|directory| directory.join("Xvfb"))
        .find(|candidate| candidate.is_file())
}

/// A display number nothing is listening on yet.
fn free_display() -> Result<u32, String> {
    for number in 90..160 {
        let lock = format!("/tmp/.X{number}-lock");
        let socket = format!("/tmp/.X11-unix/X{number}");
        if !Path::new(&lock).exists() && !Path::new(&socket).exists() {
            return Ok(number);
        }
    }
    Err("no free X display number between :90 and :159".to_owned())
}

/// Put the window program beside this harness binary, where [`ChromeWindow`] looks.
///
/// Cargo puts an example in `target/release/examples/` and the window binary in
/// `target/release/`; the library looks for `anansi-window` beside the running
/// executable.  A hard link (or a copy) in `examples/` is the smallest way to make
/// those agree without teaching the library about Cargo's layout.
///
/// Any earlier staged copy is removed first: a hard link keeps the old inode when
/// cargo replaces the window binary, so keeping an existing link would measure the
/// build from an earlier run instead of the one just built.
fn stage_window_program() -> Result<(), String> {
    let executable =
        env::current_exe().map_err(|error| format!("this binary is unknown: {error}"))?;
    let beside = executable.with_file_name(format!("anansi-window{}", env::consts::EXE_SUFFIX));
    let built = executable
        .parent()
        .and_then(Path::parent)
        .map(|directory| directory.join(format!("anansi-window{}", env::consts::EXE_SUFFIX)))
        .ok_or_else(|| "the target directory could not be found".to_owned())?;
    if !built.is_file() {
        return Err(format!(
            "the window program {} is not built; build the workspace's binaries, not \
             only this example",
            built.display()
        ));
    }
    if beside.exists() {
        std::fs::remove_file(&beside).map_err(|error| {
            format!(
                "the earlier staged window program {} could not be removed: {error}",
                beside.display()
            )
        })?;
    }
    if let Err(link) = std::fs::hard_link(&built, &beside) {
        std::fs::copy(&built, &beside).map_err(|copy| {
            format!(
                "the window program could not be placed beside this harness ({}): a link \
                 failed with {link}, and a copy failed with {copy}",
                beside.display()
            )
        })?;
    }
    Ok(())
}

/// The child: open the window with the hosted engine, measure and write the artifact.
fn child() -> Result<(), String> {
    let mut pixels = match PixelReader::open() {
        Ok(pixels) => pixels,
        Err(reason) => {
            println!("skipped: {reason}");
            return Ok(());
        }
    };
    let root = TempRoot::create()?;
    let window = ChromeWindow::open(
        root.path(),
        Some(HostedEngine::webkit(
            anansi_engine_webkit::capabilities::engine_capabilities(),
        )),
        || {},
        |_input| {},
    )
    .map_err(|error| format!("the window did not open: {error}"))?;
    let mut engine = window
        .engine()
        .ok_or_else(|| "the window did not host an engine it was asked to host".to_owned())?;

    println!(
        "webkit-native-bench: measuring {FIRST_FRAME_SAMPLES} first frames through the window"
    );
    let first_frame = measure_first_frame(&mut engine, &window, &mut pixels)?;
    println!("webkit-native-bench: measuring {ROUND_TRIP_SAMPLES} evaluate round trips");
    let call_round_trip = measure_round_trips(&mut engine, &window, &mut pixels)?;
    println!("webkit-native-bench: measuring {INPUT_SAMPLES} typed inputs to paint");
    let input_to_paint = measure_input_to_paint(&mut engine, &window, &mut pixels)?;

    let artifact = Artifact {
        generated_at_unix: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|since| since.as_secs())
            .unwrap_or(0),
        host: format!("anansi-chrome {}", env!("CARGO_PKG_VERSION")),
        webkit_version: anansi_engine_webkit::version().unwrap_or_else(|| "unknown".to_owned()),
        rect: RectRecord {
            width: PANE.width(),
            height: PANE.height(),
            scale: f64::from(SCALE.get()),
        },
        first_frame,
        input_to_paint,
        call_round_trip,
        gaps: gaps(),
    };
    let path = Path::new(ARTIFACT_PATH);
    if let Some(directory) = path.parent()
        && let Err(error) = std::fs::create_dir_all(directory)
    {
        return Err(format!("cannot create {}: {error}", directory.display()));
    }
    let json = serde_json::to_string_pretty(&artifact)
        .map_err(|error| format!("cannot render the artifact: {error}"))?;
    std::fs::write(path, format!("{json}\n"))
        .map_err(|error| format!("cannot write {}: {error}", path.display()))?;
    println!("webkit-native-bench: wrote {}", path.display());
    println!(
        "webkit-native-bench: first-frame p95 {:.1} ms, input-to-paint p95 {:.1} ms, \
         call-round-trip p95 {:.1} ms",
        artifact.first_frame.p95_ms,
        artifact.input_to_paint.p95_ms,
        artifact.call_round_trip.p95_ms
    );
    Ok(())
}

/// The gap list the artifact carries.
fn gaps() -> Gaps {
    Gaps {
        unmeasured: vec![
            "GTK's frame-clock timestamp: paint is observed as a root-window pixel change on a \
             private Xvfb, so a sample includes the XGetImage round trip as well as the widget's \
             paint"
                .to_owned(),
            "the core's keymap and command routing: typed text goes straight through the wire's \
             text call, not through the core's input path"
                .to_owned(),
            "fractional scale and more than one monitor: the window runs at a surface scale of \
             1.0 on one Xvfb screen"
                .to_owned(),
            "no network: every page is a data: URL on the machine itself".to_owned(),
        ],
    }
}

/// Attach + navigate + the first painted frame, once per fresh view.
///
/// The state naming the pane is shown before the timer starts: the wrapper is
/// created visible by attach, and showing the current pane's state is what the
/// host does on its frame clock rather than part of a view's attach.
fn measure_first_frame(
    engine: &mut impl Engine,
    window: &ChromeWindow,
    pixels: &mut PixelReader,
) -> Result<Histogram, String> {
    let mut samples = Vec::with_capacity(FIRST_FRAME_SAMPLES);
    for index in 0..FIRST_FRAME_SAMPLES {
        let view = ViewId::new(10 + index as u64);
        window.show(state(vec![Pane::new(view, PANE, true)]));
        let started = Instant::now();
        engine
            .attach(view, PANE, SCALE)
            .map_err(|error| format!("the engine refused to attach view {view}: {error}"))?;
        let url = first_frame_url(index);
        engine
            .navigate(view, &url)
            .map_err(|error| format!("the engine refused to navigate view {view}: {error}"))?;
        pixels.wait_for(INSIDE, Pixel::Red, DEADLINE)?;
        samples.push(elapsed_ms(started.elapsed()));
        engine
            .destroy(view)
            .map_err(|error| format!("the engine refused to destroy view {view}: {error}"))?;
        window.show(state(Vec::new()));
        pixels.wait_for(INSIDE, Pixel::Dark, DEADLINE)?;
        let mut discard = Vec::new();
        engine.drain_events(&mut discard);
    }
    Ok(Histogram::of(samples))
}

/// The interaction view: attached, loaded and focused, with the input listener installed.
fn open_interaction_view(
    engine: &mut impl Engine,
    window: &ChromeWindow,
    pixels: &mut PixelReader,
) -> Result<ViewId, String> {
    let view = ViewId::new(1);
    window.show(state(vec![Pane::new(view, PANE, true)]));
    engine
        .attach(view, PANE, SCALE)
        .map_err(|error| format!("the engine refused to attach the interaction view: {error}"))?;
    engine
        .navigate(view, INTERACTION_URL)
        .map_err(|error| format!("the engine refused to navigate the interaction view: {error}"))?;
    wait_loaded(engine, view, INTERACTION_URL)?;
    pixels.wait_for(INSIDE, Pixel::Red, DEADLINE)?;
    engine
        .evaluate(
            view,
            "document.getElementById('f').addEventListener('input', function () { \
             window.__inputs = (window.__inputs || 0) + 1; \
             document.body.style.background = this.value ? '#0000ff' : '#ff0000'; }); \
             document.getElementById('f').focus(); 'ready'",
        )
        .map_err(|error| format!("the engine refused to install the listener: {error}"))?;
    Ok(view)
}

/// One `evaluate` across the wire, timed from before the call to its answer.
fn measure_round_trips(
    engine: &mut impl Engine,
    window: &ChromeWindow,
    pixels: &mut PixelReader,
) -> Result<Histogram, String> {
    let view = open_interaction_view(engine, window, pixels)?;
    for _ in 0..3 {
        let answer = engine
            .evaluate(view, "'warm'")
            .map_err(|error| format!("the warm-up evaluate failed: {error}"))?;
        if answer != "warm" {
            return Err(format!(
                "the warm-up evaluate answered {answer:?}, not \"warm\""
            ));
        }
    }
    let mut samples = Vec::with_capacity(ROUND_TRIP_SAMPLES);
    for _ in 0..ROUND_TRIP_SAMPLES {
        let started = Instant::now();
        let answer = engine
            .evaluate(view, "'pong'")
            .map_err(|error| format!("the evaluate call failed: {error}"))?;
        let elapsed = elapsed_ms(started.elapsed());
        if answer != "pong" {
            return Err(format!(
                "the evaluate call answered {answer:?}, not \"pong\""
            ));
        }
        samples.push(elapsed);
    }
    engine
        .destroy(view)
        .map_err(|error| format!("the engine refused to destroy the interaction view: {error}"))?;
    window.show(state(Vec::new()));
    pixels.wait_for(INSIDE, Pixel::Dark, DEADLINE)?;
    Ok(Histogram::of(samples))
}

/// Typed text through the wire to the page's repaint, one sample per character.
fn measure_input_to_paint(
    engine: &mut impl Engine,
    window: &ChromeWindow,
    pixels: &mut PixelReader,
) -> Result<Histogram, String> {
    let view = open_interaction_view(engine, window, pixels)?;
    let mut samples = Vec::with_capacity(INPUT_SAMPLES);
    for _ in 0..INPUT_SAMPLES {
        // Reset the field and the page to red, and wait until that reset is painted:
        // the next sample's clock starts from a page that is visibly red again.
        let answer = engine
            .evaluate(
                view,
                "document.getElementById('f').value = ''; \
                 document.body.style.background = '#ff0000'; 'reset'",
            )
            .map_err(|error| format!("the engine refused to reset the page: {error}"))?;
        if answer != "reset" {
            return Err(format!("the reset evaluated to {answer:?}, not \"reset\""));
        }
        pixels.wait_for(INSIDE, Pixel::Red, DEADLINE)?;
        let started = Instant::now();
        engine
            .text(view, "a")
            .map_err(|error| format!("the engine refused the typed text: {error}"))?;
        pixels.wait_for(INSIDE, Pixel::Blue, DEADLINE)?;
        samples.push(elapsed_ms(started.elapsed()));
    }
    let seen = engine
        .evaluate(
            view,
            "String(window.__inputs || 0) + ':' + document.getElementById('f').value",
        )
        .map_err(|error| format!("the engine refused the final check: {error}"))?;
    engine
        .destroy(view)
        .map_err(|error| format!("the engine refused to destroy the interaction view: {error}"))?;
    window.show(state(Vec::new()));
    pixels.wait_for(INSIDE, Pixel::Dark, DEADLINE)?;
    let expected = format!("{INPUT_SAMPLES}:a");
    if seen != expected {
        return Err(format!(
            "the page saw {seen:?} input event(s) and value, expected {expected:?}; an input \
             did not reach the page"
        ));
    }
    Ok(Histogram::of(samples))
}

/// Wait until `view` reports `url` loaded, draining the engine's events.
fn wait_loaded(engine: &mut impl Engine, view: ViewId, url: &str) -> Result<(), String> {
    let deadline = Instant::now() + DEADLINE;
    let mut events = Vec::new();
    loop {
        engine.drain_events(&mut events);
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
                        "view {view} failed to load {url}: {}",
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
                "view {view} did not finish loading {url} within {DEADLINE:?}"
            ));
        }
        sleep(Duration::from_millis(1));
    }
}

/// The colour a pixel is expected to settle on.
#[derive(Clone, Copy, Debug)]
enum Pixel {
    /// The test pages' red.
    Red,
    /// The interaction page's blue after its input fires.
    Blue,
    /// Neither page colour: the page area's own dark or the root's black.
    Dark,
}

impl Pixel {
    /// Whether `pixel` is this colour, with room for the toolkit's own shading.
    fn matches(self, pixel: Rgb) -> bool {
        match self {
            Self::Red => pixel.red > 180 && pixel.green < 80 && pixel.blue < 80,
            Self::Blue => pixel.blue > 180 && pixel.red < 80 && pixel.green < 80,
            Self::Dark => {
                !(pixel.red > 180 && pixel.green < 80 && pixel.blue < 80)
                    && !(pixel.blue > 180 && pixel.red < 80 && pixel.green < 80)
            }
        }
    }
}

/// One pixel, as the display holds it.
#[derive(Clone, Copy, Debug)]
struct Rgb {
    red: u8,
    green: u8,
    blue: u8,
}

/// Xlib's `XGetImage` and `XGetPixel`, loaded at run time so a build without X11
/// still builds the harness (the same shape `tests/windowed.rs` uses for XTest).
type XOpenDisplay = unsafe extern "C" fn(*const c_char) -> *mut c_void;
type XDefaultRootWindow = unsafe extern "C" fn(*mut c_void) -> c_ulong;
type XGetImage = unsafe extern "C" fn(
    *mut c_void,
    c_ulong,
    c_int,
    c_int,
    c_uint,
    c_uint,
    c_ulong,
    c_int,
) -> *mut c_void;
type XGetPixel = unsafe extern "C" fn(*mut c_void, c_int, c_int) -> c_ulong;
type XCloseDisplay = unsafe extern "C" fn(*mut c_void) -> c_int;

/// The X11 protocol's `ZPixmap` format and its all-planes mask.
const Z_PIXMAP: c_int = 2;

/// A reader of the display's root window pixels, one 1x1 `XGetImage` at a time.
///
/// Each `XGetImage` allocates a tiny `XImage` that Xlib expects `XDestroyImage`
/// to release; that is a macro over a function pointer in the struct, so this
/// reader lets the handful of bytes per poll go rather than depend on the
/// struct's layout.  A run makes a few thousand polls at most, which is a few
/// hundred kilobytes, and the process exits at the end of the measurement.
struct PixelReader {
    /// Keeps libX11 loaded for as long as the function pointers are held.
    _library: libloading::Library,
    /// The connection `XOpenDisplay` returned.
    display: *mut c_void,
    /// The root window of that display's default screen.
    root: c_ulong,
    get_image: XGetImage,
    get_pixel: XGetPixel,
    close_display: XCloseDisplay,
}

impl PixelReader {
    /// Open `DISPLAY` and load Xlib's pixel calls, or say why this machine cannot.
    fn open() -> Result<Self, String> {
        // SAFETY: loading the system's X client library; the function pointers
        // below are copied out and used only while `library` stays alive in `Self`.
        let library = unsafe { libloading::Library::new("libX11.so.6") }
            .map_err(|error| format!("libX11.so.6 could not be loaded ({error})"))?;
        // SAFETY: each symbol is read as the C signature declared above, from the
        // loaded libX11; the symbol borrow ends before `library` is moved.
        let open_display: XOpenDisplay = unsafe {
            *library
                .get::<XOpenDisplay>(b"XOpenDisplay\0")
                .map_err(|error| format!("XOpenDisplay is missing from libX11: {error}"))?
        };
        let default_root: XDefaultRootWindow = unsafe {
            *library
                .get::<XDefaultRootWindow>(b"XDefaultRootWindow\0")
                .map_err(|error| format!("XDefaultRootWindow is missing from libX11: {error}"))?
        };
        let get_image: XGetImage = unsafe {
            *library
                .get::<XGetImage>(b"XGetImage\0")
                .map_err(|error| format!("XGetImage is missing from libX11: {error}"))?
        };
        let get_pixel: XGetPixel = unsafe {
            *library
                .get::<XGetPixel>(b"XGetPixel\0")
                .map_err(|error| format!("XGetPixel is missing from libX11: {error}"))?
        };
        let close_display: XCloseDisplay = unsafe {
            *library
                .get::<XCloseDisplay>(b"XCloseDisplay\0")
                .map_err(|error| format!("XCloseDisplay is missing from libX11: {error}"))?
        };
        // SAFETY: a null display name asks Xlib for the `DISPLAY` variable, which
        // the parent set to its private Xvfb.
        let display = unsafe { open_display(std::ptr::null()) };
        if display.is_null() {
            return Err("no X display could be opened (DISPLAY is not usable)".to_owned());
        }
        // SAFETY: `display` is a live connection returned by XOpenDisplay.
        let root = unsafe { default_root(display) };
        Ok(Self {
            _library: library,
            display,
            root,
            get_image,
            get_pixel,
            close_display,
        })
    }

    /// The pixel at `(x, y)` of the root window.
    fn pixel(&self, x: u32, y: u32) -> Result<Rgb, String> {
        // SAFETY: `display` and `root` come from XOpenDisplay and XDefaultRootWindow;
        // XGetImage reads one pixel at the given coordinates with the display's
        // default depth and returns a new XImage or null.
        let image = unsafe {
            (self.get_image)(
                self.display,
                self.root,
                x as c_int,
                y as c_int,
                1,
                1,
                c_ulong::MAX,
                Z_PIXMAP,
            )
        };
        if image.is_null() {
            return Err(format!("XGetImage could not read the pixel at ({x}, {y})"));
        }
        // SAFETY: `image` is the 1x1 XImage XGetImage just returned.
        let raw = unsafe { (self.get_pixel)(image, 0, 0) } as u32;
        // Xvfb's 24-bit TrueColor screens pack a pixel as 0xRRGGBB.
        Ok(Rgb {
            red: ((raw >> 16) & 0xff) as u8,
            green: ((raw >> 8) & 0xff) as u8,
            blue: (raw & 0xff) as u8,
        })
    }

    /// Wait until `(x, y)` is `expected`, spinning on one-pixel reads.
    fn wait_for(&self, point: (u32, u32), expected: Pixel, limit: Duration) -> Result<(), String> {
        let deadline = Instant::now() + limit;
        let mut last = self.pixel(point.0, point.1)?;
        loop {
            if expected.matches(last) {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(format!(
                    "the pixel at ({}, {}) stayed {:?} (r={}, g={}, b={}) for {limit:?}, \
                     expected {expected:?}",
                    point.0, point.1, last, last.red, last.green, last.blue
                ));
            }
            std::hint::spin_loop();
            last = self.pixel(point.0, point.1)?;
        }
    }
}

impl Drop for PixelReader {
    fn drop(&mut self) {
        // SAFETY: `self.display` is the live connection from XOpenDisplay and is
        // closed exactly once, here.
        unsafe {
            (self.close_display)(self.display);
        }
    }
}

/// A temporary directory this run owns, removed when it drops.
struct TempRoot {
    /// The directory, named for this process.
    path: PathBuf,
}

impl TempRoot {
    /// A fresh directory under the system temporary directory.
    fn create() -> Result<Self, String> {
        let path = env::temp_dir().join(format!("anansi-native-bench-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path)
            .map_err(|error| format!("{} could not be created: {error}", path.display()))?;
        Ok(Self { path })
    }

    /// The directory's path.
    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}
