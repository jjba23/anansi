// anansi-host -- the crash-recovery drills.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! `docs/quality.md` says "every crash path has a recovery test" (M7-05's
//! `Done-when` is that the drills pass for the core, an engine view and the
//! window).  The engine view's drill already exists and is cited rather than
//! copied: `core/tests/veritas/unit/core.scm` asserts what the core does when an
//! engine reports `view.crashed`, and
//! `host/crates/engine-chromium-cef/tests/conformance.rs` proves the adapter
//! reports a renderer that died.  This file is the two other crash paths.
//!
//! # The two layers, and why they are these two
//!
//! 1. *The core's crash*, at the process tree: the real `anansi` launcher starts
//!    the real `anansi-host` and the real Guile core with `ANANSI_ENGINE=mock`,
//!    the test SIGKILLs the core -- the death a kernel, an OOM killer or
//!    `kill -9` produces, and the one no process can clean up after -- and
//!    asserts the launcher ends by itself within a bounded time, names the
//!    signal, and leaves no socket behind.  Nothing is stubbed: the pid is read
//!    from `/proc/<launcher>/task/<launcher>/children` and the core is identified
//!    by its own command line, so the drill never signals the host by accident.
//! 2. *The window's crash*, one layer below the host program.  A real
//!    `ChromeWindow` is opened against a stand-in `anansi-window` that prints the
//!    one `ready` line and then kills itself, and `serve::run_windowed` is driven
//!    in this process: the drill asserts the session ends as `Ended::Window` and
//!    that the socket goes with it.  This is the host's window path with a real
//!    child process, a real pipe and a real socket, and *no display*.
//!
//!    Why not the whole `anansi-host` program: `ChromeWindow` resolves
//!    `anansi-window` beside *its own* executable, so driving the binary would
//!    need the stand-in at `target/debug/anansi-window`, where a built window
//!    program lives.  Writing there would clobber a real artifact and race every
//!    other test that runs a session, so the drill stops at the layer that owns
//!    the window process -- `ChromeWindow` plus `run_windowed` -- and says so.
//!    The GTK window itself is not exercised: it needs a display, and its own
//!    proof is `tests/palette.rs` behind Xvfb.
//!
//! `harness = false` because the drills start processes and print one sentence
//! each, and a libtest transcript is not what a person reading a red build wants:
//! every drill says "proved", "skipped" with a named reason, or "FAILED".
//!
//! A machine whose Guile cannot load the core skips the core drill with the named
//! reason, as README.md, the testing and CI chapter requires, rather than failing as though the
//! protocol were broken.  The window drill needs no interpreter and never skips
//! for one.

use std::ffi::OsString;
use std::os::unix::fs::PermissionsExt as _;
use std::path::{Path, PathBuf};
use std::process::{ExitCode, Stdio};
use std::time::Duration;

use anansi_chrome::{ChromeWindow, WindowInput};
use anansi_host::serve::{self, Ended};
use anansi_ipc::Endpoint;
use tokio::io::{AsyncBufReadExt as _, AsyncReadExt as _, BufReader, Lines};
use tokio::process::{ChildStdout, Command};
use tokio::sync::{mpsc, oneshot};
use tokio::time::timeout;

/// How long a process-tree step may take before a failure is a sentence rather
/// than a hang.  It is the launcher's socket budget plus a Guile start-up plus
/// room for a loaded machine.
const PATIENCE: Duration = Duration::from_secs(40);

/// How long the launcher may take to end once its core was killed.
///
/// Its own numbers: one second of grace for the host to notice, five seconds for
/// the kill it may have to follow with, and room to be scheduled.  A launcher
/// still there after twenty seconds is not recovering.
const SHUTDOWN: Duration = Duration::from_secs(20);

/// What one drill found.
enum Outcome {
    /// The drill ran and the claim holds; the sentence says what it proved.
    Proved(String),
    /// The drill could not run here, with a named reason.
    Skipped(String),
    /// The drill ran and the claim does not hold, with what went wrong.
    Failed(String),
}

fn main() -> ExitCode {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("the drills need a runtime to supervise processes on");
    let mut failed = false;
    failed |= complain("core", runtime.block_on(core_drill()));
    failed |= complain("window", runtime.block_on(window_drill()));
    if failed {
        ExitCode::FAILURE
    } else {
        ExitCode::SUCCESS
    }
}

/// Print one drill's outcome, and answer whether it was a failure.
///
/// A skip is not a failure, and it is not silent either: README.md, the testing and CI chapter
/// asks for a named reason, so the reason is printed where a green run can see it.
fn complain(name: &str, outcome: Outcome) -> bool {
    match outcome {
        Outcome::Proved(sentence) => {
            println!("anansi crash drill ({name}): proved -- {sentence}");
            false
        }
        Outcome::Skipped(reason) => {
            eprintln!("anansi crash drill ({name}) skipped: {reason}");
            false
        }
        Outcome::Failed(reason) => {
            eprintln!("anansi crash drill ({name}): FAILED -- {reason}");
            true
        }
    }
}

// ====== The core's crash ======

/// Kill the core of a real session, and see what the launcher does about it.
async fn core_drill() -> Outcome {
    let core = core_dir();
    if !core.join("anansi").join("core.scm").is_file() {
        return Outcome::Failed(format!(
            "the core directory {} does not hold the core, so this drill could not mean anything",
            core.display()
        ));
    }
    let interpreter = interpreter();
    if let Err(reason) = can_load_core(&interpreter, &core).await {
        return Outcome::Skipped(format!("interpreter-cannot-load-core: {reason}"));
    }

    let runtime = runtime_dir("core");
    let _ = std::fs::remove_dir_all(&runtime);

    // The binary a user starts, with the double for an engine and no URL: a core
    // with nothing to open waits on the connection instead of settling a page and
    // quitting, which is what keeps the crash the only thing that ends this
    // session.  `ANANSI_WINDOW` is removed rather than set, so the drill cannot
    // ask for a window this machine may have no display for.
    let mut launcher = match Command::new(env!("CARGO_BIN_EXE_anansi"))
        .env("ANANSI_GUILE", &interpreter)
        .env("ANANSI_CORE_DIR", &core)
        .env("ANANSI_RUNTIME_DIR", &runtime)
        .env("ANANSI_ENGINE", "mock")
        .env_remove("ANANSI_WINDOW")
        .env_remove("ANANSI_OPEN_URL")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
    {
        Ok(launcher) => launcher,
        Err(error) => {
            return Outcome::Failed(format!("the launcher could not be started: {error}"));
        }
    };
    let stdout = launcher.stdout.take().expect("stdout is piped");
    let mut lines = BufReader::new(stdout).lines();

    // The session is up when the host says it is listening and the core has said
    // hello: two lines the launcher inherits from the host, read the way a user
    // reads them.
    if let Err(reason) = expect_line(&mut lines, "listening on").await {
        let _ = std::fs::remove_dir_all(&runtime);
        return Outcome::Failed(reason);
    }
    if let Err(reason) = expect_line(&mut lines, "core connected").await {
        let _ = std::fs::remove_dir_all(&runtime);
        return Outcome::Failed(reason);
    }

    let launcher_pid = match launcher.id() {
        Some(pid) => pid,
        None => {
            let _ = std::fs::remove_dir_all(&runtime);
            return Outcome::Failed(
                "the launcher has no process id to read its children from".to_owned(),
            );
        }
    };
    let core_pid = match find_core(launcher_pid) {
        Ok(pid) => pid,
        Err(outcome) => {
            let _ = std::fs::remove_dir_all(&runtime);
            return outcome;
        }
    };

    // The crash: SIGKILL, which the core cannot catch, so nothing in this tree --
    // not the launcher, not the host, not the core's own unwind path -- gets a
    // chance to make the ending look tidy.
    if let Err(reason) = signal(core_pid, "KILL") {
        let _ = std::fs::remove_dir_all(&runtime);
        return Outcome::Failed(reason);
    }

    let status = match timeout(SHUTDOWN, launcher.wait()).await {
        Ok(Ok(status)) => status,
        Ok(Err(error)) => {
            let _ = std::fs::remove_dir_all(&runtime);
            return Outcome::Failed(format!("the launcher could not be waited for: {error}"));
        }
        Err(_) => {
            let _ = launcher.start_kill();
            let _ = std::fs::remove_dir_all(&runtime);
            return Outcome::Failed(format!(
                "the launcher was still running {SHUTDOWN:?} after its core was killed, so a killed core hangs a session"
            ));
        }
    };

    let mut stderr = String::new();
    {
        let mut pipe = launcher.stderr.take().expect("stderr is piped");
        if let Err(error) = pipe.read_to_string(&mut stderr).await {
            return Outcome::Failed(format!("the launcher's stderr could not be read: {error}"));
        }
    }

    // The three claims, each with its own sentence when it does not hold: the
    // launcher ended by itself (the timeout above), it *named* the signal rather
    // than pretending the core returned, and it left nothing behind.
    if !stderr.contains("the core was ended by a signal") {
        let _ = std::fs::remove_dir_all(&runtime);
        return Outcome::Failed(format!(
            "the launcher did not report the core's signal, it said: {stderr:?}"
        ));
    }
    if status.code() != Some(1) {
        let _ = std::fs::remove_dir_all(&runtime);
        return Outcome::Failed(format!(
            "a session whose core was killed must fail loudly, and it exited {status} (stderr: {stderr:?})"
        ));
    }
    if let Err(reason) = nothing_left(&runtime) {
        return Outcome::Failed(reason);
    }
    let _ = std::fs::remove_dir_all(&runtime);

    Outcome::Proved(format!(
        "the launcher ended by itself after its core (pid {core_pid}) was killed, \
         reported \"the core was ended by a signal\", and left no socket behind"
    ))
}

/// The core's pid among the launcher's children, identified by its own command
/// line.
///
/// `/proc/<pid>/task/<pid>/children` is the list of this process's direct
/// children, which is exactly the host and the core, and the core is the one
/// whose command line carries the invocation the launcher documents
/// (`launcher::CORE_INVOCATION`).  Reading it rather than guessing from the
/// process name matters: `ANANSI_GUILE` may name any interpreter, and signalling
/// the host instead of the core would be a drill that proves the opposite.
fn find_core(launcher: u32) -> Result<u32, Outcome> {
    let children = match children_of(launcher) {
        Ok(children) => children,
        Err(reason) => {
            return Err(Outcome::Skipped(format!(
                "no-proc-children: the launcher's children could not be listed ({reason}), so this drill cannot find the core to kill"
            )));
        }
    };
    let mut cores: Vec<u32> = children
        .into_iter()
        .filter(|pid| command_line(*pid).contains("(anansi core)"))
        .collect();
    match cores.len() {
        1 => Ok(cores.remove(0)),
        0 => Err(Outcome::Failed(format!(
            "no child of the launcher runs (anansi core); its children are {:?}",
            children_of(launcher)
                .unwrap_or_default()
                .into_iter()
                .map(|pid| (pid, command_line(pid)))
                .collect::<Vec<_>>()
        ))),
        _ => Err(Outcome::Failed(format!(
            "more than one child of the launcher runs (anansi core): {cores:?}"
        ))),
    }
}

// ====== The window's crash ======

/// Start a windowed session whose window process dies, and see what the session
/// does about it.
async fn window_drill() -> Outcome {
    // The stand-in goes beside *this test binary*, because that is where
    // `ChromeWindow` looks: `current_exe` of a test is `target/debug/deps/crash-<hash>`,
    // so the program it resolves is `target/debug/deps/anansi-window` -- a
    // directory cargo keeps test binaries in, and never a built `anansi-window`.
    let program = match std::env::current_exe() {
        Ok(executable) => executable.with_file_name("anansi-window"),
        Err(error) => {
            return Outcome::Failed(format!(
                "the test binary does not know where it is, so it cannot place the stand-in window: {error}"
            ));
        }
    };
    // Unlink any staged `anansi-window` first: another test may have hard-linked the
    // built window binary to this path, and writing through that link would overwrite
    // the build artifact itself.
    let _ = std::fs::remove_file(&program);
    if let Err(error) = std::fs::write(&program, STAND_IN_WINDOW) {
        return Outcome::Failed(format!(
            "the stand-in window program could not be written to {}: {error}",
            program.display()
        ));
    }
    if let Err(error) = std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)) {
        let _ = std::fs::remove_file(&program);
        return Outcome::Failed(format!(
            "the stand-in window program could not be made executable: {error}"
        ));
    }

    let outcome = window_session().await;
    let _ = std::fs::remove_file(&program);
    outcome
}

/// One windowed session, ended by its window dying.
///
/// It is `serve::run_windowed` and the handle around the window program, driven
/// here instead of by `anansi-host`'s `main`: see the module documentation for
/// why the drill stops at this layer.
async fn window_session() -> Outcome {
    let directory = runtime_dir("window");
    let _ = std::fs::remove_dir_all(&directory);
    if let Err(error) = std::fs::create_dir_all(&directory) {
        return Outcome::Failed(format!(
            "the session directory {} could not be created: {error}",
            directory.display()
        ));
    }
    if let Err(error) = std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o700))
    {
        return Outcome::Failed(format!(
            "the session directory {} could not be made private: {error}",
            directory.display()
        ));
    }
    let endpoint = match Endpoint::with_generated_token(directory.join("anansi.sock")) {
        Ok(endpoint) => endpoint,
        Err(error) => {
            let _ = std::fs::remove_dir_all(&directory);
            return Outcome::Failed(format!("the drill's endpoint could not be built: {error}"));
        }
    };

    // The same wiring `anansi-host`'s `open_window` does: the close channel the
    // window fires, and the page-input channel nobody reads here.
    let (closed, closed_rx) = oneshot::channel();
    let (inputs, inputs_rx) = mpsc::unbounded_channel::<WindowInput>();
    let window = match ChromeWindow::open(
        &directory,
        None,
        move || {
            let _ = closed.send(());
        },
        move |input| {
            let _ = inputs.send(input);
        },
    ) {
        Ok(window) => window,
        Err(error) => {
            let _ = std::fs::remove_dir_all(&directory);
            return Outcome::Failed(format!(
                "the stand-in window program could not be opened: {error}"
            ));
        }
    };

    let ended = timeout(
        SHUTDOWN,
        serve::run_windowed(&endpoint, window, closed_rx, inputs_rx),
    )
    .await;
    let socket_left = endpoint.path().exists();

    match ended {
        Ok(Ok(Ended::Window)) => {}
        Ok(Ok(Ended::Core(served))) => {
            let _ = std::fs::remove_dir_all(&directory);
            return Outcome::Failed(format!(
                "a window that died ended the session as the core ({served:?}), not as the window"
            ));
        }
        Ok(Err(error)) => {
            let _ = std::fs::remove_dir_all(&directory);
            return Outcome::Failed(format!(
                "the windowed session failed instead of ending: {error}"
            ));
        }
        Err(_) => {
            let _ = std::fs::remove_dir_all(&directory);
            return Outcome::Failed(format!(
                "the windowed session was still running {SHUTDOWN:?} after its window died, so a crashed window hangs a session"
            ));
        }
    }
    if socket_left {
        let _ = std::fs::remove_dir_all(&directory);
        return Outcome::Failed(format!(
            "the session ended but left its socket {} behind",
            endpoint.path().display()
        ));
    }
    let _ = std::fs::remove_dir_all(&directory);

    Outcome::Proved(
        "a window process that died ended the host's windowed session as Ended::Window, \
         in bounded time, and the socket went with it"
            .to_owned(),
    )
}

/// The stand-in `anansi-window`: it says the one line the host waits for, then
/// dies the way a crash dies.
///
/// `kill -9 $$` and not an exit: a crash leaves the host no way to be told
/// politely, and the reader thread's end-of-output is the only signal there is.
const STAND_IN_WINDOW: &str = "#!/bin/sh\n\
# The stand-in window program this drill starts.  It ignores the page argument the\n\
# host always passes, says `ready` exactly as the real program does, and then dies\n\
# by SIGKILL so nothing gets a chance to clean up.\n\
echo ready\n\
sleep 0.2\n\
kill -9 $$\n";

// ====== Tools ======

/// The core directory of this checkout, computed from the crate's own manifest.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// The interpreter the launcher will use: the environment's, or the launcher's
/// own default.
fn interpreter() -> OsString {
    std::env::var_os("ANANSI_GUILE").unwrap_or_else(|| OsString::from("guile"))
}

/// Whether the interpreter can load the core at all, with the reason when it
/// cannot -- the check `tests/launcher.rs` makes, for the same reason: an
/// interpreter without the core's dependencies would fail *inside* the launcher
/// and be reported as a core failure, which is the wrong diagnosis for a machine
/// that simply has no `guile-json`.
///
/// The load path is the one the launcher passes: the core directory, and the
/// checkout root beside it for `(config …)` (`launcher::core_command`).  A check
/// that used only the first would refuse to run a drill the launcher can run.
async fn can_load_core(interpreter: &OsString, core: &Path) -> Result<(), String> {
    let root = core.parent().unwrap_or_else(|| Path::new("."));
    let output = Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg("(use-modules (anansi core))")
        .stdin(Stdio::null())
        .output()
        .await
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

/// A directory this drill owns under the temporary directory.
fn runtime_dir(what: &str) -> PathBuf {
    std::env::temp_dir().join(format!("anansi-crash-{what}-{}", std::process::id()))
}

/// Read lines until one contains `needle`, or say what was seen instead.
async fn expect_line(
    lines: &mut Lines<BufReader<ChildStdout>>,
    needle: &str,
) -> Result<String, String> {
    let mut seen: Vec<String> = Vec::new();
    loop {
        match timeout(PATIENCE, lines.next_line()).await {
            Ok(Ok(Some(line))) => {
                seen.push(line.clone());
                if line.contains(needle) {
                    return Ok(line);
                }
            }
            Ok(Ok(None)) => {
                return Err(format!(
                    "the launcher's stdout closed before a line containing {needle:?}; it printed {seen:?}"
                ));
            }
            Ok(Err(error)) => {
                return Err(format!("the launcher's stdout could not be read: {error}"));
            }
            Err(_) => {
                return Err(format!(
                    "no line containing {needle:?} arrived within {PATIENCE:?}; the launcher printed {seen:?}"
                ));
            }
        }
    }
}

/// The process ids in `/proc/<parent>/task/<parent>/children`.
fn children_of(parent: u32) -> Result<Vec<u32>, String> {
    let path = format!("/proc/{parent}/task/{parent}/children");
    let text = std::fs::read_to_string(&path).map_err(|error| format!("{path}: {error}"))?;
    Ok(text
        .split_whitespace()
        .filter_map(|pid| pid.parse::<u32>().ok())
        .collect())
}

/// One process's command line, with its argument separators written as spaces.
fn command_line(pid: u32) -> String {
    std::fs::read(format!("/proc/{pid}/cmdline"))
        .map(|bytes| {
            String::from_utf8_lossy(&bytes)
                .replace('\0', " ")
                .trim()
                .to_owned()
        })
        .unwrap_or_else(|error| format!("unreadable: {error}"))
}

/// Send SIGNAME to PID through `kill(1)`.
///
/// A test may start a program that sends a signal; the crate itself may not, which
/// is the launcher's documented limitation ("no signal forwarding beyond
/// stopping").  This is how `tests/launcher.rs` sends SIGTERM, and it is how a
/// drill sends the signal a crash is.
fn signal(pid: u32, name: &str) -> Result<(), String> {
    let status = std::process::Command::new("kill")
        .arg(format!("-{name}"))
        .arg(pid.to_string())
        .status()
        .map_err(|error| format!("the kill program could not be run: {error}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!("kill -{name} {pid} said {status}"))
    }
}

/// The names left in `directory`, with a sentence when it is not empty.
fn nothing_left(directory: &Path) -> Result<(), String> {
    let entries: Vec<OsString> = std::fs::read_dir(directory)
        .map_err(|error| {
            format!(
                "the runtime directory {} could not be read: {error}",
                directory.display()
            )
        })?
        .map(|entry| {
            entry
                .expect("a directory entry must be readable")
                .file_name()
        })
        .collect();
    if entries.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "the session ended but left {entries:?} in {}",
            directory.display()
        ))
    }
}
