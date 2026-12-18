// anansi-host -- the WebKit budgets M9-09 asks for.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The WebKitGTK adapter's own paths, measured and written down (M9-09).
//!
//! README.md the performance chapter's M9 gate asks for WebKit budgets on Linux, and the
//! walking-skeleton bench (`maak bench`) cannot supply them: it measures the host
//! seams with the scripted double.  This harness drives the real
//! `anansi_engine_webkit::WebKitEngine` -- each view a `WebKitWebView` in a
//! minimized off-screen GTK window (ADR-064) -- and writes
//! `reports/bench/webkit.json`, whose rows `scripts/budget-gate.scm` compares
//! against `config/budgets.scm`'s `webkit-scenarios`:
//!
//! 1. **`webkit.first-frame`.**  A fresh view is attached, navigated to a
//!    `data:` page, waited for its load to finish and for the first snapshot the
//!    adapter resampled to the contract's size; the elapsed time from `attach`
//!    to that frame is one sample.  It is what a new tab pays before it shows a
//!    page.
//! 2. **`webkit.snapshot`.**  One loaded view at a fixed rectangle is marked
//!    dirty (the frame path's own `set_view_rect`, which the host calls on every
//!    present) and the time until `take_frame` hands over the new frame is one
//!    sample.  It is the steady cost of a repaint through
//!    `webkit_web_view_get_snapshot`, the `GdkTexture` download and the resample.
//! 3. **`webkit.input-to-frame`.**  Typed text and a click go through `Engine`
//!    and the next `take_frame` on the *host's* frame clock: the harness ticks at
//!    `anansi_host::serve::FRAME_INTERVAL` (16 ms), delivers the input after a
//!    tick the way `serve::pump` drains the window's input, and takes frames at
//!    the ticks that follow.  The latency is therefore the frame clock plus the
//!    engine's own snapshot, which is the number ADR-045's fast path promises.
//! 4. **`webkit.attach` and `webkit.destroy`.**  One fresh view attached, then
//!    destroyed, each timed separately: a view is a GTK window and a WebView, so
//!    its setup and teardown are what a tab open and close cost.
//! 5. **memory.**  Two views navigated `ANANSI_SOAK_NAVIGATIONS` times in
//!    alternation (200 by default; the variable is the one `maak soak` reads)
//!    with a frame taken after each load, sampled every 50 navigations with
//!    `anansi_host::soak`'s process-tree sampler and judged by its `evaluate`
//!    against the same 15% threshold -- the M7-02 soak shape, not a second one.
//!    The first sample is taken after the first fifty navigations so WebKit's
//!    warm-up is not counted as a leak.
//! 6. **churn.**  A bounded attach/destroy soak (M9-10): `CHURN_CYCLES` views
//!    attached, loaded, framed and destroyed, one after another, sampled every
//!    `CHURN_SAMPLE_EVERY` cycles with the same sampler and judged by the same
//!    15% rule.  It is the tab-opened-and-closed leak the navigation soak cannot
//!    show: a WebView, its GTK window, its network session and the web process
//!    behind it are created and taken down `CHURN_CYCLES` times.
//!
//! What is *not* measured is part of the artifact's `gaps`: video pacing, IME,
//! fractional scaling and the native-widget question are M9-07/M9-10, and GTK's
//! own paint of the chrome is M7-04's.
//!
//! Run it with `maak bench-webkit`, which builds the `webkit-runtime` feature,
//! wraps the run in a display when the machine has none, and then runs the gate.
//! A machine with no display at all gets a `skipped:` sentence and no artifact: a
//! skip is named, never a measured number.

use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::Serialize;

use anansi_engine_webkit::WebKitEngine;
use anansi_host::bench::{Histogram, elapsed_ms};
use anansi_host::serve::FRAME_INTERVAL;
use anansi_host::soak::{self, Sample, THRESHOLD_PERCENT, Verdict};
use anansi_view::{
    Engine, Frame, LoadState, Point, PointerButton, PointerEvent, Rect, Scale, Size, ViewEvent,
    ViewId, device_size,
};

/// The rectangle every timed scenario uses: 1280x720 logical points at scale 1.
const RECT: Rect = Rect::from_size(Size::new(1280, 720));

/// The display scale every timed scenario uses.  One, so the artifact's numbers
/// are the seam's and not a hidpi display's.
const SCALE: Scale = Scale::ONE;

/// How long any one measurement waits for the engine before giving up.
const DEADLINE: Duration = Duration::from_secs(30);

/// How finely a measurement outside the frame clock polls the engine.  A snapshot
/// is smaller than the host's 16 ms tick, and a poll that waited a tick would
/// report the tick instead of the snapshot.
const POLL: Duration = Duration::from_millis(1);

/// How many fresh views the first-frame scenario measures.
const FIRST_FRAME_SAMPLES: usize = 20;

/// How many dirty-to-frame snapshots the snapshot scenario measures.
const SNAPSHOT_SAMPLES: usize = 30;

/// How many typed/clicked inputs the input-to-frame scenario measures.
const INPUT_SAMPLES: usize = 20;

/// How many attach/destroy pairs the lifecycle scenario measures.  Thirty, so
/// the nearest-rank p95 is the second-slowest sample and one scheduling hiccup
/// does not become the number.
const LIFECYCLE_SAMPLES: usize = 30;

/// How many navigations the memory scenario performs by default.
const DEFAULT_NAVIGATIONS: usize = 200;

/// How many views the memory scenario alternates its navigations between --
/// M7-02's two, so both a foreground and a background view carry a history.
const MEMORY_VIEWS: usize = 2;

/// How often the memory scenario samples, in navigations -- M7-02's number.
const SAMPLE_EVERY: usize = 50;

/// How many attach/load/frame/destroy cycles the churn soak performs.
///
/// One cycle is a tab opened and closed: a GTK window, a `WebKitWebView`, a
/// network session and the web process behind them.  Sixty cycles is a bounded
/// run (a few seconds beyond the loads), and its six samples give the same
/// growth-from-first-samples verdict the navigation soak has.
const CHURN_CYCLES: usize = 60;

/// How often the churn soak samples the process tree, in cycles.
const CHURN_SAMPLE_EVERY: usize = 10;

/// The page the first-frame and memory scenarios load: no network, one heading.
const FIRST_FRAME_URL: &str = "data:text/html,<title>anansi webkit bench</title><h1>anansi webkit bench</h1><p>a page WebKit paints</p>";

/// The page the snapshot and input scenarios use: a field at the top-left corner
/// where a click lands and typed text is inserted.
const INTERACTION_URL: &str = "data:text/html,<title>anansi webkit bench</title><input id=field style='position:absolute;left:0;top:0;width:200px;height:40px'><p style='margin-top:80px'>a field to type into</p>";

/// Where the click lands on [`INTERACTION_URL`]: inside the field.
const FIELD_POINT: Point = Point::new(20, 20);

/// The text a typed sample inserts.
const TYPED: &str = "a";

/// What the artifact says was not measured, and why.
#[derive(Clone, Debug, Serialize)]
struct Gaps {
    unmeasured: Vec<String>,
}

/// The rectangle the timed scenarios ran at, recorded so two runs are compared
/// at the same size.
#[derive(Clone, Debug, Serialize)]
struct RectRecord {
    width: u32,
    height: u32,
    scale: f64,
}

/// The WebKit memory soak, in the M7-02 soak artifact's shape.
#[derive(Clone, Debug, Serialize)]
struct Memory {
    navigations: usize,
    views: usize,
    sample_every: usize,
    threshold_percent: f64,
    samples: Vec<Sample>,
    verdict: Verdict,
}

/// The attach/destroy churn soak (M9-10), in the same shape as the navigation
/// soak: the cycles it ran, how often it sampled, the samples, and the verdict
/// against M7-02's threshold.
#[derive(Clone, Debug, Serialize)]
struct Churn {
    cycles: usize,
    sample_every: usize,
    threshold_percent: f64,
    samples: Vec<Sample>,
    verdict: Verdict,
}

/// The whole artifact.
#[derive(Clone, Debug, Serialize)]
struct Artifact {
    generated_at_unix: u64,
    host: String,
    webkit_version: String,
    rect: RectRecord,
    /// attach + navigate + load + first snapshot, per fresh view.
    first_frame: Histogram,
    /// a dirty frame to its delivered snapshot, on one view.
    snapshot: Histogram,
    /// input delivered on the host frame clock to the next frame.
    input_to_frame: Histogram,
    /// attaching one fresh view.
    attach: Histogram,
    /// destroying one attached view.
    destroy: Histogram,
    /// memory after a run of navigations through the same view.
    memory: Memory,
    /// memory across `CHURN_CYCLES` views attached, loaded and destroyed.
    churn: Churn,
    gaps: Gaps,
}

/// The artifacts' directory: `reports/bench`, beside the walking skeleton's.
fn artifact_path() -> std::path::PathBuf {
    std::path::PathBuf::from("reports/bench/webkit.json")
}

/// How many navigations the memory scenario performs.  `ANANSI_SOAK_NAVIGATIONS`
/// overrides the default, the same variable `maak soak` reads, so the shape is
/// one shape.
fn navigations() -> usize {
    std::env::var("ANANSI_SOAK_NAVIGATIONS")
        .ok()
        .and_then(|value| value.parse().ok())
        .filter(|count: &usize| *count > 0)
        .unwrap_or(DEFAULT_NAVIGATIONS)
}

/// Wait until `view` reports `url`'s load ended, draining the engine's events.
///
/// A failed load is an error here and not a measurement: every page this harness
/// loads is a `data:` URL on the machine itself, so a failure is the engine's
/// refusal and not a slow site.
fn wait_loaded(engine: &mut WebKitEngine, view: ViewId, url: &str) -> Result<(), String> {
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

/// Poll `take_frame` until the engine hands over a frame, or the limit passes.
fn wait_frame(engine: &mut WebKitEngine, view: ViewId, limit: Duration) -> Result<Frame, String> {
    let deadline = Instant::now() + limit;
    loop {
        match engine.take_frame(view).map_err(|error| error.to_string())? {
            Some(frame) => return Ok(frame),
            None if Instant::now() >= deadline => {
                return Err(format!("{view} produced no frame within {limit:?}"));
            }
            None => std::thread::sleep(POLL),
        }
    }
}

/// Require a frame of the contract's size *and* the resampled pixels beside it.
///
/// The shared contract's frame is a size and a serial with no pixels; the host
/// asks the adapter for its bitmap through `take_bitmap`.  A frame without its
/// bitmap would be a measurement of a path the window cannot draw.
fn take_bitmap(engine: &mut WebKitEngine, frame: Frame) -> Result<(), String> {
    let expected = device_size(RECT, SCALE);
    if frame.size() != expected {
        return Err(format!(
            "the frame of {} is {}, not the contract's {expected}",
            frame.view(),
            frame.size()
        ));
    }
    let bitmap = engine
        .take_bitmap(frame.view(), frame.serial())
        .ok_or_else(|| {
            format!(
                "the frame {} of {} has no resampled bitmap",
                frame.serial().get(),
                frame.view()
            )
        })?;
    if bitmap.size() != expected {
        return Err(format!(
            "the bitmap of {}'s frame is {}, not {expected}",
            frame.view(),
            bitmap.size()
        ));
    }
    Ok(())
}

/// Attach + navigate + load + first snapshot, once per fresh view.
fn measure_first_frame(engine: &mut WebKitEngine) -> Result<Histogram, String> {
    let mut samples = Vec::with_capacity(FIRST_FRAME_SAMPLES);
    for index in 0..FIRST_FRAME_SAMPLES {
        let view = ViewId::new(1 + index as u64);
        let started = Instant::now();
        engine
            .attach(view, RECT, SCALE)
            .map_err(|e| e.to_string())?;
        engine
            .navigate(view, FIRST_FRAME_URL)
            .map_err(|e| e.to_string())?;
        wait_loaded(engine, view, FIRST_FRAME_URL)?;
        let frame = wait_frame(engine, view, DEADLINE)?;
        samples.push(elapsed_ms(started.elapsed()));
        take_bitmap(engine, frame)?;
        engine.destroy(view).map_err(|e| e.to_string())?;
        let mut discard = Vec::new();
        engine.drain_events(&mut discard);
    }
    Ok(Histogram::of(samples))
}

/// A loaded view whose frame is marked dirty, to the snapshot that answers it.
fn measure_snapshot(engine: &mut WebKitEngine) -> Result<Histogram, String> {
    let view = ViewId::new(100);
    engine
        .attach(view, RECT, SCALE)
        .map_err(|e| e.to_string())?;
    engine
        .navigate(view, INTERACTION_URL)
        .map_err(|e| e.to_string())?;
    wait_loaded(engine, view, INTERACTION_URL)?;
    let warm = wait_frame(engine, view, DEADLINE)?;
    take_bitmap(engine, warm)?;

    let mut samples = Vec::with_capacity(SNAPSHOT_SAMPLES);
    for _ in 0..SNAPSHOT_SAMPLES {
        let started = Instant::now();
        // The frame path's own call: the host tells the engine its rectangle on
        // every present, and the adapter marks the frame dirty (ADR-045).
        engine
            .set_view_rect(view, RECT, SCALE)
            .map_err(|e| e.to_string())?;
        let frame = wait_frame(engine, view, DEADLINE)?;
        samples.push(elapsed_ms(started.elapsed()));
        take_bitmap(engine, frame)?;
    }
    engine.destroy(view).map_err(|e| e.to_string())?;
    Ok(Histogram::of(samples))
}

/// The host's frame clock: one tick every [`FRAME_INTERVAL`], starting now.
///
/// `serve::pump` is a `tokio::time::interval(FRAME_INTERVAL)`: the first tick is
/// immediate and the rest are 16 ms apart, each pumping the engine and taking its
/// frames.  The harness ticks the same way so the input-to-frame number includes
/// the frame clock it promises (ADR-045: "at most one 16 ms tick per event", plus
/// the ticks the engine's snapshot needs).
struct FrameClock {
    next: Instant,
}

impl FrameClock {
    fn new() -> Self {
        Self {
            next: Instant::now(),
        }
    }

    /// Wait for the next tick of the clock.
    fn tick(&mut self) {
        let now = Instant::now();
        if self.next > now {
            std::thread::sleep(self.next - now);
        }
        self.next += FRAME_INTERVAL;
    }
}

/// One tick of the host's pump: drain the view's events and take a frame.
fn tick_once(engine: &mut WebKitEngine, view: ViewId) -> Result<Option<Frame>, String> {
    let mut discard = Vec::new();
    engine.drain_events(&mut discard);
    engine.take_frame(view).map_err(|e| e.to_string())
}

/// Typed text and a click, delivered on the frame clock, to their next frame.
///
/// The field is focused by script, outside the timed samples: the adapter's
/// `pointer` dispatches DOM events rather than a GTK input event, so a synthetic
/// click does not move the page's editing focus the way a real one does -- that
/// is the adapter's measured behaviour, not a shortcut in the benchmark.  The
/// page is proved to have received every typed character afterwards: a frame
/// that arrived for a page which ignored the input would be a measurement of
/// nothing.
fn measure_input_to_frame(engine: &mut WebKitEngine) -> Result<Histogram, String> {
    let view = ViewId::new(200);
    engine
        .attach(view, RECT, SCALE)
        .map_err(|e| e.to_string())?;
    engine.focus(view, true).map_err(|e| e.to_string())?;
    engine
        .navigate(view, INTERACTION_URL)
        .map_err(|e| e.to_string())?;
    wait_loaded(engine, view, INTERACTION_URL)?;
    let warm = wait_frame(engine, view, DEADLINE)?;
    take_bitmap(engine, warm)?;
    engine
        .evaluate(view, "document.getElementById('field').focus()")
        .map_err(|e| e.to_string())?;

    let mut clock = FrameClock::new();
    let mut samples = Vec::with_capacity(INPUT_SAMPLES);
    let mut typed = 0_usize;
    for index in 0..INPUT_SAMPLES {
        clock.tick();
        let started = Instant::now();
        if index.is_multiple_of(2) {
            engine.text(view, TYPED).map_err(|e| e.to_string())?;
            typed += 1;
        } else {
            engine
                .pointer(
                    view,
                    &PointerEvent::pressed(FIELD_POINT, PointerButton::Primary),
                )
                .map_err(|e| e.to_string())?;
            engine
                .pointer(
                    view,
                    &PointerEvent::released(FIELD_POINT, PointerButton::Primary),
                )
                .map_err(|e| e.to_string())?;
        }
        let frame = loop {
            clock.tick();
            if let Some(frame) = tick_once(engine, view)? {
                break frame;
            }
            if started.elapsed() >= DEADLINE {
                return Err(format!(
                    "{view} produced no frame within {DEADLINE:?} of an input"
                ));
            }
        };
        samples.push(elapsed_ms(started.elapsed()));
        take_bitmap(engine, frame)?;
    }

    // The editing command is the engine's own; give the page a moment to apply
    // each one before saying whether the input arrived.
    let deadline = Instant::now() + DEADLINE;
    let value = loop {
        let mut discard = Vec::new();
        engine.drain_events(&mut discard);
        let current = engine
            .evaluate(view, "document.getElementById('field').value")
            .map_err(|e| e.to_string())?;
        if current.len() == typed || Instant::now() >= deadline {
            break current;
        }
        std::thread::sleep(POLL);
    };
    engine.destroy(view).map_err(|e| e.to_string())?;
    if value.len() != typed {
        return Err(format!(
            "the field holds {value:?} after {typed} typed sample(s); the input did not reach the page"
        ));
    }
    Ok(Histogram::of(samples))
}

/// Attaching and destroying a fresh view, each timed on its own.
fn measure_lifecycle(engine: &mut WebKitEngine) -> Result<(Histogram, Histogram), String> {
    let mut attached = Vec::with_capacity(LIFECYCLE_SAMPLES);
    let mut destroyed = Vec::with_capacity(LIFECYCLE_SAMPLES);
    for index in 0..LIFECYCLE_SAMPLES {
        let view = ViewId::new(300 + index as u64);
        let started = Instant::now();
        engine
            .attach(view, RECT, SCALE)
            .map_err(|e| e.to_string())?;
        attached.push(elapsed_ms(started.elapsed()));
        let started = Instant::now();
        engine.destroy(view).map_err(|e| e.to_string())?;
        destroyed.push(elapsed_ms(started.elapsed()));
    }
    Ok((Histogram::of(attached), Histogram::of(destroyed)))
}

/// Navigate [`MEMORY_VIEWS`] views `total` times in alternation, sampling the
/// process tree every [`SAMPLE_EVERY`] navigations, and judge the growth by the
/// M7-02 rule.
fn measure_memory(engine: &mut WebKitEngine, total: usize) -> Result<Memory, String> {
    let mut views = Vec::with_capacity(MEMORY_VIEWS);
    for index in 0..MEMORY_VIEWS {
        let view = ViewId::new(400 + index as u64);
        engine
            .attach(view, RECT, SCALE)
            .map_err(|e| e.to_string())?;
        engine
            .navigate(view, FIRST_FRAME_URL)
            .map_err(|e| e.to_string())?;
        wait_loaded(engine, view, FIRST_FRAME_URL)?;
        let warm = wait_frame(engine, view, DEADLINE)?;
        take_bitmap(engine, warm)?;
        views.push(view);
    }

    let pid = std::process::id();
    let mut samples = Vec::new();
    for navigated in 1..=total {
        let view = views[(navigated - 1) % views.len()];
        let url = format!(
            "data:text/html,<title>webkit soak {navigated}</title><h1>navigation {navigated}</h1>"
        );
        engine.navigate(view, &url).map_err(|e| e.to_string())?;
        wait_loaded(engine, view, &url)?;
        // The frame too: a snapshot buffer that is never released is a leak the
        // page's own resident set would not show.
        let frame = wait_frame(engine, view, DEADLINE)?;
        take_bitmap(engine, frame)?;
        // The host's ticker drains the view's events every frame; a harness that
        // let them queue would measure its own queue growing as the engine's.
        let mut discard = Vec::new();
        engine.drain_events(&mut discard);
        if navigated.is_multiple_of(SAMPLE_EVERY) || navigated == total {
            let taken = soak::sample_tree(pid, navigated);
            println!(
                "webkit-bench: {navigated}/{total} navigations, {:.1} MiB across {} processes",
                taken.rss_mib, taken.processes
            );
            samples.push(taken);
        }
    }
    for view in views {
        engine.destroy(view).map_err(|e| e.to_string())?;
    }
    let verdict = soak::evaluate(&samples, THRESHOLD_PERCENT)?;
    println!("webkit-bench: {}", verdict.sentence());
    Ok(Memory {
        navigations: total,
        views: MEMORY_VIEWS,
        sample_every: SAMPLE_EVERY,
        threshold_percent: THRESHOLD_PERCENT,
        samples,
        verdict,
    })
}

/// Attach, load, frame and destroy `CHURN_CYCLES` views, sampling the process
/// tree every `CHURN_SAMPLE_EVERY` cycles and judging the growth by the M7-02
/// rule (M9-10).
///
/// The navigation soak keeps two views alive and moves them; this one opens and
/// closes tabs.  They leak differently -- a session, a web process or a GTK
/// window that a destroy does not release shows up here and not there -- so the
/// artifact carries both, judged by one threshold.
fn measure_churn(engine: &mut WebKitEngine) -> Result<Churn, String> {
    let pid = std::process::id();
    let mut samples = Vec::new();
    for cycle in 1..=CHURN_CYCLES {
        // A fresh id per cycle: a reused id would let a map entry answer for a view
        // that was destroyed, and the leak this looks for is exactly the entry that
        // was not removed.
        let view = ViewId::new(500 + cycle as u64);
        engine
            .attach(view, RECT, SCALE)
            .map_err(|e| e.to_string())?;
        engine
            .navigate(view, FIRST_FRAME_URL)
            .map_err(|e| e.to_string())?;
        wait_loaded(engine, view, FIRST_FRAME_URL)?;
        let frame = wait_frame(engine, view, DEADLINE)?;
        take_bitmap(engine, frame)?;
        engine.destroy(view).map_err(|e| e.to_string())?;
        // The host's ticker drains events every frame; a harness that let them
        // queue would measure its own queue.
        let mut discard = Vec::new();
        engine.drain_events(&mut discard);
        if cycle.is_multiple_of(CHURN_SAMPLE_EVERY) || cycle == CHURN_CYCLES {
            let taken = soak::sample_tree(pid, cycle);
            println!(
                "webkit-bench: {cycle}/{CHURN_CYCLES} churn cycles, {:.1} MiB across {} processes",
                taken.rss_mib, taken.processes
            );
            samples.push(taken);
        }
    }
    let verdict = soak::evaluate(&samples, THRESHOLD_PERCENT)?;
    println!("webkit-bench: churn {}", verdict.sentence_over("cycles"));
    Ok(Churn {
        cycles: CHURN_CYCLES,
        sample_every: CHURN_SAMPLE_EVERY,
        threshold_percent: THRESHOLD_PERCENT,
        samples,
        verdict,
    })
}

/// The gap list the artifact carries.
fn gaps() -> Gaps {
    Gaps {
        unmeasured: vec![
            "video and audio pacing: no media is played here (M9-10)".to_owned(),
            "IME composition and fractional display scaling: the adapter's named gaps (M9-10)"
                .to_owned(),
            "GTK's paint of the chrome: this measures the engine view and its snapshots, not the window's chrome (M7-04)"
                .to_owned(),
            "the native WebKit widget in the chrome window: this adapter is the off-screen view plus page surface (M9-07)"
                .to_owned(),
        ],
    }
}

/// Measure every scenario, write the artifact and judge the memory soak.
fn run(engine: &mut WebKitEngine) -> Result<(), String> {
    let path = artifact_path();
    if let Some(directory) = path.parent()
        && let Err(error) = std::fs::create_dir_all(directory)
    {
        return Err(format!("cannot create {}: {error}", directory.display()));
    }

    println!("webkit-bench: measuring {FIRST_FRAME_SAMPLES} first frames");
    let first_frame = measure_first_frame(engine)?;
    println!("webkit-bench: measuring {SNAPSHOT_SAMPLES} steady snapshots");
    let snapshot = measure_snapshot(engine)?;
    println!("webkit-bench: measuring {INPUT_SAMPLES} inputs on the host frame clock");
    let input_to_frame = measure_input_to_frame(engine)?;
    println!("webkit-bench: measuring {LIFECYCLE_SAMPLES} attach/destroy pairs");
    let (attach, destroy) = measure_lifecycle(engine)?;
    let total = navigations();
    println!("webkit-bench: soaking {total} navigations for memory");
    let memory = measure_memory(engine, total)?;
    println!("webkit-bench: churning {CHURN_CYCLES} attach/destroy cycles");
    let churn = measure_churn(engine)?;

    let artifact = Artifact {
        generated_at_unix: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|since| since.as_secs())
            .unwrap_or(0),
        host: format!("{} {}", anansi_host::NAME, anansi_host::version()),
        webkit_version: anansi_engine_webkit::version().unwrap_or_else(|| "unknown".to_owned()),
        rect: RectRecord {
            width: RECT.width(),
            height: RECT.height(),
            scale: f64::from(SCALE.get()),
        },
        first_frame,
        snapshot,
        input_to_frame,
        attach,
        destroy,
        memory,
        churn,
        gaps: gaps(),
    };

    let json = serde_json::to_string_pretty(&artifact)
        .map_err(|error| format!("cannot render the artifact: {error}"))?;
    std::fs::write(&path, format!("{json}\n"))
        .map_err(|error| format!("cannot write {}: {error}", path.display()))?;
    println!("{json}");
    println!("webkit-bench: wrote {}", path.display());

    if !artifact.memory.verdict.within_budget {
        return Err(format!(
            "the WebKit memory soak failed: {}",
            artifact.memory.verdict.sentence()
        ));
    }
    if !artifact.churn.verdict.within_budget {
        return Err(format!(
            "the WebKit churn soak failed: {}",
            artifact.churn.verdict.sentence_over("cycles")
        ));
    }
    Ok(())
}

fn main() {
    let mut engine = match WebKitEngine::new() {
        Ok(engine) => engine,
        Err(reason) => {
            // A machine with no display cannot map the GTK surface a snapshot
            // needs (ADR-064).  The skip is named; `maak bench-webkit` prints it
            // and compares no budget, because a skip is not a measurement.
            println!("skipped: {reason}");
            return;
        }
    };
    if let Err(error) = run(&mut engine) {
        eprintln!("webkit-bench: {error}");
        std::process::exit(1);
    }
}
