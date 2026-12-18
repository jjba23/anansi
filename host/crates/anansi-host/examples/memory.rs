// anansi-host -- the real 20-tab memory benchmark M1-10 asks for.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Measure what twenty real Chromium tabs cost, and what suspending nineteen of
//! them releases.
//!
//! M1-10's done-when has a number in it: "a 20-tab benchmark shows the memory
//! actually released."  The mock engine cannot show that -- it has no renderer to
//! release -- so this harness starts the real `anansi-host` binary with the
//! `cef-runtime` feature, completes the real handshake, creates twenty real views
//! through `view.create`, navigates each, then sends `view.suspend` for nineteen
//! of them.  It samples the resident set of the host's whole process tree from
//! `/proc`, because Chromium's renderers are children of the host and counting only
//! the host's own RSS would count almost none of the browser.
//!
//! Three samples are written to `reports/bench/memory-20-tabs.json`:
//!
//! 1. **empty** -- after the handshake, before any view;
//! 2. **twenty tabs** -- twenty created and navigated views;
//! 3. **nineteen suspended** -- after `view.suspend` for every view but the one
//!    that would remain active.
//!
//! The harness fails when suspending does not release memory.  A *small* release
//! is not rounded up: the measured number and the difference are in the artifact,
//! and the check is that the suspended tree is smaller by at least one MiB.  A
//! machine without `ANANSI_CEF` gets a named skip, as README.md the testing and CI chapter asks;
//! `maak bench-memory` supplies the distribution and builds the host this harness
//! starts.
//!
//! The benchmark drives the host over IPC rather than calling `Browser` in this
//! process for one reason: CEF's child processes re-exec the browser program, so
//! the program that bootstraps CEF must be `anansi-host`, not this example.  It
//! does not start the core: the core's `tab-unload` and idle-tick path is proved by
//! its own tests, including one that waits for the event loop to suspend a hidden
//! tab, and this harness measures the host and engine surfaces those commands
//! release.  Saying which process boundary was measured is part of an honest
//! number.

use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anansi_host::platform::platform;
use anansi_ipc::transport::{SOCKET_VARIABLE, TOKEN_VARIABLE, connect_as};
use anansi_ipc::{Connection, Deadline, Endpoint, EventName, Message, Method, RecvError};
use serde::Serialize;
use serde_json::{Value, json};

/// How many tabs the benchmark opens.  M1-10 names twenty.
const TABS: usize = 20;

/// How long each request may take.  A renderer crash is a failure, not a hang.
const REQUEST: Duration = Duration::from_secs(20);

/// How long the host may take to bind its socket and finish the handshake.
const STARTUP: Duration = Duration::from_secs(20);

/// How long a page change gets to settle into renderer processes before the
/// "twenty tabs" sample is taken.
const SETTLE: Duration = Duration::from_secs(4);

/// How long suspension gets to reap renderer processes.  CEF closes a browser on
/// its message loop and the renderer exits asynchronously; this is a bound on that
/// cleanup, not a race the test sleeps through when it is fast.
const RELEASE: Duration = Duration::from_secs(20);

/// One process-tree sample.
#[derive(Clone, Debug, Serialize)]
struct Sample {
    rss_mib: f64,
    processes: usize,
}

/// What the artifact says was measured.
#[derive(Clone, Debug, Serialize)]
struct Artifact {
    generated_at_unix: u64,
    tabs: usize,
    suspended: usize,
    empty: Sample,
    twenty_tabs: Sample,
    nineteen_suspended: Sample,
    released_mib: f64,
    released_percent: f64,
    released_processes: usize,
}

/// The example's own directory's `target/<profile>` directory.
///
/// An example runs from `target/<profile>/examples`, so the host binary is two
/// directories up.  Looking in both places means `cargo run --example` and a
/// direct invocation agree.
fn host_binary() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    [
        exe.parent()?.parent()?.join("anansi-host"),
        exe.parent()?.join("anansi-host"),
    ]
    .into_iter()
    .find(|candidate| candidate.is_file())
}

/// The temporary runtime directory, owned from the moment it exists so that an
/// endpoint or startup failure removes it too.
struct RunDir {
    path: PathBuf,
}

impl RunDir {
    fn new() -> Result<Self, String> {
        let path = std::env::temp_dir().join(format!("anansi-memory-{}", std::process::id()));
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

/// A host process that is killed and reaped if the benchmark returns early, and
/// the cache directory its CEF profile owns.
struct Guard {
    child: Child,
    cache: PathBuf,
}

impl Guard {
    /// Answer an error if the host has died, naming WHEN that matters.  A dead
    /// host leaves an empty process tree, which would otherwise look like a very
    /// successful memory release and write a false artifact.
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

/// A fresh sample of `pid`'s process tree.
fn sample(pid: u32) -> Sample {
    let mut sample = Sample {
        rss_mib: 0.0,
        processes: 0,
    };
    tree(pid, &mut sample);
    sample
}

/// Send one request and return its value, ignoring events that arrive first.
///
/// The host sends view reports on its own clock, so a response can be preceded by
/// an event.  Ignoring those here is deliberate: the benchmark is about memory,
/// and the load's reports are not needed to know that a renderer was created.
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

/// The host, connected and handshaken, or a printed reason it cannot be.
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
    let cache = std::env::temp_dir().join(format!("anansi-memory-cache-{}", std::process::id()));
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
        match connect_as(&platform(), endpoint, "anansi-bench", "0.2.1", REQUEST).await {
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

/// Create and navigate one view.
async fn open_tab(
    connection: &mut Connection,
    next_id: &mut u64,
    index: usize,
) -> Result<(), String> {
    let value = request(
        connection,
        next_id,
        Method::ViewCreate,
        json!({ "buffer": format!("bench-{index}"), "engine": "chromium" }),
    )
    .await?;
    let view = value
        .get("view")
        .and_then(Value::as_str)
        .ok_or_else(|| format!("view.create answered without a handle: {value}"))?;
    request(
        connection,
        next_id,
        Method::ViewCommand,
        json!({
            "view": view,
            "command": "navigate",
            "arguments": {
                "url": format!("data:text/html,<title>tab {index}</title><h1>tab {index}</h1>")
            }
        }),
    )
    .await?;
    // A view starts hidden by design (a new background tab must not paint over
    // the page its user is reading).  The benchmark shows every tab, so the
    // measured tree is a twenty-tab session, not twenty hidden engine objects.
    connection
        .send(&Message::Event {
            name: EventName::ViewShow,
            payload: json!({ "event": "view.show", "view": view, "rect": [0, 0, 1280, 800] }),
        })
        .await
        .map_err(|error| format!("view.show for {view} could not be sent: {error}"))?;
    Ok(())
}

/// Suspend one view by handle.
async fn suspend(connection: &mut Connection, view: &str) -> Result<(), String> {
    connection
        .send(&Message::Event {
            name: EventName::ViewSuspend,
            payload: json!({ "event": "view.suspend", "view": view }),
        })
        .await
        .map_err(|error| format!("view.suspend for {view} could not be sent: {error}"))
}

/// Whether a value is a valid benchmark distribution root: a directory with
/// `libcef.so` somewhere at or below it.
fn cef_root(argument: Option<PathBuf>) -> Option<PathBuf> {
    let root = argument.or_else(|| std::env::var_os("ANANSI_CEF").map(PathBuf::from))?;
    // The standard cache root holds one directory per pinned CEF version, and a
    // distribution is either that directory or its `cef_linux_x86_64` child.
    // Check both layouts before walking the tree.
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
            // `Path::is_dir` follows a symlinked directory, where `DirEntry`'s
            // file type would refuse to descend into a cache laid out with one.
            if path.is_dir() {
                stack.push(path);
            }
        }
    }
    None
}

/// Wait for the process tree to settle after suspension.
///
/// Renderers exit asynchronously, and they do not all exit at once: a sample taken
/// 200 ms after the first `view.suspend` can still contain the other nineteen
/// renderers.  This waits until the tree has stopped shrinking for a few seconds,
/// and answers with the smallest sample seen rather than whatever the last poll
/// happened to catch.  The release interval bounds a browser that never lets go.
async fn wait_settled(pid: u32) -> Sample {
    let deadline = Instant::now() + RELEASE;
    let mut best = sample(pid);
    let mut last_drop = Instant::now();
    loop {
        let current = sample(pid);
        if current.rss_mib + 1.0 < best.rss_mib {
            best = current;
            last_drop = Instant::now();
        }
        if Instant::now() >= deadline || last_drop.elapsed() >= Duration::from_secs(3) {
            return best;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() {
    let Some(host) = host_binary() else {
        println!(
            "skipped: the real 20-tab memory benchmark needs the anansi-host binary beside this example; build it with `cargo build --features anansi-host/cef-runtime --bins`"
        );
        return;
    };
    let Some(root) = cef_root(std::env::args_os().nth(1).map(PathBuf::from)) else {
        println!(
            "skipped: ANANSI_CEF does not name a CEF distribution with libcef.so, so there is no Chromium renderer to measure (ADR-041; maak bench-memory supplies it)"
        );
        return;
    };
    if let Err(error) = run(&host, &root).await {
        eprintln!("bench-memory: {error}");
        std::process::exit(1);
    }
}

/// Take one complete measurement, or answer the first reason it cannot.
///
/// Everything that can fail is an error rather than an exit: returning unwinds
/// through [`RunDir`] and [`Guard`], which remove the runtime and cache
/// directories, so a failed run does not leave a socket or a profile behind.
async fn run(host_binary: &Path, root: &Path) -> Result<(), String> {
    let runtime = RunDir::new()?;
    let endpoint = Endpoint::with_generated_token(runtime.path.join("memory.sock"))
        .map_err(|error| format!("a token must be mintable: {error}"))?;
    let mut host = start_host(host_binary, &endpoint, root)?;
    let pid = host.child.id();
    let mut connection = connect(&endpoint).await?;
    host.ensure_running("before the first sample")?;

    // The empty browser: CEF is initialised and the host is serving, but no view
    // exists.  A moment is allowed for the browser and zygote processes to settle.
    tokio::time::sleep(Duration::from_secs(2)).await;
    host.ensure_running("while the empty browser settled")?;
    let empty = sample(pid);
    println!(
        "bench-memory: empty {:.1} MiB across {} processes",
        empty.rss_mib, empty.processes
    );

    let mut next_id = 1_u64;
    let mut views = Vec::with_capacity(TABS);
    for index in 1..=TABS {
        open_tab(&mut connection, &mut next_id, index)
            .await
            .map_err(|error| format!("tab {index} could not open: {error}"))?;
        views.push(format!("v{index}"));
    }
    tokio::time::sleep(SETTLE).await;
    host.ensure_running("while the twenty tabs settled")?;
    let twenty = sample(pid);
    println!(
        "bench-memory: {TABS} tabs {:.1} MiB across {} processes",
        twenty.rss_mib, twenty.processes
    );
    if twenty.processes <= empty.processes {
        return Err(format!(
            "twenty views created no extra processes ({} then {}), so this run did not measure renderers",
            empty.processes, twenty.processes
        ));
    }

    // Nineteen of twenty: the active tab is the one a browser keeps.  This is the
    // same shape the core's tab-unload test uses.
    let suspended = views.len() - 1;
    for view in &views[..suspended] {
        suspend(&mut connection, view).await?;
    }
    host.ensure_running("while views were suspended")?;
    // The renderer exits once CEF closes the browser; poll until it does instead of
    // assuming one fixed delay is always enough.
    let released = wait_settled(pid).await;
    host.ensure_running("while suspension settled")?;
    println!(
        "bench-memory: {suspended} suspended {:.1} MiB across {} processes",
        released.rss_mib, released.processes
    );

    let released_mib = twenty.rss_mib - released.rss_mib;
    let released_percent = if twenty.rss_mib > 0.0 {
        released_mib / twenty.rss_mib * 100.0
    } else {
        0.0
    };
    let released_processes = twenty.processes.saturating_sub(released.processes);
    if released_processes == 0 {
        return Err(format!(
            "suspending {suspended} views exited no process, so the engine surfaces were not released"
        ));
    }
    if released_mib < 1.0 {
        return Err(format!(
            "suspending {suspended} tabs released only {released_mib:.1} MiB, which does not show the memory was released"
        ));
    }
    host.ensure_running("before writing the artifact")?;
    let artifact = Artifact {
        generated_at_unix: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|since| since.as_secs())
            .unwrap_or(0),
        tabs: TABS,
        suspended,
        empty,
        twenty_tabs: twenty,
        nineteen_suspended: released,
        released_mib,
        released_percent,
        released_processes,
    };

    let _ = request(&mut connection, &mut next_id, Method::Quit, json!({})).await;
    let exited = wait_for_exit(&mut host.child, Duration::from_secs(10)).await;
    if !exited {
        return Err("the host did not exit after quit".to_owned());
    }
    match host.child.try_wait() {
        Ok(Some(status)) if !status.success() => {
            return Err(format!("the host exited with {status} after quit"));
        }
        Ok(_) => {}
        Err(error) => return Err(format!("the host could not be reaped after quit: {error}")),
    }

    // Only a clean run writes the success-shaped artifact: a failed quit must
    // not leave a JSON file that a later reader would take for a measurement.
    let directory = PathBuf::from("reports/bench");
    std::fs::create_dir_all(&directory)
        .map_err(|error| format!("cannot create {}: {error}", directory.display()))?;
    let path = directory.join("memory-20-tabs.json");
    let json = serde_json::to_string_pretty(&artifact)
        .map_err(|error| format!("cannot render the artifact: {error}"))?;
    std::fs::write(&path, format!("{json}\n"))
        .map_err(|error| format!("cannot write {}: {error}", path.display()))?;
    println!("{json}");
    println!("bench-memory: wrote {}", path.display());
    Ok(())
}

/// Wait for a child to exit, and answer whether it did.
async fn wait_for_exit(child: &mut Child, limit: Duration) -> bool {
    let deadline = Instant::now() + limit;
    loop {
        if child.try_wait().ok().flatten().is_some() {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}
