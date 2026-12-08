// navigisto-host -- the launcher, tested by starting it and signalling it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The launcher's end-to-end gate: three real processes, one real signal.
//!
//! The `navigisto` launcher is started with nothing but a runtime directory, an
//! interpreter and the core directory; it mints its own token, starts the host,
//! waits for the socket, and starts the Guile core.  The test never learns the
//! socket path or the token -- that is the point of the launcher owning them --
//! so it observes the session the way a user does, through the launcher's
//! inherited stdout, and then sends the launcher the signal a window manager's
//! session end would send.
//!
//! # Skipping, never passing silently
//!
//! The core needs a Guile that can load `(json)`, and this machine's `PATH` has
//! one that cannot.  So the test takes the interpreter from `NAVIGISTO_GUILE`
//! (set by whoever runs the suite; the tooling wires it in), checks that the
//! interpreter can load the core module at all, and *skips with a named reason*
//! when it cannot -- README.org, Section 9: "A test that cannot run on a runner
//! is skipped with a named reason, never silently passed."  A skip prints the
//! reason, so a green run that skipped says so in its output.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use tokio::io::{AsyncBufReadExt as _, BufReader, Lines};
use tokio::process::{Child, ChildStdout, Command};
use tokio::time::timeout;

/// How long the whole session may take to reach the handshake line.
///
/// It is the launcher's socket budget (ten seconds) plus a Guile start-up plus
/// room for a loaded machine: the point is to fail with a sentence instead of
/// hanging, not to race a fast start.
const PATIENCE: Duration = Duration::from_secs(40);

/// How long the launcher may take to leave after SIGTERM.
///
/// "Within a few seconds" is the promise: both children are killed and waited
/// for, and a launcher that is still there ten seconds later is not stopping.
const SHUTDOWN: Duration = Duration::from_secs(10);

/// The core directory of this checkout, computed from the crate's own manifest.
///
/// `host/crates/navigisto-host` is three directories under the repository root,
/// so the path is derived rather than searched for: a test that walked upwards
/// looking for a `core` directory would pass in a checkout that had one anywhere.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// The interpreter the launcher will use: the environment's, or the default the
/// launcher itself falls back to.
fn interpreter() -> OsString {
    std::env::var_os("NAVIGISTO_GUILE").unwrap_or_else(|| OsString::from("guile"))
}

/// Whether `interpreter` can load `(navigisto core)` at all, with the reason why
/// not when it cannot.
///
/// The check is the module load and nothing else: it exercises the same load path
/// (`-L` on the core directory) and the same dependencies (`(json)` above all)
/// that the real invocation does, without needing a socket at all -- and without
/// it, a broken interpreter would fail inside the launcher and be reported as a
/// core failure, which is the wrong diagnosis.
async fn can_load_core(interpreter: &OsString, core: &Path) -> Result<(), String> {
    let root = core.parent().unwrap_or_else(|| Path::new("."));
    let output = Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg("(use-modules (navigisto core))")
        .stdin(Stdio::null())
        .output()
        .await
        .map_err(|error| format!("the interpreter {interpreter:?} could not be run: {error}"))?;
    if output.status.success() {
        return Ok(());
    }
    // The *last* line of stderr is the reason: Guile prints a backtrace and then
    // the sentence that says what was wrong, and a report that quoted the first
    // line would say "Backtrace:" and leave the reader to scroll.
    let last_line = String::from_utf8_lossy(&output.stderr)
        .lines()
        .rfind(|line| !line.trim().is_empty())
        .unwrap_or("it printed nothing")
        .trim()
        .to_owned();
    Err(format!(
        "{interpreter:?} cannot load (navigisto core): {last_line}"
    ))
}

/// Read lines until one contains `needle`, quoting everything seen on the way if
/// none does.
async fn expect_line(lines: &mut Lines<BufReader<ChildStdout>>, needle: &str) -> String {
    let mut seen: Vec<String> = Vec::new();
    loop {
        match timeout(PATIENCE, lines.next_line()).await {
            Ok(read) => match read.expect("the launcher's stdout is readable") {
                Some(line) => {
                    seen.push(line.clone());
                    if line.contains(needle) {
                        return line;
                    }
                }
                None => panic!(
                    "the launcher's stdout closed before a line containing {needle:?} arrived; it printed {seen:?}"
                ),
            },
            Err(_) => panic!(
                "no line containing {needle:?} arrived within {PATIENCE:?}; the launcher printed {seen:?}"
            ),
        }
    }
}

/// Send SIGTERM to `child` through `kill(1)`.
///
/// A test may start a program that sends a signal; the crate itself may not,
/// which is the launcher's documented limitation.  The status of `kill` is
/// asserted by the caller so that a machine without it fails loudly instead of
/// timing out.
fn send_term(child: &Child) -> std::process::ExitStatus {
    let pid = child.id().expect("a running process has an id");
    std::process::Command::new("kill")
        .arg("-TERM")
        .arg(pid.to_string())
        .status()
        .expect("the kill program must be runnable")
}

/// The names left in a directory, for the "no socket behind" assertion.
fn entries(directory: &Path) -> Vec<OsString> {
    std::fs::read_dir(directory)
        .expect("the runtime directory must exist")
        .map(|entry| {
            entry
                .expect("a directory entry must be readable")
                .file_name()
        })
        .collect()
}

#[tokio::test]
async fn the_launcher_starts_the_core_and_stops_cleanly_on_sigterm() {
    let core = core_dir();
    assert!(
        core.join("navigisto").join("core.scm").is_file(),
        "the core directory {} does not hold the core, so this test cannot mean anything",
        core.display()
    );

    let interpreter = interpreter();
    if let Err(reason) = can_load_core(&interpreter, &core).await {
        eprintln!("navigisto launcher e2e skipped: interpreter-cannot-load-core: {reason}");
        return;
    }

    let runtime = std::env::temp_dir().join(format!("navigisto-launcher-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&runtime);

    let mut launcher = Command::new(env!("CARGO_BIN_EXE_navigisto"))
        .env("NAVIGISTO_GUILE", &interpreter)
        .env("NAVIGISTO_CORE_DIR", &core)
        .env("NAVIGISTO_RUNTIME_DIR", &runtime)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .expect("cargo builds both programs before it runs the tests");
    let stdout = launcher.stdout.take().expect("stdout is piped");
    let mut lines = BufReader::new(stdout).lines();

    // The handshake line is the proof that all three processes met: the host bound
    // the socket the launcher minted, and the core connected to it with the
    // launcher's token.  It reaches this test through the launcher's inherited
    // stdout, exactly as it reaches a user's terminal.
    let connected = expect_line(&mut lines, "core connected").await;
    assert!(
        connected.starts_with("navigisto-host: core connected (navigisto-core "),
        "the handshake line must name the core the launcher started, got {connected:?}"
    );

    // The runtime directory exists, is private, and holds the socket the host
    // bound -- the test reads the *directory* the launcher was told to use and
    // learns nothing else about the endpoint.
    let mode = {
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::metadata(&runtime)
            .expect("the launcher creates its runtime directory")
            .permissions()
            .mode()
            & 0o777
    };
    assert_eq!(mode, 0o700, "the runtime directory is private to its owner");
    assert_eq!(
        entries(&runtime).len(),
        1,
        "the runtime directory holds exactly the socket while the session runs, got {:?}",
        entries(&runtime)
    );

    // A session end, as a window manager or a `kill` from a shell would send it.
    let sent = send_term(&launcher);
    assert!(sent.success(), "the signal must be sent, got {sent:?}");

    let status = timeout(SHUTDOWN, launcher.wait())
        .await
        .expect("the launcher must leave within a few seconds of SIGTERM")
        .expect("the launcher must be waitable");
    let mut stderr = String::new();
    {
        use tokio::io::AsyncReadExt as _;
        launcher
            .stderr
            .take()
            .expect("stderr is piped")
            .read_to_string(&mut stderr)
            .await
            .expect("the launcher's stderr is readable");
    }

    assert_eq!(
        status.code(),
        Some(0),
        "a signalled shutdown is a clean end and exits 0; stderr was {stderr:?}"
    );
    assert!(
        entries(&runtime).is_empty(),
        "the launcher removes the socket on the way out, and it left {:?}",
        entries(&runtime)
    );
    let _ = std::fs::remove_dir_all(&runtime);
}

#[tokio::test]
async fn the_launcher_reports_a_host_that_cannot_start_rather_than_waiting() {
    // A host that cannot be started is a wrong `NAVIGISTO_HOST`, and the launcher
    // must say which child failed instead of waiting out its socket budget.
    let runtime = std::env::temp_dir().join(format!(
        "navigisto-launcher-bad-host-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&runtime);

    let output = Command::new(env!("CARGO_BIN_EXE_navigisto"))
        .env(
            "NAVIGISTO_HOST",
            "/nonexistent/navigisto-host-for-this-test",
        )
        .env("NAVIGISTO_RUNTIME_DIR", &runtime)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .await
        .expect("the launcher binary must run");

    assert_eq!(
        output.status.code(),
        Some(1),
        "a launcher that could not start the host fails"
    );
    let errors = String::from_utf8_lossy(&output.stderr);
    assert!(
        errors.contains("navigisto-host-for-this-test"),
        "the sentence must name the program it could not start, got {errors:?}"
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).is_empty(),
        "nothing was listening, so nothing may claim it was"
    );
    assert!(
        entries(&runtime).is_empty(),
        "a launcher that never got a socket leaves none behind, found {:?}",
        entries(&runtime)
    );
    let _ = std::fs::remove_dir_all(&runtime);
}

#[tokio::test]
async fn a_child_that_leaves_on_its_own_ends_the_session_with_its_own_code() {
    // The other half of supervision: the launcher is not the one deciding to
    // stop.  The *core* leaves, and the launcher must stop the host, give the
    // session that child's exit code, and clean up -- with a zero staying zero and
    // a non-zero passed on rather than invented.
    //
    // The core here is a stand-in for the interpreter: everything the launcher
    // asks of an interpreter is "run this program with `-L` and `-c`", so a shell
    // script that ignores its arguments is an honest double, and it works on a
    // machine whose Guile cannot load the core at all.  A real Guile core never
    // leaves first in v0 (it waits for the socket to close), which is exactly why
    // this branch needs a double.
    for code in [0, 3] {
        let runtime = std::env::temp_dir().join(format!(
            "navigisto-launcher-child-exit-{code}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&runtime);
        let script = std::env::temp_dir().join(format!(
            "navigisto-fake-core-{code}-{}.sh",
            std::process::id()
        ));
        std::fs::write(&script, format!("#!/bin/sh\nexit {code}\n"))
            .expect("the stand-in core must be writable");
        {
            use std::os::unix::fs::PermissionsExt as _;
            std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755))
                .expect("the stand-in core must be executable");
        }

        let output = Command::new(env!("CARGO_BIN_EXE_navigisto"))
            .env("NAVIGISTO_GUILE", &script)
            .env("NAVIGISTO_CORE_DIR", "/nonexistent-core-directory")
            .env("NAVIGISTO_RUNTIME_DIR", &runtime)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output()
            .await
            .expect("the launcher binary must run");

        assert_eq!(
            output.status.code(),
            Some(code),
            "a core that exited {code} gives the launcher that code; stderr was {:?}",
            String::from_utf8_lossy(&output.stderr)
        );
        let errors = String::from_utf8_lossy(&output.stderr);
        if code == 0 {
            assert!(
                errors.is_empty(),
                "a session that ended cleanly says nothing, got {errors:?}"
            );
        } else {
            assert!(
                errors.contains(&format!("the core exited with status {code}")),
                "the sentence must name the child and its code, got {errors:?}"
            );
        }
        assert!(
            entries(&runtime).is_empty(),
            "a session that ended still removes its socket, and it left {:?}",
            entries(&runtime)
        );
        let _ = std::fs::remove_dir_all(&runtime);
        let _ = std::fs::remove_file(&script);
    }
}

#[tokio::test]
async fn a_relative_runtime_directory_is_refused() {
    // A relative runtime directory would mean different sockets in the two
    // children, whichever directory each of them happened to start in.  The rule
    // ("the socket path is absolute") comes from the ipc crate's endpoint, and
    // this test is the launcher holding itself to it rather than creating a
    // directory it cannot name absolutely.
    let output = Command::new(env!("CARGO_BIN_EXE_navigisto"))
        .env("NAVIGISTO_RUNTIME_DIR", "relative/runtime-dir")
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .await
        .expect("the launcher binary must run");

    assert_eq!(
        output.status.code(),
        Some(1),
        "a relative runtime directory is a failure, not a session"
    );
    let errors = String::from_utf8_lossy(&output.stderr);
    assert!(
        errors.contains("not absolute"),
        "the sentence must say what is wrong with the path, got {errors:?}"
    );
    assert!(
        String::from_utf8_lossy(&output.stdout).is_empty(),
        "nothing was listening, so nothing may claim it was"
    );
    assert!(
        !Path::new("relative/runtime-dir").exists(),
        "a refused path must not be created"
    );
}
