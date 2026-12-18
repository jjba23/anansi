// anansi-host -- a real Chromium popup, through the host and the core.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M1-09's headline path against the real engine: a page clicks a
//! `target=_blank` link, Chromium reports it through
//! `LifeSpanHandler::on_before_popup`, the host carries it to the core as
//! `view.new-tab-request`, and the core's default `child` policy creates and
//! activates a second tab.
//!
//! The whole pipeline is the real one: the `anansi` launcher starts the real
//! host and the real Guile core, the host drives the real CEF adapter, and this
//! binary reads the transcript the launcher inherits -- the host's answers and
//! the core's events in the order they crossed the socket.  Nothing here talks to
//! CEF directly, so this is not a test of `popup_action` with a nicer banner; the
//! pure disposition tests stay in the adapter, and this one would fail if any of
//! the engine, host or core dropped the request.
//!
//! # Why a `javascript:` URL
//!
//! Chromium's popup blocker refuses a page-initiated window without a transient
//! user gesture.  A test cannot click a page without a display, but a
//! `javascript:` navigation is itself the gesture: the core opens it, Chromium
//! runs it in the page, and the script clicks a real `<a target="_blank">` link.
//! CEF calls `on_before_popup` for the `about:blank` window that link asks for,
//! which also keeps the check off the network.  The page is a real link request,
//! not a synthetic event pushed into the adapter.
//!
//! # Skip, not pass
//!
//! Run directly without `ANANSI_CEF`, or from a build without the
//! `cef-runtime` feature, this binary prints the named reason and exits
//! successfully, as README.md, the testing and CI chapter asks.  `maak conformance-chromium`
//! never lets that happen: the task fails before it builds this test when no
//! pinned distribution is named, because a green CI job that never started a
//! browser would prove nothing.
//!
//! # Why `harness = false`
//!
//! The launcher owns its children and the CEF thread owns its message loop, so the
//! test is the launcher's supervisor, not a libtest case: it starts one process
//! tree, waits for the transcript, and checks the exit of the whole tree.  The
//! `[[test]]` entry in `Cargo.toml` names the target and the `cef-runtime` feature
//! it needs.

use std::env;
use std::ffi::{OsStr, OsString};
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::thread;
use std::time::{Duration, Instant};

/// How long the whole session gets to reach the child tab and end.  CEF starts a
/// browser process and a renderer, and a loaded CI machine is slower than this
/// checkout; the number is a failure bound, not a race.
const PATIENCE: Duration = Duration::from_secs(90);

/// The popup page: a `javascript:` navigation is the user gesture that lets the
/// page click a real `target=_blank` link, and `about:blank` needs no server or
/// network.
const POPUP: &str = "javascript:(function(){var link=document.createElement(\"a\");link.href=\"about:blank\";link.target=\"_blank\";link.click()})()";

/// The core directory of this checkout, computed from the crate's own manifest.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// The interpreters to try, in order: the test harness's when it names one,
/// otherwise the distribution's Guile and then the one on `PATH`.
///
/// The `ANANSI_GUILE` override is the same one the launcher and the other
/// integration tests use, and it is what `maak conformance-chromium` sets.  Both
/// fallbacks are tried because a `guile` early on `PATH` can be a Guile without
/// the `(json)` module, which is exactly the machine this test should name in a
/// skip rather than fail on.
fn interpreter_candidates() -> Vec<OsString> {
    if let Some(given) = env::var_os("ANANSI_GUILE") {
        return vec![given];
    }
    vec![OsString::from("/usr/bin/guile"), OsString::from("guile")]
}

/// Whether `interpreter` can load `(anansi core)`, with the last line of the
/// failure when it cannot.
///
/// A missing `(json)` is a machine that cannot run this test, not a broken
/// popup path; saying so by name keeps a failed test from being a false alarm.
fn can_load_core(interpreter: &OsStr, core: &Path) -> Result<(), String> {
    // The core's sources are under `core', and the config modules it loads are
    // under the repository root (`config/key-specs.scm'); both are on the load
    // path a real run gets, so a check that named only `core' skipped a machine
    // where the popup path would have run.
    let root = core.parent().unwrap_or(core);
    let output = Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg("(use-modules (anansi core))")
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("the interpreter {interpreter:?} could not be run: {error}"))?;
    if output.status.success() {
        return Ok(());
    }
    let last_line = String::from_utf8_lossy(&output.stderr)
        .lines()
        .rfind(|line| !line.trim().is_empty())
        .unwrap_or("it printed nothing")
        .trim()
        .to_owned();
    Err(format!(
        "{interpreter:?} cannot load (anansi core): {last_line}"
    ))
}

/// The two directories the run owns, removed on every exit path, including a
/// panic.
struct TempDirs {
    runtime: PathBuf,
    cache: PathBuf,
}

impl TempDirs {
    fn new() -> Self {
        let paths = Self {
            runtime: env::temp_dir().join(format!("anansi-cef-popup-{}", std::process::id())),
            cache: env::temp_dir().join(format!("anansi-cef-popup-cache-{}", std::process::id())),
        };
        let _ = std::fs::remove_dir_all(&paths.runtime);
        let _ = std::fs::remove_dir_all(&paths.cache);
        paths
    }
}

impl Drop for TempDirs {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.runtime);
        let _ = std::fs::remove_dir_all(&self.cache);
    }
}

/// A child that is stopped and reaped if the test returns before it does.
///
/// The launcher is not killed outright: SIGTERM is its own shutdown path, and
/// the launcher stops the host and core children it owns.  When `setsid` is
/// available the launcher is a session leader, so the signal goes to the whole
/// process group: a launcher that has already died cannot orphan the children
/// that still hold the pipes and the runtime directory.
struct Guard {
    child: Child,
    grouped: bool,
}

impl Drop for Guard {
    fn drop(&mut self) {
        terminate(&mut self.child, self.grouped);
    }
}

/// The lines the launcher's stdout produced.  The reader thread is detached:
/// the process tree is what this test waits for, and a reader cannot be joined
/// safely when a failed child may still be holding the pipe.  Rust ends the
/// detached reader with the test process.
struct Transcript {
    lines: Receiver<String>,
}

impl Transcript {
    fn start(stdout: ChildStdout) -> Self {
        let (sender, lines) = mpsc::channel();
        thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                if sender.send(line).is_err() {
                    break;
                }
            }
        });
        Self { lines }
    }

    /// The next line, or `None` when the child stopped writing or the interval
    /// passed.  The caller checks the child between two waits, so a timeout is
    /// not yet a failure.
    fn next(&self, timeout: Duration) -> Option<String> {
        self.lines.recv_timeout(timeout).ok()
    }

    /// Every line already queued, in order.
    fn drain(&self) -> Vec<String> {
        self.lines.try_iter().collect()
    }
}

/// Send `signal` to a process, or to the process group `group` when it is one.
fn signal(pid: u32, group: bool, signal: &str) -> bool {
    let target = if group {
        format!("-{pid}")
    } else {
        pid.to_string()
    };
    Command::new("kill")
        .arg(signal)
        .arg(target)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

/// Whether a process or process group still exists.
fn alive(pid: u32, group: bool) -> bool {
    signal(pid, group, "-0")
}

/// Stop a launcher through its own SIGTERM path, then fall back to a bounded
/// SIGKILL if it did not leave.  A child that already exited is left alone only
/// when there is no process group to clean up: a group can outlive the launcher
/// that led it.
fn terminate(child: &mut Child, grouped: bool) {
    let pid = child.id();
    if !grouped && child.try_wait().ok().flatten().is_some() {
        return;
    }
    // `kill` is the launcher's clean shutdown: it stops the host and core it
    // owns.  A platform that does not have the utility (or has no SIGTERM) falls
    // back to the process API at once, rather than waiting out the grace period
    // for a signal that was never delivered.
    let signalled = signal(pid, grouped, "-TERM");
    if !signalled && !grouped {
        let _ = child.kill();
        let _ = child.wait();
        return;
    }
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let child_done = child.try_wait().ok().flatten().is_some();
        let group_done = !grouped || !alive(pid, true);
        if child_done && group_done {
            return;
        }
        if Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(20));
    }
    if grouped {
        let _ = signal(pid, true, "-KILL");
    }
    if child.try_wait().ok().flatten().is_none() {
        let _ = child.kill();
        let _ = child.wait();
    }
}

/// Wait until every line in `needles` has appeared, keeping every line read on
/// the way.
///
/// The order between an engine report, a host answer and a core trace is not the
/// contract this test asserts -- each line is a fact -- so the wait completes on
/// the set, not on a sequence.  The wait is bounded by [`PATIENCE`] and also
/// stops as soon as the child exits: a launcher that failed before the request is
/// a fast failure with a transcript, not a test that hangs until the deadline.
fn expect_all(
    transcript: &Transcript,
    child: &mut Child,
    seen: &mut Vec<String>,
    needles: &[&str],
) -> Result<(), String> {
    let deadline = Instant::now() + PATIENCE;
    loop {
        let found = needles
            .iter()
            .all(|needle| seen.iter().any(|line| line.contains(needle)));
        if found {
            return Ok(());
        }
        // Checked before the read too: a process that prints every few
        // milliseconds must not be able to keep the deadline from ever firing.
        if Instant::now() >= deadline {
            return Err(format!(
                "{needles:?} did not all arrive within {PATIENCE:?}; it printed {seen:?}"
            ));
        }
        if let Some(line) = transcript.next(Duration::from_millis(250)) {
            println!("{line}");
            seen.push(line);
        } else if child
            .try_wait()
            .map_err(|error| format!("the launcher could not be checked: {error}"))?
            .is_some()
        {
            return Err(format!(
                "the launcher exited before {needles:?}; it printed {seen:?}"
            ));
        }
    }
}

/// Wait for the child's exit status, bounded by [`PATIENCE`].
fn wait_for_exit(child: &mut Child) -> Result<ExitStatus, String> {
    let deadline = Instant::now() + PATIENCE;
    loop {
        if let Some(status) = child
            .try_wait()
            .map_err(|error| format!("the launcher could not be checked: {error}"))?
        {
            return Ok(status);
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "the launcher was still running {PATIENCE:?} after the child tab settled"
            ));
        }
        thread::sleep(Duration::from_millis(20));
    }
}

/// Read stderr to a string on its own thread, so a full pipe cannot deadlock the
/// test while it waits on stdout.  The result arrives through a channel because
/// a failed process tree must not be able to make the test wait forever for a
/// thread that is still blocked on a pipe.
fn stderr_reader(mut stderr: impl Read + Send + 'static) -> Receiver<String> {
    let (sender, text) = mpsc::channel();
    thread::spawn(move || {
        let mut text = String::new();
        let _ = stderr.read_to_string(&mut text);
        let _ = sender.send(text);
    });
    text
}

/// Fail with the transcript and stderr a person needs to diagnose a wrong run.
///
/// A panic, not `process::exit`: unwinding runs the child and temporary-directory
/// guards, so a failed test leaves neither a process tree nor a profile behind.
fn fail(reason: String, seen: &[String], stderr: &str) -> ! {
    eprintln!("FAIL: {reason}");
    eprintln!("stdout:\n{}", seen.join("\n"));
    eprintln!("stderr:\n{stderr}");
    panic!("the real CEF popup integration test failed; the transcript is above");
}

fn main() {
    if !cfg!(feature = "cef-runtime") {
        println!(
            "skipped: this test binary was built without the cef-runtime feature, so it cannot drive real Chromium (maak ci builds it without the browser; maak conformance-chromium enables the feature)"
        );
        return;
    }
    let Some(cef) = env::var_os("ANANSI_CEF") else {
        println!(
            "skipped: ANANSI_CEF is not set, so the real CEF popup integration test cannot drive on_before_popup (ADR-041; set it to the pinned distribution to run this check)"
        );
        return;
    };
    let core = core_dir();
    if !core.join("anansi").join("core.scm").is_file() {
        fail(
            format!(
                "the core directory {} does not hold the core, so this test cannot mean anything",
                core.display()
            ),
            &[],
            "",
        );
    }
    let mut interpreter = None;
    let mut why_not = String::from("no Guile interpreter was tried");
    for candidate in interpreter_candidates() {
        match can_load_core(&candidate, &core) {
            Ok(()) => {
                interpreter = Some(candidate);
                break;
            }
            Err(reason) => why_not = reason,
        }
    }
    let Some(interpreter) = interpreter else {
        println!(
            "skipped: the Guile core could not be loaded for the real CEF popup test: {why_not}"
        );
        return;
    };

    // The launcher's binaries live beside this test's executable in `target/debug`;
    // CEF's runtime libraries are copied there by the adapter's build, so the
    // child needs that directory on its loader path even when the caller's own
    // environment did not set one.
    let program = Path::new(env!("CARGO_BIN_EXE_anansi")).to_path_buf();
    let target = program
        .parent()
        .expect("the launcher binary has a parent directory");
    let mut loader_path = target.as_os_str().to_os_string();
    if let Some(existing) = env::var_os("LD_LIBRARY_PATH") {
        loader_path.push(":");
        loader_path.push(existing);
    }

    let dirs = TempDirs::new();

    let cef_path = env::var_os("CEF_PATH").unwrap_or_else(|| cef.clone());
    let configure = |command: &mut Command| {
        command
            .env("ANANSI_GUILE", &interpreter)
            .env("ANANSI_CORE_DIR", &core)
            .env("ANANSI_ENGINE", "chromium")
            .env("ANANSI_CEF", &cef)
            .env("CEF_PATH", &cef_path)
            .env("LD_LIBRARY_PATH", &loader_path)
            .env("ANANSI_CACHE_DIR", &dirs.cache)
            .env("ANANSI_RUNTIME_DIR", &dirs.runtime)
            .env("ANANSI_OPEN_URL", POPUP)
            .env_remove("ANANSI_WINDOW")
            .env_remove("ANANSI_HOST")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
    };
    // `setsid` makes the launcher its own process-group leader, so cleanup can
    // signal the host and core even after the launcher exits.  A machine without
    // the utility still runs the launcher directly; the fallback only loses the
    // ability to clean up an orphaned group.
    let mut grouped = Command::new("setsid");
    grouped.arg(&program);
    configure(&mut grouped);
    println!("running {} with the real CEF popup page", program.display());
    let (child, grouped) = match grouped.spawn() {
        Ok(child) => (child, true),
        Err(_) => {
            let mut direct = Command::new(&program);
            configure(&mut direct);
            match direct.spawn() {
                Ok(child) => (child, false),
                Err(error) => fail(
                    format!(
                        "the launcher {} could not be started: {error}",
                        program.display()
                    ),
                    &[],
                    "",
                ),
            }
        }
    };
    let mut child = Guard { child, grouped };
    let stdout = child.child.stdout.take().expect("stdout is piped");
    let stderr = child.child.stderr.take().expect("stderr is piped");
    let transcript = Transcript::start(stdout);
    let stderr = stderr_reader(stderr);
    let mut seen = Vec::new();

    let result = (|| -> Result<(), String> {
        // The request is one event the core turns into a tab.  The host creates
        // the second view, then the core hides the parent, shows and focuses the
        // child, and prints the child's mode line after its load settles.  The
        // set is the assertion; the exact interleaving belongs to the pipeline,
        // not to this test.
        expect_all(
            &transcript,
            &mut child.child,
            &mut seen,
            &[
                "view.create v1 attached",
                "view.create v2 attached",
                "view.new-tab-request v1 about:blank foreground tab 2 parent 1",
                "view.hide v1 hidden",
                "view.show v2 ",
                "view.focus v2 true",
                "view.command v2 navigate about:blank",
                "mode-line b2",
            ],
        )?;
        if seen.iter().any(|line| {
            line.contains("view.new-tab-request")
                && (line.contains("refused") || line.contains("failed"))
        }) {
            return Err(format!("the core refused the popup: {seen:?}"));
        }
        let mode_line = seen
            .iter()
            .find(|line| line.contains("mode-line b2"))
            .cloned()
            .expect("the wait found the child's mode line");
        if !mode_line.contains("[about:blank]")
            || !mode_line.contains("about:blank")
            || !mode_line.contains("finished")
        {
            return Err(format!(
                "the new tab's mode line did not describe the popup's blank page: {mode_line:?}"
            ));
        }
        if seen
            .iter()
            .any(|line| line.contains("view.create v3 attached"))
        {
            return Err(format!(
                "the engine's one popup created a third view: {seen:?}"
            ));
        }
        let status = wait_for_exit(&mut child.child)?;
        if !status.success() {
            return Err(format!(
                "the launcher ended with {status} after the child tab settled"
            ));
        }
        Ok(())
    })();

    let failed = result.is_err();
    if failed {
        // Stop the launcher through the signal it already handles, so its host
        // and core children close with it.  The reader threads are detached and
        // the pipes are bounded: a failed run cannot become a hung join.
        terminate(&mut child.child, child.grouped);
    }
    for line in transcript.drain() {
        println!("{line}");
        seen.push(line);
    }
    // On success the transcript has already settled the verdict and the launcher
    // has exited; a surviving pipe must not make this wait.  Only a failure needs
    // the child's stderr, and there the receive is short and bounded.
    let stderr = if failed {
        stderr
            .recv_timeout(Duration::from_secs(2))
            .unwrap_or_default()
    } else {
        String::new()
    };
    if let Err(reason) = result {
        fail(reason, &seen, &stderr);
    }
    println!(
        "real CEF on_before_popup became a second tab through the host and the core's default child policy"
    );
}
