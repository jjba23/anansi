// anansi-host -- the memory and leak soak M7-02 asks for.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! A thousand navigations through the real browser, watching memory and process
//! counts, with suspends and resumes in the middle.
//!
//! M7-02's done-when is a run, a threshold and an artifact.  The harness starts
//! the real `anansi-host` binary with the `cef-runtime` feature, completes the
//! real handshake, opens two views, and navigates them 1,000 times in total --
//! `data:` pages, each load waited for, alternating between the two views so both
//! carry a document history.  Every 50 navigations it samples the resident set
//! and process count of the host's *whole* process tree from `/proc`, because
//! Chromium's renderers are children of the host.  Three times (250, 500 and 750
//! navigations) it suspends the background view, samples, resumes it, samples,
//! and carries on, so the run exercises the lifecycle M1-10's lifecycle model
//! describes and not only page loads.
//!
//! The verdict is `(anansi_host::soak)`: growth from the first sample to the
//! last, in MiB and percent, against the 15% threshold, with a sentence that
//! names the growth either way.  A run over the threshold writes its artifact and
//! exits non-zero naming the growth; a suspend round that releases less than a
//! MiB fails the same way.  The artifact is `reports/bench/soak-1000.json`: the
//! samples, the suspend rounds and the verdict, which is what two runs are
//! compared with.
//!
//! `ANANSI_SOAK_NAVIGATIONS` overrides the 1,000 for a quick development run; the
//! artifact records the number it actually did, and the threshold is the same.
//! A machine without `ANANSI_CEF` gets a named skip; `maak soak` supplies the
//! distribution and builds the host this harness starts.

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anansi_host::platform::platform;
use anansi_host::soak::{self, Sample, SuspendResume, THRESHOLD_PERCENT, Verdict};
use anansi_ipc::transport::{SOCKET_VARIABLE, TOKEN_VARIABLE, connect_as};
use anansi_ipc::{Connection, Deadline, Endpoint, EventName, Message, Method, RecvError};
use serde::Serialize;
use serde_json::{Value, json};

/// How many navigations the soak performs unless the environment says otherwise.
const DEFAULT_NAVIGATIONS: usize = 1_000;

/// How many views the navigations alternate between.
const VIEWS: usize = 2;

/// How often a sample is taken, in navigations.
const SAMPLE_EVERY: usize = 50;

/// How long any one request may take.
const REQUEST: Duration = Duration::from_secs(20);

/// How long one load gets to finish before the soak calls it a failed navigation.
const LOAD: Duration = Duration::from_secs(15);

/// How long the host may take to bind its socket and complete the handshake.
const STARTUP: Duration = Duration::from_secs(20);

/// How long the tree gets to settle after a suspend or a resume.
const SETTLE: Duration = Duration::from_secs(10);

/// The artifact this run writes.
#[derive(Clone, Debug, Serialize)]
struct Artifact {
    generated_at_unix: u64,
    navigations: usize,
    views: usize,
    sample_every: usize,
    threshold_percent: f64,
    samples: Vec<Sample>,
    suspend_resume: Vec<SuspendResume>,
    verdict: Verdict,
    suspend_ok: bool,
    gaps: Vec<String>,
}

/// The example's own directory's `target/<profile>` directory.
fn host_binary() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    [
        exe.parent()?.parent()?.join("anansi-host"),
        exe.parent()?.join("anansi-host"),
    ]
    .into_iter()
    .find(|candidate| candidate.is_file())
}

/// The temporary runtime directory, removed when the run ends however it ends.
struct RunDir {
    path: PathBuf,
}

impl RunDir {
    fn new() -> Result<Self, String> {
        let path = std::env::temp_dir().join(format!("anansi-soak-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path)
            .map_err(|error| format!("cannot create {}: {error}", path.display()))?;
        Ok(Self { path })
    }
}

impl Drop for RunDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

/// A host process that is killed and reaped if the soak returns early.
struct Guard {
    child: Child,
    cache: PathBuf,
}

impl Guard {
    fn ensure_running(&mut self, when: &str) -> Result<(), String> {
        match self.child.try_wait() {
            Ok(None) => Ok(()),
            Ok(Some(status)) => Err(format!("the host exited with {status} {when}")),
            Err(error) => Err(format!("the host could not be checked {when}: {error}")),
        }
    }
}

impl Drop for Guard {
    fn drop(&mut self) {
        if self.child.try_wait().ok().flatten().is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
        let _ = std::fs::remove_dir_all(&self.cache);
    }
}

/// Resident set size of one process, in KiB, from `/proc/<pid>/status`.
fn rss_kib(pid: u32) -> Option<u64> {
    let status = std::fs::read_to_string(format!("/proc/{pid}/status")).ok()?;
    status.lines().find_map(|line| {
        let rest = line.strip_prefix("VmRSS:")?;
        rest.split_whitespace().next()?.parse().ok()
    })
}

/// The direct children of one process, from `/proc/<pid>/task/<pid>/children`.
fn children(pid: u32) -> Vec<u32> {
    std::fs::read_to_string(format!("/proc/{pid}/task/{pid}/children"))
        .ok()
        .map(|text| {
            text.split_whitespace()
                .filter_map(|child| child.parse().ok())
                .collect()
        })
        .unwrap_or_default()
}

/// The RSS and process count of `pid` and every descendant.
fn tree(pid: u32, sample: &mut Sample) {
    if let Some(kib) = rss_kib(pid) {
        sample.rss_mib += kib as f64 / 1024.0;
        sample.processes += 1;
    }
    for child in children(pid) {
        tree(child, sample);
    }
}

/// A fresh sample of `pid`'s process tree, taken after `at` navigations.
fn sample(pid: u32, at: usize) -> Sample {
    let mut sample = Sample {
        at,
        rss_mib: 0.0,
        processes: 0,
    };
    tree(pid, &mut sample);
    sample
}

/// Send one request and return its value, ignoring events that arrive first.
async fn request(
    connection: &mut Connection,
    next_id: &mut u64,
    method: Method,
    params: Value,
) -> Result<Value, String> {
    let id = *next_id;
    *next_id += 1;
    connection
        .send(&Message::Request { id, method, params })
        .await
        .map_err(|error| format!("the request {id} could not be sent: {error}"))?;
    loop {
        match connection.recv(Deadline::after(REQUEST)).await {
            Ok(Message::Response {
                id: answered,
                result,
            }) => {
                if answered != id {
                    return Err(format!(
                        "the host answered {answered} while {id} was owed an answer"
                    ));
                }
                return result.map_err(|error| {
                    format!(
                        "the host refused {id}: {} ({:?})",
                        error.message, error.kind
                    )
                });
            }
            Ok(Message::Event { .. } | Message::Hello { .. } | Message::HelloAck { .. }) => {}
            Ok(other) => return Err(format!("the host sent an unexpected message: {other:?}")),
            Err(RecvError::Timeout) => return Err(format!("request {id} timed out")),
            Err(error) => return Err(format!("the host connection failed: {error}")),
        }
    }
}

/// The host, started against `cef_root` and left to be killed by its guard.
fn start_host(host: &Path, endpoint: &Endpoint, cef_root: &Path) -> Result<Guard, String> {
    let mut loader_path = Path::new(host)
        .parent()
        .expect("the host binary has a parent")
        .as_os_str()
        .to_os_string();
    if let Some(existing) = std::env::var_os("LD_LIBRARY_PATH") {
        loader_path.push(":");
        loader_path.push(existing);
    }
    let cache = std::env::temp_dir().join(format!("anansi-soak-cache-{}", std::process::id()));
    let child = Command::new(host)
        .env(SOCKET_VARIABLE, endpoint.path())
        .env(TOKEN_VARIABLE, endpoint.token())
        .env("ANANSI_ENGINE", "chromium")
        .env("ANANSI_CEF", cef_root)
        .env("CEF_PATH", cef_root)
        .env("LD_LIBRARY_PATH", &loader_path)
        .env("ANANSI_CACHE_DIR", &cache)
        .env_remove("ANANSI_WINDOW")
        .env_remove("ANANSI_OPEN_URL")
        .stdin(Stdio::null())
        .stdout(Stdio::inherit())
        .stderr(Stdio::inherit())
        .spawn()
        .map_err(|error| format!("the host {} could not start: {error}", host.display()))?;
    Ok(Guard { child, cache })
}

/// Connect once the host has bound its socket.
async fn connect(endpoint: &Endpoint) -> Result<Connection, String> {
    let deadline = Instant::now() + STARTUP;
    let mut last = String::from("the socket was not tried");
    while Instant::now() < deadline {
        match connect_as(&platform(), endpoint, "anansi-soak", "0.2.1", REQUEST).await {
            Ok(connection) => return Ok(connection),
            Err(error) => {
                last = error.to_string();
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        }
    }
    Err(format!(
        "the host did not complete the handshake within {STARTUP:?}: {last}"
    ))
}

/// Create one view and show it, answering its handle.
async fn open_view(
    connection: &mut Connection,
    next_id: &mut u64,
    index: usize,
) -> Result<String, String> {
    let value = request(
        connection,
        next_id,
        Method::ViewCreate,
        json!({ "buffer": format!("soak-{index}"), "engine": "chromium" }),
    )
    .await?;
    let view = value
        .get("view")
        .and_then(Value::as_str)
        .ok_or_else(|| format!("view.create answered without a handle: {value}"))?
        .to_owned();
    connection
        .send(&Message::Event {
            name: EventName::ViewShow,
            payload: json!({ "event": "view.show", "view": view, "rect": [0, 0, 1280, 800] }),
        })
        .await
        .map_err(|error| format!("view.show for {view} could not be sent: {error}"))?;
    Ok(view)
}

/// Navigate `view` to `url` and wait until the engine reports the load ended.
async fn navigate_and_wait(
    connection: &mut Connection,
    next_id: &mut u64,
    view: &str,
    url: &str,
) -> Result<(), String> {
    request(
        connection,
        next_id,
        Method::ViewCommand,
        json!({
            "view": view,
            "command": "navigate",
            "arguments": { "url": url }
        }),
    )
    .await?;
    let deadline = Instant::now() + LOAD;
    loop {
        if Instant::now() >= deadline {
            return Err(format!(
                "the load of {url} in {view} did not end within {LOAD:?}"
            ));
        }
        match connection.recv(Deadline::after(LOAD)).await {
            Ok(Message::Event { name, payload }) => {
                if name == EventName::ViewLoadChanged
                    && payload.get("view").and_then(Value::as_str) == Some(view)
                    && payload.get("url").and_then(Value::as_str) == Some(url)
                    && matches!(
                        payload.get("state").and_then(Value::as_str),
                        Some("finished" | "failed")
                    )
                {
                    return Ok(());
                }
            }
            Ok(Message::Response { .. } | Message::Hello { .. } | Message::HelloAck { .. }) => {}
            Ok(other) => return Err(format!("the host sent an unexpected message: {other:?}")),
            Err(RecvError::Timeout) => {
                return Err(format!("the load of {url} in {view} timed out"));
            }
            Err(error) => return Err(format!("the host connection failed: {error}")),
        }
    }
}

/// Suspend or resume one view by handle.
async fn lifecycle(connection: &mut Connection, view: &str, suspended: bool) -> Result<(), String> {
    let (name, event) = if suspended {
        (EventName::ViewSuspend, "view.suspend")
    } else {
        (EventName::ViewResume, "view.resume")
    };
    connection
        .send(&Message::Event {
            name,
            payload: json!({ "event": event, "view": view }),
        })
        .await
        .map_err(|error| format!("{event} for {view} could not be sent: {error}"))
}

/// Wait for the process tree to settle after a lifecycle change, answering the
/// smallest sample seen while it did.
async fn wait_settled(pid: u32, at: usize) -> Sample {
    let deadline = Instant::now() + SETTLE;
    let mut best = sample(pid, at);
    let mut last_drop = Instant::now();
    loop {
        let current = sample(pid, at);
        if current.rss_mib + 1.0 < best.rss_mib {
            best = current;
            last_drop = Instant::now();
        }
        if Instant::now() >= deadline || last_drop.elapsed() >= Duration::from_secs(2) {
            return best;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
}

/// Whether a value is a valid CEF distribution root: a directory with `libcef.so`
/// at or below it.
fn cef_root(argument: Option<PathBuf>) -> Option<PathBuf> {
    let root = argument.or_else(|| std::env::var_os("ANANSI_CEF").map(PathBuf::from))?;
    if let Ok(entries) = std::fs::read_dir(&root) {
        for entry in entries.flatten() {
            let version = entry.path();
            for candidate in [version.clone(), version.join("cef_linux_x86_64")] {
                if candidate.join("libcef.so").is_file() {
                    return Some(root);
                }
            }
        }
    }
    let mut stack = vec![root.clone()];
    while let Some(directory) = stack.pop() {
        if directory.join("libcef.so").is_file() {
            return Some(root);
        }
        let Ok(entries) = std::fs::read_dir(&directory) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push(path);
            }
        }
    }
    None
}

fn navigations() -> usize {
    std::env::var("ANANSI_SOAK_NAVIGATIONS")
        .ok()
        .and_then(|value| value.parse().ok())
        .filter(|count: &usize| *count > 0)
        .unwrap_or(DEFAULT_NAVIGATIONS)
}

/// The navigations a suspend round lands on: a quarter, half and three quarters
/// through the run, when the run is long enough to have them.
fn suspend_rounds(total: usize) -> Vec<usize> {
    if total < 4 * SAMPLE_EVERY {
        return Vec::new();
    }
    vec![total / 4, total / 2, (total * 3) / 4]
        .into_iter()
        .filter(|round| *round > 0)
        .collect()
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let Some(host) = host_binary() else {
        println!(
            "skipped: the memory soak needs the anansi-host binary beside this example; build it with `cargo build --features anansi-host/cef-runtime --bins`"
        );
        return;
    };
    let Some(root) = cef_root(std::env::args_os().nth(1).map(PathBuf::from)) else {
        println!(
            "skipped: ANANSI_CEF does not name a CEF distribution with libcef.so, so there is no Chromium renderer to soak (ADR-041; maak soak supplies it)"
        );
        return;
    };
    if let Err(error) = run(&host, &root).await {
        eprintln!("soak: {error}");
        std::process::exit(1);
    }
}

/// Perform the run or answer the first reason it cannot.
async fn run(host_binary: &Path, root: &Path) -> Result<(), String> {
    let total = navigations();
    let rounds = suspend_rounds(total);
    let runtime = RunDir::new()?;
    let endpoint = Endpoint::with_generated_token(runtime.path.join("soak.sock"))
        .map_err(|error| format!("a token must be mintable: {error}"))?;
    let mut host = start_host(host_binary, &endpoint, root)?;
    let pid = host.child.id();
    let mut connection = connect(&endpoint).await?;
    host.ensure_running("before the first navigation")?;

    let mut next_id = 1_u64;
    let mut views = Vec::with_capacity(VIEWS);
    for index in 1..=VIEWS {
        views.push(
            open_view(&mut connection, &mut next_id, index)
                .await
                .map_err(|error| format!("view {index} could not open: {error}"))?,
        );
    }

    let mut samples = Vec::new();
    let mut suspend_resume = Vec::new();
    let mut navigated = 0_usize;
    while navigated < total {
        navigated += 1;
        let view = &views[(navigated - 1) % views.len()];
        let url = format!(
            "data:text/html,<title>soak {navigated}</title><h1>navigation {navigated}</h1>"
        );
        navigate_and_wait(&mut connection, &mut next_id, view, &url)
            .await
            .map_err(|error| format!("navigation {navigated} failed: {error}"))?;
        host.ensure_running("during the navigations")?;

        if rounds.contains(&navigated) {
            // The background view is suspended, sampled, resumed and sampled; the
            // navigation after this one reloads it (a resumed view has no page of
            // its own until the core navigates it).
            let background = &views[views.len() - 1];
            let before = sample(pid, navigated);
            lifecycle(&mut connection, background, true).await?;
            let suspended = wait_settled(pid, navigated).await;
            lifecycle(&mut connection, background, false).await?;
            let resumed = wait_settled(pid, navigated).await;
            let round = SuspendResume::new(suspend_resume.len() + 1, before, suspended, resumed);
            println!(
                "soak: suspend round {} at {navigated}: released {:.1} MiB, resumed at {:.1} MiB",
                round.round, round.released_mib, round.resumed.rss_mib
            );
            suspend_resume.push(round);
        }

        if navigated.is_multiple_of(SAMPLE_EVERY) || navigated == total {
            let taken = sample(pid, navigated);
            println!(
                "soak: {navigated}/{total} navigations, {:.1} MiB across {} processes",
                taken.rss_mib, taken.processes
            );
            samples.push(taken);
        }
    }

    let verdict = soak::evaluate(&samples, THRESHOLD_PERCENT)?;
    let suspend_ok = suspend_resume.iter().all(SuspendResume::released_enough);
    let artifact = Artifact {
        generated_at_unix: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|since| since.as_secs())
            .unwrap_or(0),
        navigations: total,
        views: VIEWS,
        sample_every: SAMPLE_EVERY,
        threshold_percent: THRESHOLD_PERCENT,
        samples,
        suspend_resume: suspend_resume.clone(),
        verdict: verdict.clone(),
        suspend_ok,
        gaps: vec![
            "the run is the host, engine and Chromium processes; no core is attached, so a \
             leak in the core is M7-02's next slice"
                .to_owned(),
            "resident set only: a leak that stays inside Chromium's allocator high-water mark \
             is not visible to /proc"
                .to_owned(),
        ],
    };

    // The artifact is written before the verdict is judged: a failing run's
    // numbers are the evidence a person compares against the last passing one.
    let directory = PathBuf::from("reports/bench");
    std::fs::create_dir_all(&directory)
        .map_err(|error| format!("cannot create {}: {error}", directory.display()))?;
    let path = directory.join(if total == DEFAULT_NAVIGATIONS {
        "soak-1000.json".to_owned()
    } else {
        format!("soak-{total}.json")
    });
    let json = serde_json::to_string_pretty(&artifact)
        .map_err(|error| format!("cannot render the artifact: {error}"))?;
    std::fs::write(&path, format!("{json}\n"))
        .map_err(|error| format!("cannot write {}: {error}", path.display()))?;

    let _ = request(&mut connection, &mut next_id, Method::Quit, json!({})).await;
    let deadline = Instant::now() + Duration::from_secs(10);
    while host.child.try_wait().ok().flatten().is_none() && Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    println!("soak: {}", verdict.sentence());
    println!("soak: wrote {}", path.display());
    if !suspend_ok {
        let short: Vec<String> = suspend_resume
            .iter()
            .filter(|round| !round.released_enough())
            .map(|round| {
                format!(
                    "round {} released only {:.1} MiB",
                    round.round, round.released_mib
                )
            })
            .collect();
        return Err(format!(
            "a suspend round did not release the {} MiB M1-10 asks for: {}",
            soak::SUSPEND_RELEASE_MIB,
            short.join("; ")
        ));
    }
    if !verdict.within_budget {
        return Err(format!(
            "the soak is over its threshold: {}",
            verdict.sentence()
        ));
    }
    Ok(())
}
