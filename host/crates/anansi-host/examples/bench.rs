// anansi-host -- the benchmark that writes the M0-10 artifact.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The walking skeleton's numbers, measured rather than assumed.
//!
//! README.org Section 7.1 names budgets and Section 11's M0-10 asks for a
//! harness that records them, so this program measures four things the tree can
//! honestly measure today and writes them as JSON to `reports/bench/`:
//!
//! 1. **Startup.**  The launcher is started for real -- it spawns the host, the
//!    host binds the socket, the core connects and handshakes -- and two
//!    timestamps are taken from its own two observation lines: how long until the
//!    socket was announced, and how long after that the core was connected.  This
//!    is the honest half of "shell window visible": there is no window yet, and a
//!    number for a window nobody opened would be a fiction.  The first launch
//!    after a core change is a *cold* one -- Guile compiles the core -- so the
//!    harness warms the core once and measures the second launch, which is the
//!    path a used checkout pays.
//! 2. **IPC round trip.**  A client asks a real server a real question a few
//!    hundred times over a real socket, and the histogram of those round trips is
//!    reported.  It is the number every command path pays, so it is the one worth
//!    pinning first.
//! 3. **Present.**  The three view backends present the scripted engine's frames as
//!    fast as they can, and the per-present CPU time is histogrammed.  This is the
//!    seam's own cost, not a renderer's: no page is being drawn, and the artifact
//!    says so.  The `frame` arm is the serialised-screen backend (issue #4), which is
//!    why it has a row of its own rather than being folded into the other two.
//! 4. **Prompt ranking.**  The ranker scores a hundred thousand rows to ten, and
//!    the `prompt.rank` handler decodes, validates and ranks the 4,096-row
//!    inline-cap request.  The first is the budget's number; the second keeps the
//!    handler path measured beside it.
//!
//! What is *not* measured, and why, is part of the artifact: first paint, video
//! pacing, key-to-page latency and memory need an engine and a window (M0-06),
//! and a made-up number is worse than a named gap.
//!
//! Run it with `maak bench`, which also resolves the Guile interpreter the core
//! needs and prints where the artifact landed.

use std::hint::black_box;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::Serialize;

use anansi_chrome::{
    ChromeBackend as _, ChromeState, HeadlessChrome, Prompt, PromptRow, TabRow, TabStrip,
};
use anansi_engine_mock::{MockEngine, Page, Script};
use anansi_ipc::{Client, Endpoint, Listener, Method, Server};
use anansi_platform_linux::LinuxPlatform;
use anansi_prompt_rank::{Candidate, rank as rank_prompt_rows};
use anansi_view::{Damage, Frame, FrameSerial, LoadState, Rect, Scale, ViewBackend, ViewId};
use anansi_view_frame::FrameBackend;

/// How many IPC round trips the histogram is built from.
const ROUND_TRIPS: usize = 300;

/// How many frames each backend is asked to present.
const FRAMES: usize = 300;

/// How many rows M2-02's prompt ranking benchmark ranks per sample.
const PROMPT_ROWS: usize = 100_000;

/// How many rows a prompt shows, which is the top-N the ranker returns.
const PROMPT_LIMIT: usize = 10;

/// How many ranking samples the histogram is built from.
const PROMPT_SAMPLES: usize = 60;

/// How many chrome states the frame scenario renders.
const CHROME_RENDERS: usize = 300;

/// The p95 budget README.org Section 7.1 sets for prompt ranking at 100k rows.
const PROMPT_BUDGET_MS: f64 = 16.0;

/// The most rows `prompt.rank` accepts inline, which is also the handler sample.
const PROMPT_HANDLER_ROWS: usize = anansi_host::rank::MAX_ROWS;

/// The words both prompt benchmarks build their rows from.
const PROMPT_SUBJECTS: [&str; 6] = [
    "Codeberg",
    "Documentation",
    "Firefox",
    "History",
    "Bookmark",
    "Example",
];

/// How long the launcher gets to reach its second observation line.
const STARTUP_DEADLINE: Duration = Duration::from_secs(20);

/// A histogram: the values, and the three numbers a budget is written against.
#[derive(Clone, Debug, Serialize)]
struct Histogram {
    count: usize,
    p50_ms: f64,
    p95_ms: f64,
    p99_ms: f64,
    max_ms: f64,
}

impl Histogram {
    /// Build the histogram from raw samples, in milliseconds.
    ///
    /// The percentile is the nearest-rank one: with 300 samples, p95 is the 285th,
    /// which is the value a budget is about.  Interpolating between two samples
    /// would produce a number nobody measured.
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

/// Startup, as the two moments the launcher announces.
#[derive(Clone, Debug, Serialize)]
struct Startup {
    /// How long from spawning the launcher until the host announced its socket.
    host_listening_ms: f64,
    /// How long from the socket being announced until the core had handshaken.
    launcher_to_core_ms: f64,
    /// The line the host printed, verbatim, so the artifact can be checked.
    listening_line: String,
    /// The line the host printed when the core connected, verbatim.
    connected_line: String,
}

/// One backend's frames.
#[derive(Clone, Debug, Serialize)]
struct Present {
    backend: String,
    histogram: Histogram,
    presents: usize,
}

/// What the artifact says was not measured, and why.
#[derive(Clone, Debug, Serialize)]
struct Gaps {
    unmeasured: Vec<String>,
}

/// The whole artifact.
#[derive(Clone, Debug, Serialize)]
struct Artifact {
    generated_at_unix: u64,
    host: String,
    startup: Option<Startup>,
    ipc_round_trip: Option<Histogram>,
    prompt_rank: PromptRank,
    prompt_rank_handler: PromptRankHandler,
    /// The chrome seam: constructing a state with ten tabs and a ten-row prompt,
    /// comparing it with the last one and rendering it (M7-01's chrome budget).
    chrome_render: Histogram,
    present: Vec<Present>,
    gaps: Gaps,
}

/// M2-02's number: a hundred thousand prompt rows ranked to ten, measured.
#[derive(Clone, Debug, Serialize)]
struct PromptRank {
    rows: usize,
    limit: usize,
    samples: usize,
    budget_ms: f64,
    within_budget: bool,
    histogram: Histogram,
}

/// The method's inline path: JSON in, ranked ids out, at the wire-bound cap.
#[derive(Clone, Debug, Serialize)]
struct PromptRankHandler {
    rows: usize,
    limit: usize,
    samples: usize,
    request_bytes: usize,
    max_line_bytes: usize,
    histogram: Histogram,
}

/// The directory the artifacts live in: `reports/bench`, beside the other reports.
fn artifact_directory() -> PathBuf {
    PathBuf::from("reports/bench")
}

/// The directory the built binaries live in.
///
/// An example runs from `target/<profile>/examples`, so the programs it starts
/// are two levels up.  Looking in both places means the harness works whether it
/// was started by cargo or by hand.
fn binaries() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let beside = exe.parent()?.parent()?.to_path_buf();
    if beside.join("anansi").exists() {
        return Some(beside);
    }
    let examples = exe.parent()?.to_path_buf();
    if examples.join("anansi").exists() {
        return Some(examples);
    }
    None
}

/// Measure the launcher: spawn it, wait for its two lines, stop it.
///
/// The launcher is the real one, spawning the real host and the real Guile core;
/// nothing here is a stand-in.  It returns `None`, with a printed reason, when the
/// binaries or the interpreter are not there -- a benchmark that cannot run says
/// so instead of reporting a number it did not take.
fn startup() -> Option<Startup> {
    let binaries = binaries()?;
    let launcher = binaries.join("anansi");
    let runtime = std::env::temp_dir().join(format!("anansi-bench-{}", std::process::id()));
    std::fs::create_dir_all(&runtime).ok()?;

    let started = Instant::now();
    let mut child = Command::new(&launcher)
        .env("ANANSI_RUNTIME_DIR", &runtime)
        .env("ANANSI_CORE_DIR", "core")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| eprintln!("bench: cannot start the launcher: {error}"))
        .ok()?;

    // Read the two lines the host announces.  A deadline keeps a benchmark from
    // hanging a gate, and a missing line is reported as a missing measurement.
    let stdout = child.stdout.take()?;
    let reader = std::io::BufReader::new(stdout);
    let mut listening_line = None;
    let mut connected_line = None;
    let mut listening_ms = f64::NAN;
    let mut connected_ms = f64::NAN;
    let deadline = Instant::now() + STARTUP_DEADLINE;
    for line in std::io::BufRead::lines(reader) {
        let Ok(line) = line else { break };
        if listening_line.is_none() && line.contains("listening on") {
            listening_line = Some(line.clone());
            listening_ms = elapsed_ms(started.elapsed());
        } else if connected_line.is_none() && line.contains("core connected") {
            connected_line = Some(line.clone());
            connected_ms = elapsed_ms(started.elapsed());
            break;
        }
        if Instant::now() > deadline {
            break;
        }
    }

    // Stop the session however it ended: the launcher stops its children on a
    // signal, which is the same path a user's Ctrl-C takes.
    let _ = child.kill();
    let _ = child.wait();
    std::fs::remove_dir_all(&runtime).ok();

    match (listening_line, connected_line) {
        (Some(listening_line), Some(connected_line)) => Some(Startup {
            host_listening_ms: listening_ms,
            launcher_to_core_ms: connected_ms - listening_ms,
            listening_line,
            connected_line,
        }),
        _ => {
            eprintln!("bench: the launcher did not reach both observation lines");
            None
        }
    }
}

/// Milliseconds, as a float, from a `Duration`.
fn elapsed_ms(duration: Duration) -> f64 {
    duration.as_secs_f64() * 1000.0
}

/// Measure a real client asking a real server `ROUND_TRIPS` questions.
#[tokio::main(flavor = "current_thread")]
async fn ipc_round_trip() -> Option<Histogram> {
    let directory = std::env::temp_dir().join(format!("anansi-bench-ipc-{}", std::process::id()));
    std::fs::create_dir_all(&directory).ok()?;
    let endpoint = Endpoint::with_generated_token(directory.join("bench.sock"))
        .map_err(|error| eprintln!("bench: cannot mint an endpoint: {error}"))
        .ok()?;

    // The listener is bound *before* the server task is spawned: a client that
    // connects to a socket nobody has bound yet fails with ENOENT, and a
    // benchmark that measures the race instead of the round trip measures the
    // wrong thing.
    let listener = Listener::bind(&endpoint, &LinuxPlatform::new())
        .map_err(|error| eprintln!("bench: cannot bind: {error}"))
        .ok()?;
    let server = tokio::spawn(async move {
        Server::new(listener, Duration::from_secs(5))
            .serve(|_peer, _method, params| Ok(params))
            .await
            .map_err(|error| error.to_string())
            .map(|_served| ())
    });

    let mut client = Client::connect(&endpoint, Duration::from_secs(5))
        .await
        .map_err(|error| eprintln!("bench: the client cannot connect: {error}"))
        .ok()?;

    let mut samples = Vec::with_capacity(ROUND_TRIPS);
    for index in 0..ROUND_TRIPS {
        let params = serde_json::json!({ "n": index });
        let started = Instant::now();
        let answer = client
            .request(Method::ViewCreate, params, Duration::from_secs(5))
            .await;
        let elapsed = started.elapsed();
        if answer.is_err() {
            eprintln!("bench: a round trip failed; the histogram stops here");
            break;
        }
        samples.push(elapsed_ms(elapsed));
    }

    drop(client);
    let _ = server.await;
    std::fs::remove_dir_all(&directory).ok();

    if samples.is_empty() {
        None
    } else {
        Some(Histogram::of(samples))
    }
}

/// Measure each backend presenting the scripted engine's frames.
///
/// The script is one page; the engine answers with a frame per present, and what
/// is timed is the backend's work -- attach, present, damage bookkeeping -- not a
/// renderer's, because there is no renderer in this build yet.
fn present(backend_name: &str) -> Option<Present> {
    let script = Script::new().with_page(Page::new("https://example.org/", "Example Domain"));
    let mut native = anansi_view_native::NativeBackend::new(anansi_view::RecordingSurface::new());
    let mut texture =
        anansi_view_texture::TextureBackend::new(anansi_view::RecordingSurface::new());
    let mut frame = FrameBackend::new(anansi_view::RecordingSurface::new());
    let terminal = Rect::from_size(anansi_view::Size::new(1280, 720));
    let scale = Scale::new(1.0).expect("1.0 is a scale");
    let view = ViewId::new(1);

    let samples = match backend_name {
        "native" => present_into(&mut native, &script, view, terminal, scale),
        "texture" => present_into(&mut texture, &script, view, terminal, scale),
        "frame" => present_into(&mut frame, &script, view, terminal, scale),
        other => {
            eprintln!("bench: no backend called {other}");
            return None;
        }
    }?;

    Some(Present {
        backend: backend_name.to_owned(),
        histogram: Histogram::of(samples),
        presents: FRAMES,
    })
}

/// The present loop for one backend, typed over the backend.
fn present_into<B: ViewBackend>(
    backend: &mut B,
    script: &Script,
    view: ViewId,
    rect: Rect,
    scale: Scale,
) -> Option<Vec<f64>> {
    let engine = MockEngine::new(script.clone());
    backend
        .attach(view, Box::new(engine), rect, scale)
        .map_err(|error| eprintln!("bench: attach failed: {error}"))
        .ok()?;

    let mut samples = Vec::with_capacity(FRAMES);
    for serial in 0..FRAMES {
        let frame = Frame::new(view, FrameSerial::new(serial as u64), rect.size);
        let started = Instant::now();
        match backend.present(frame, rect, scale, Damage::Full) {
            Ok(_presented) => samples.push(elapsed_ms(started.elapsed())),
            Err(error) => {
                eprintln!("bench: present failed: {error}");
                return None;
            }
        }
    }
    Some(samples)
}

/// The gap list the artifact carries.
fn gaps() -> Gaps {
    Gaps {
        unmeasured: vec![
            "first paint, video pacing and key-to-page latency: they need a real engine (M0-06)"
                .to_owned(),
            "memory, empty and with tabs: no window and no engine to hold one (M0-06, M7-02)"
                .to_owned(),
            "frame pacing at 1080p: what is measured here is the backend seam, not a renderer"
                .to_owned(),
            "GTK's paint of the chrome: chrome_render measures the chrome seam (state construction, comparison, render, present), not pixels (M7-04)"
                .to_owned(),
            "tree search and the other host benchmarks: their code does not exist yet (M4-03)"
                .to_owned(),
        ],
    }
}

/// Rank a hundred thousand rows to ten, sixty times, and histogram the result.
///
/// The rows and queries are deterministic, so two runs on one machine are
/// comparable.  The query cycles through a common single character and several
/// prefixes; `e` occurs in every generated detail, so most samples rank a full
/// candidate set rather than a lucky narrow one.  `black_box` keeps the release
/// build from removing work whose answer only the histogram reads.
fn prompt_rank() -> PromptRank {
    let owned: Vec<(String, String, String)> = (0..PROMPT_ROWS)
        .map(|index| {
            (
                format!("row-{index}"),
                format!(
                    "{} result {index}",
                    PROMPT_SUBJECTS[index % PROMPT_SUBJECTS.len()]
                ),
                format!("https://site-{}.example/path/{index}", index % 97),
            )
        })
        .collect();
    let rows: Vec<Candidate<'_>> = owned
        .iter()
        .map(|(id, title, detail)| Candidate::new(id, title, detail))
        .collect();
    let queries = ["e", "ex", "exa", "exam", "code", "doc", "fire", "hist"];
    let mut samples = Vec::with_capacity(PROMPT_SAMPLES);
    for sample in 0..PROMPT_SAMPLES {
        let query = queries[sample % queries.len()];
        let started = Instant::now();
        let ranked = rank_prompt_rows(query, black_box(&rows), PROMPT_LIMIT);
        samples.push(elapsed_ms(started.elapsed()));
        assert_eq!(
            ranked.len(),
            PROMPT_LIMIT,
            "the benchmark's query must fill the prompt"
        );
    }
    let histogram = Histogram::of(samples);
    PromptRank {
        rows: PROMPT_ROWS,
        limit: PROMPT_LIMIT,
        samples: PROMPT_SAMPLES,
        budget_ms: PROMPT_BUDGET_MS,
        within_budget: histogram.p95_ms <= PROMPT_BUDGET_MS,
        histogram,
    }
}

/// Measure the handler path at the inline row cap, including the JSON shape the
/// host actually parses, and assert the request stays inside the transport line.
fn prompt_rank_handler() -> PromptRankHandler {
    let last = (PROMPT_HANDLER_ROWS - 1).to_string();
    let rows: Vec<serde_json::Value> = (0..PROMPT_HANDLER_ROWS)
        .map(|index| {
            if index + 1 == PROMPT_HANDLER_ROWS {
                return serde_json::json!({"id": index.to_string(), "title": "Example"});
            }
            serde_json::json!({
                "id": index.to_string(),
                "title": format!(
                    "{} result {index:04} in the example index",
                    PROMPT_SUBJECTS[index % PROMPT_SUBJECTS.len()]
                ),
                "detail": format!(
                    "https://example.org/{}/path/{index:04}/documentation",
                    index % 97
                ),
            })
        })
        .collect();
    let line = serde_json::to_string(&serde_json::json!({
        "id": 1,
        "method": "prompt.rank",
        "params": {
            "query": "e",
            "limit": PROMPT_LIMIT,
            "rows": rows,
        },
    }))
    .expect("the benchmark request serializes");
    let request_bytes = line.len();
    assert!(
        request_bytes <= anansi_ipc::MAX_LINE_BYTES,
        "the handler sample must be a request the transport can carry"
    );
    let mut samples = Vec::with_capacity(PROMPT_SAMPLES);
    for _ in 0..PROMPT_SAMPLES {
        let started = Instant::now();
        let message =
            anansi_ipc::decode_line(black_box(&line)).expect("the benchmark line must decode");
        let anansi_ipc::Message::Request { params, .. } = message else {
            panic!("the benchmark line must be a request");
        };
        let answer =
            anansi_host::rank::rank_prompt(&params).expect("the benchmark request is well formed");
        black_box(&answer);
        samples.push(elapsed_ms(started.elapsed()));
        assert_eq!(
            answer["rows"].as_array().map(Vec::len),
            Some(PROMPT_LIMIT),
            "the handler must fill the prompt"
        );
        assert_eq!(
            answer["rows"][0]["id"].as_str(),
            Some(last.as_str()),
            "the handler must rank the last row, not only the first ones"
        );
    }
    PromptRankHandler {
        rows: PROMPT_HANDLER_ROWS,
        limit: PROMPT_LIMIT,
        samples: PROMPT_SAMPLES,
        request_bytes,
        max_line_bytes: anansi_ipc::MAX_LINE_BYTES,
        histogram: Histogram::of(samples),
    }
}

/// The chrome seam: one state rendered per iteration, with ten tabs, ten prompt
/// rows and a changed mode line, through the headless chrome backend.
///
/// What is measured is the chrome's own seam -- building the state, comparing it
/// with the last one (the repaint counter's rule) and handing it to the backend --
/// and not GTK's paint, which needs a display.  It is the budget a frame-path
/// regression in the chrome's state or repaint logic would trip.
fn chrome_render() -> Histogram {
    let mut chrome = HeadlessChrome::new();
    let strip = TabStrip::new(
        1,
        (1..=10)
            .map(|index| TabRow::new(index, format!("tab {index}"), index == 1, false, 0))
            .collect(),
    );
    let rows: Vec<PromptRow> = (1..=10)
        .map(|index| {
            PromptRow::new(format!("row-{index}"), format!("command-{index}"))
                .with_detail("the first line of a command's docstring")
                .with_annotation("F5")
        })
        .collect();
    let mut samples = Vec::with_capacity(CHROME_RENDERS);
    for index in 0..CHROME_RENDERS {
        let state = ChromeState::mode_line(
            "https://example.org/",
            &format!("Example {index}"),
            LoadState::Finished,
        )
        .with_tabs(strip.clone())
        .with_prompt(Some(Prompt::new("Execute command", "do", 0, rows.clone())));
        let started = Instant::now();
        let _changed = chrome.last() != Some(&state);
        if let Err(error) = chrome.render(&state).and_then(|()| chrome.present()) {
            eprintln!("bench: the headless chrome refused a render: {error}");
        }
        samples.push(elapsed_ms(started.elapsed()));
    }
    Histogram::of(samples)
}

fn main() {
    let directory = artifact_directory();
    if let Err(error) = std::fs::create_dir_all(&directory) {
        eprintln!("bench: cannot create {}: {error}", directory.display());
        std::process::exit(1);
    }

    // The first launch after a core change compiles the core (Guile's
    // auto-compilation), which can take twenty seconds and is a *cold* number:
    // it is the compiler's work, not the launcher's.  Warm the core once and
    // measure the second launch, so the budget is about the path a person pays
    // after a checkout has been used.
    println!("bench: warming the core (a cold launch compiles it)");
    let _ = startup();
    println!("bench: measuring startup (launcher + host + core)");
    let startup = startup();
    println!("bench: measuring {ROUND_TRIPS} IPC round trips");
    let ipc_round_trip = ipc_round_trip();
    println!("bench: measuring {FRAMES} presents per backend");
    let present = ["native", "texture", "frame"]
        .into_iter()
        .filter_map(present)
        .collect::<Vec<_>>();
    println!("bench: ranking {PROMPT_ROWS} prompt rows to {PROMPT_LIMIT}");
    let prompt_rank = prompt_rank();
    println!("bench: ranking {PROMPT_HANDLER_ROWS} prompt rows through the handler");
    let prompt_rank_handler = prompt_rank_handler();
    println!("bench: rendering {CHROME_RENDERS} chrome states");
    let chrome_render = chrome_render();

    let artifact = Artifact {
        generated_at_unix: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|since| since.as_secs())
            .unwrap_or(0),
        host: format!("{} {}", anansi_host::NAME, anansi_host::version()),
        startup,
        ipc_round_trip,
        prompt_rank,
        prompt_rank_handler,
        chrome_render,
        present,
        gaps: gaps(),
    };

    let path = directory.join("walking-skeleton.json");
    match serde_json::to_string_pretty(&artifact) {
        Ok(json) => {
            if let Err(error) = std::fs::write(&path, format!("{json}\n")) {
                eprintln!("bench: cannot write {}: {error}", path.display());
                std::process::exit(1);
            }
            println!("{json}");
            println!("bench: wrote {}", path.display());
        }
        Err(error) => {
            eprintln!("bench: cannot render the artifact: {error}");
            std::process::exit(1);
        }
    }

    // A measurement that did not happen is a failure: the artifact says which
    // ones are missing, and the exit code says whether any is.
    let missing = artifact.startup.is_none() || artifact.ipc_round_trip.is_none();
    if missing {
        eprintln!("bench: some measurements could not be taken; see the gaps in the artifact");
        std::process::exit(1);
    }
}
