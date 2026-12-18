// anansi-host -- the minimal running example, as a test.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! `maak demo`, asserted (README.md, a session, concretely and the roadmap; tasks M0-02, M0-07, M1-06).
//!
//! The demo is the whole pipeline in one process tree: the real launcher starts the
//! real host and the real core, the host attaches a real view to a real display
//! backend, the scripted double reports a load, and the core applies it and prints the
//! mode line before quitting.  Nothing in the path is a stub except the pixels.
//!
//! This file is what keeps that sentence true.  It starts the binary a user starts,
//! with `ANANSI_ENGINE=mock` and a URL to open, reads the transcript off the
//! inherited stdout, and asserts:
//!
//! - the three processes met (the handshake line);
//! - the engine is the double, and the line says so;
//! - the view was created, attached and commanded to navigate;
//! - the four events arrived in the protocol's order, and the title reached a buffer;
//! - the mode line was printed *after* the load settled, which is the repaint rule
//!   M0-08's test states for the chrome;
//! - the session ended by itself, with the `quit` command, and exited 0.
//!
//! A machine whose Guile cannot load the core skips with a named reason, as the testing and CI chapter
//! requires, rather than failing as though the pipeline were broken.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use tokio::io::{AsyncBufReadExt as _, BufReader, Lines};
use tokio::process::{ChildStdout, Command};
use tokio::time::timeout;

/// How long the demo may take.  It is a whole process tree on a loaded machine, and
/// the number is generous because a demo that is slow is not a demo that is wrong.
const PATIENCE: Duration = Duration::from_secs(40);

/// The URL the demo opens.
const URL: &str = "https://example.org/";

/// The core directory of this checkout, computed from the crate's own manifest.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// The interpreter the launcher will use: the environment's, or the launcher's own
/// default.
fn interpreter() -> std::ffi::OsString {
    std::env::var_os("ANANSI_GUILE").unwrap_or_else(|| std::ffi::OsString::from("guile"))
}

/// Whether the interpreter can load the core at all, with the reason when it cannot.
///
/// The same check the launcher's own test makes, and for the same reason: an
/// interpreter without the core's dependencies would fail *inside* the launcher and be
/// reported as a core failure, which is the wrong diagnosis for a machine that simply
/// has no `guile-json`.
async fn can_load_core(interpreter: &std::ffi::OsString, core: &Path) -> Result<(), String> {
    // The launcher passes the core directory and the checkout root as load
    // paths (`config_load_path`), because the core reads `(config key-specs)`
    // from the root; a check that passed only `-L core` would refuse an
    // interpreter the launcher itself can use.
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

/// Read lines until one contains `needle`, keeping everything read on the way.
async fn expect_line(
    lines: &mut Lines<BufReader<ChildStdout>>,
    seen: &mut Vec<String>,
    needle: &str,
) -> String {
    loop {
        match timeout(PATIENCE, lines.next_line()).await {
            Ok(read) => match read.expect("the demo's stdout is readable") {
                Some(line) => {
                    seen.push(line.clone());
                    if line.contains(needle) {
                        return line;
                    }
                }
                None => panic!(
                    "the demo's stdout closed before a line containing {needle:?}; it printed {seen:?}"
                ),
            },
            Err(_) => panic!(
                "no line containing {needle:?} arrived within {PATIENCE:?}; the demo printed {seen:?}"
            ),
        }
    }
}

#[tokio::test]
async fn the_demo_opens_a_page_reports_its_title_and_quits() {
    let core = core_dir();
    assert!(
        core.join("anansi").join("core.scm").is_file(),
        "the core directory {} does not hold the core, so this test cannot mean anything",
        core.display()
    );

    let interpreter = interpreter();
    if let Err(reason) = can_load_core(&interpreter, &core).await {
        eprintln!("anansi demo skipped: interpreter-cannot-load-core: {reason}");
        return;
    }

    let runtime = std::env::temp_dir().join(format!("anansi-demo-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&runtime);

    let mut launcher = Command::new(env!("CARGO_BIN_EXE_anansi"))
        .env("ANANSI_GUILE", &interpreter)
        .env("ANANSI_CORE_DIR", &core)
        .env("ANANSI_RUNTIME_DIR", &runtime)
        .env("ANANSI_ENGINE", "mock")
        .env("ANANSI_OPEN_URL", URL)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .expect("cargo builds both programs before it runs the tests");
    let stdout = launcher.stdout.take().expect("stdout is piped");
    let mut lines = BufReader::new(stdout).lines();
    let mut seen = Vec::new();

    // 1. The three processes met.
    let connected = expect_line(&mut lines, &mut seen, "core connected").await;
    assert!(
        connected.starts_with("anansi-host: core connected (anansi-core "),
        "the handshake line names the core, got {connected:?}"
    );

    // 2. The engine is the double, and the line says which one it is.
    let engine = expect_line(&mut lines, &mut seen, "engine mock").await;
    assert!(
        engine.ends_with("engine mock attached"),
        "the line names the engine this host drives, got {engine:?}"
    );

    // 3. The core opened the URL through the command registry, and the host attached
    //    and commanded the view.
    let created = expect_line(&mut lines, &mut seen, "view.create").await;
    assert!(
        created.contains("v1"),
        "the host answered with a view handle, got {created:?}"
    );
    let commanded = expect_line(&mut lines, &mut seen, "view.command").await;
    assert!(
        commanded.contains("navigate") && commanded.contains(URL),
        "the command is the navigation the core asked for, got {commanded:?}"
    );

    // 4. The four events, in the protocol's order (the IPC).
    expect_line(&mut lines, &mut seen, "view.load-changed v1 started").await;
    expect_line(&mut lines, &mut seen, "view.url-changed v1").await;
    let title = expect_line(&mut lines, &mut seen, "view.title-changed v1").await;
    expect_line(&mut lines, &mut seen, "view.load-changed v1 finished").await;
    assert!(
        title.contains("example.org"),
        "the double titles a page after its URL, so the core's buffer has a title: {title:?}"
    );

    // 5. The mode line, after the load settled: the core's own report of the state
    //    M0-08 will draw.
    let mode_line = expect_line(&mut lines, &mut seen, "anansi: mode-line").await;
    assert!(
        mode_line.contains("finished") && mode_line.contains(URL) && mode_line.contains("mock"),
        "the mode line carries the state, the URL and the engine hello-ack announced, got {mode_line:?}"
    );

    // 6. The session ended by itself: the core quit through the `quit` command, and
    //    the launcher exited 0 without a signal or a complaint.
    expect_line(&mut lines, &mut seen, "the page settled, so the demo quits").await;
    let status = timeout(PATIENCE, launcher.wait())
        .await
        .expect("the demo ends by itself")
        .expect("the launcher is waitable");
    let mut stderr = String::new();
    {
        use tokio::io::AsyncReadExt as _;
        launcher
            .stderr
            .take()
            .expect("stderr is piped")
            .read_to_string(&mut stderr)
            .await
            .expect("the demo's stderr is readable");
    }
    assert_eq!(
        status.code(),
        Some(0),
        "a finished demo is a clean end; stdout was {seen:?}, stderr was {stderr:?}"
    );
    for complaint in ["anansi-core stopped", "anansi-host: the core closed"] {
        assert!(
            !stderr.contains(complaint),
            "the demo ended cleanly, so nothing should look like a failure: {stderr:?}"
        );
    }
    let _ = std::fs::remove_dir_all(&runtime);
}
