// anansi-host -- a real Chromium permission request, through the host and the core.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M6-01c's headline path against the real engine: a page asks for
//! geolocation, Chromium reports it through `PermissionHandler`, the host
//! carries `view.permission-request` to the core, and the core answers from its
//! stored privacy decision with `view.permission-decision`.
//!
//! The privacy file is seeded with an `always` denial for the page's origin.
//! The test starts two headless sessions against the same state directory:
//! the first opens `/first` and the second opens `/second` on that same
//! origin.  Both visits must report a denial to the local server, and each
//! session's transcript must show a `view.permission-request ... (deny)` line
//! and no prompt.  That is the proof that the stored decision, not Chromium's
//! own content setting and not a person answering again, is what the second
//! visit gets -- and that the decision survives a browser restart.
//!
//! # Skip, not pass
//!
//! Run directly without `ANANSI_CEF`, or from a build without the
//! `cef-runtime` feature, this binary prints the named reason and exits
//! successfully, as README.md, the testing and CI chapter asks.  `maak conformance-chromium`
//! runs it with the pinned distribution named.
//!
//! # Why `harness = false`
//!
//! The launcher owns its children and the CEF thread owns its message loop, so
//! the test is the launcher's supervisor, not a libtest case.  The test also
//! owns the local HTTP server and the seeded state directory.

use std::env;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

/// How long the whole session gets to make both visits and end.
const PATIENCE: Duration = Duration::from_secs(90);

/// The core directory of this checkout, computed from the crate's own manifest.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// The interpreters to try, in order.
fn interpreter_candidates() -> Vec<OsString> {
    if let Some(given) = env::var_os("ANANSI_GUILE") {
        return vec![given];
    }
    vec![OsString::from("/usr/bin/guile"), OsString::from("guile")]
}

/// Whether `interpreter` can load `(anansi core)`, with the last line of the
/// failure when it cannot.
fn can_load_core(interpreter: &OsStr, core: &Path, module: &str) -> Result<(), String> {
    let root = core.parent().unwrap_or(core);
    let output = Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg(format!("(use-modules {module})"))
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
    Err(format!("{interpreter:?} cannot load {module}: {last_line}"))
}

/// Seed `state/anansi/privacy.scm` with an `always` geolocation denial for
/// `origin`.
fn seed_privacy(
    interpreter: &OsStr,
    core: &Path,
    state: &Path,
    origin: &str,
) -> Result<(), String> {
    let directory = state.join("anansi");
    fs::create_dir_all(&directory)
        .map_err(|error| format!("creating {} failed: {error}", directory.display()))?;
    let path = directory.join("privacy.scm");
    let escaped = path
        .to_string_lossy()
        .replace('\\', "\\\\")
        .replace('"', "\\\"");
    let expression = format!(
        "(use-modules ((anansi privacy) #:prefix p:)) \
         (let ((store (p:make-privacy-store))) \
         (p:permission-deny! store \"{origin}\" 'geolocation 'always) \
         (p:write-privacy-file! \"{escaped}\" store))"
    );
    let root = core.parent().unwrap_or(core);
    let output = Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg(&expression)
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("seeding the privacy file failed to start: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "seeding the privacy file failed: {}",
            String::from_utf8_lossy(&output.stderr)
        ));
    }
    if !path.is_file() {
        return Err(format!(
            "the privacy seed did not create {}",
            path.display()
        ));
    }
    Ok(())
}

/// The directories the run owns, removed on every exit path.
struct TempDirs {
    runtime: PathBuf,
    cache: PathBuf,
    state: PathBuf,
}

impl TempDirs {
    fn new() -> Self {
        let paths = Self {
            runtime: env::temp_dir().join(format!("anansi-cef-permission-{}", std::process::id())),
            cache: env::temp_dir().join(format!(
                "anansi-cef-permission-cache-{}",
                std::process::id()
            )),
            state: env::temp_dir().join(format!(
                "anansi-cef-permission-state-{}",
                std::process::id()
            )),
        };
        let _ = fs::remove_dir_all(&paths.runtime);
        let _ = fs::remove_dir_all(&paths.cache);
        let _ = fs::remove_dir_all(&paths.state);
        paths
    }
}

impl Drop for TempDirs {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.runtime);
        let _ = fs::remove_dir_all(&self.cache);
        let _ = fs::remove_dir_all(&self.state);
    }
}

/// A child that is stopped and reaped if the test returns before it does.
struct Guard {
    child: Child,
    grouped: bool,
}

impl Drop for Guard {
    fn drop(&mut self) {
        terminate(&mut self.child, self.grouped);
    }
}

/// The lines the launcher's stdout produced.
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

    fn next(&self, timeout: Duration) -> Option<String> {
        self.lines.recv_timeout(timeout).ok()
    }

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

fn alive(pid: u32, group: bool) -> bool {
    signal(pid, group, "-0")
}

/// Stop a launcher through its own SIGTERM path, then fall back to SIGKILL.
fn terminate(child: &mut Child, grouped: bool) {
    let pid = child.id();
    if !grouped && child.try_wait().ok().flatten().is_some() {
        return;
    }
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

/// Wait until every line in `needles` has appeared, keeping every line read.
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
                "the launcher was still running {PATIENCE:?} after both visits"
            ));
        }
        thread::sleep(Duration::from_millis(20));
    }
}

fn stderr_reader(mut stderr: impl Read + Send + 'static) -> Receiver<String> {
    let (sender, text) = mpsc::channel();
    thread::spawn(move || {
        let mut text = String::new();
        let _ = stderr.read_to_string(&mut text);
        let _ = sender.send(text);
    });
    text
}

fn fail(reason: String, seen: &[String], stderr: &str) -> ! {
    eprintln!("FAIL: {reason}");
    eprintln!("stdout:\n{}", seen.join("\n"));
    eprintln!("stderr:\n{stderr}");
    panic!("the real CEF permission integration test failed; the transcript is above");
}

/// Read a query parameter's raw value from a small query string.
fn query_param(query: &str, name: &str) -> Option<String> {
    query.split('&').find_map(|pair| {
        let (key, value) = pair.split_once('=')?;
        (key == name).then(|| value.to_owned())
    })
}

fn respond(stream: &mut TcpStream, content_type: &str, body: &[u8]) -> io::Result<()> {
    let header = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(header.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()
}

/// The test page for `stage` (`first` or `second`): ask for geolocation and
/// report the outcome to `/outcome`.  A parser-blocking script keeps the page
/// loading until that stage's outcome has reached the server, so the headless
/// core cannot quit before the page reports.
fn page_html(stage: &str) -> String {
    format!(
        "<!doctype html><title>{stage}</title><body>\
         <script>\
         function report(result) {{\
           document.title = '{stage}:' + result;\
           fetch('/outcome?stage={stage}&result=' + encodeURIComponent(result));\
         }}\
         navigator.geolocation.getCurrentPosition(\
           function() {{ report('granted'); }},\
           function(error) {{ report(error.code === 1 ? 'denied' : 'allowed'); }},\
           {{timeout: 2000, maximumAge: 0}});\
         </script><script src='/hold?stage={stage}'></script>"
    )
}

type Outcomes = Arc<Mutex<Vec<String>>>;

/// One connection to the test server.
fn serve_page(stream: &mut TcpStream, outcomes: &Outcomes) -> io::Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    let mut request = [0u8; 4096];
    let read = stream.read(&mut request)?;
    let text = String::from_utf8_lossy(&request[..read]);
    let path = text
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .unwrap_or("/");
    if let Some(query) = path.strip_prefix("/outcome?") {
        let stage = query_param(query, "stage").unwrap_or_default();
        let result = query_param(query, "result").unwrap_or_default();
        outcomes
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .push(format!("{stage}:{result}"));
        respond(stream, "text/plain", b"ok")?;
    } else if let Some(query) = path.strip_prefix("/hold?") {
        let stage = query_param(query, "stage").unwrap_or_default();
        let prefix = format!("{stage}:");
        let deadline = Instant::now() + Duration::from_secs(40);
        while Instant::now() < deadline && !ready_for(outcomes, &prefix) {
            thread::sleep(Duration::from_millis(20));
        }
        if ready_for(outcomes, &prefix) {
            respond(stream, "application/javascript", b"window.__held = true;")?;
        }
    } else {
        let stage = if path.starts_with("/second") {
            "second"
        } else {
            "first"
        };
        respond(
            stream,
            "text/html; charset=utf-8",
            page_html(stage).as_bytes(),
        )?;
    }
    Ok(())
}

fn ready_for(outcomes: &Outcomes, prefix: &str) -> bool {
    outcomes
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .iter()
        .any(|entry| entry.starts_with(prefix))
}

/// Start a local HTTP server for the two visits and answer its port and the
/// list of outcomes it receives.
fn page_server() -> io::Result<(u16, Outcomes)> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let outcomes: Outcomes = Arc::new(Mutex::new(Vec::new()));
    let shared = Arc::clone(&outcomes);
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let outcomes = Arc::clone(&shared);
            thread::spawn(move || {
                let _ = serve_page(&mut stream, &outcomes);
            });
        }
    });
    Ok((port, outcomes))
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
            "skipped: ANANSI_CEF is not set, so the real CEF permission integration test cannot drive a page (ADR-041; set it to the pinned distribution to run this check)"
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
        match can_load_core(&candidate, &core, "(anansi core)") {
            Ok(()) => {
                interpreter = Some(candidate);
                break;
            }
            Err(reason) => why_not = reason,
        }
    }
    let Some(interpreter) = interpreter else {
        println!(
            "skipped: the Guile core could not be loaded for the real CEF permission test: {why_not}"
        );
        return;
    };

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
    for directory in [&dirs.runtime, &dirs.cache, &dirs.state] {
        if let Err(error) = fs::create_dir_all(directory) {
            fail(
                format!("creating {} failed: {error}", directory.display()),
                &[],
                "",
            );
        }
    }
    let (port, outcomes) = match page_server() {
        Ok(server) => server,
        Err(error) => fail(format!("starting the page server failed: {error}"), &[], ""),
    };
    let origin = format!("http://127.0.0.1:{port}");
    if let Err(reason) = seed_privacy(&interpreter, &core, &dirs.state, &origin) {
        fail(reason, &[], "");
    }
    let cef_path = env::var_os("CEF_PATH").unwrap_or_else(|| cef.clone());
    let stored = format!("view.permission-request v1 {origin} geolocation (deny)");
    let mut all_seen = Vec::new();
    for stage in ["first", "second"] {
        let page = format!("{origin}/{stage}");
        println!(
            "running {} with the real CEF permission page ({stage} visit)",
            program.display()
        );
        match run_visit(
            &program,
            &cef,
            &cef_path,
            &interpreter,
            &core,
            &loader_path,
            &dirs,
            stage,
            &page,
            &stored,
        ) {
            Ok(lines) => all_seen.extend(lines),
            Err((reason, lines, stderr)) => fail(reason, &lines, &stderr),
        }
    }
    let denied = all_seen
        .iter()
        .filter(|line| line.contains(&stored))
        .count();
    if denied != 2 {
        fail(
            format!("the core answered {denied} stored permission request(s), not two"),
            &all_seen,
            "",
        );
    }
    let actual = outcomes
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .clone();
    let expected = vec!["first:denied".to_owned(), "second:denied".to_owned()];
    if actual != expected {
        fail(
            format!("the two visits reported {actual:?}, not {expected:?}"),
            &all_seen,
            "",
        );
    }
    println!(
        "real CEF permission requests were answered twice from the core's stored decision without a prompt"
    );
}

/// Run one headless visit to `page`, wait for the core's stored-decision trace
/// and the launcher's clean exit, and return the transcript lines.
#[allow(clippy::too_many_arguments)]
fn run_visit(
    program: &Path,
    cef: &OsString,
    cef_path: &OsString,
    interpreter: &OsStr,
    core: &Path,
    loader_path: &OsStr,
    dirs: &TempDirs,
    stage: &str,
    page: &str,
    stored: &str,
) -> Result<Vec<String>, (String, Vec<String>, String)> {
    let runtime = dirs.runtime.join(stage);
    let cache = dirs.cache.join(stage);
    let configure = |command: &mut Command| {
        command
            .env("ANANSI_GUILE", interpreter)
            .env("ANANSI_CORE_DIR", core)
            .env("ANANSI_ENGINE", "chromium")
            .env("ANANSI_CEF", cef)
            .env("CEF_PATH", cef_path)
            .env("LD_LIBRARY_PATH", loader_path)
            .env("ANANSI_CACHE_DIR", &cache)
            .env("ANANSI_RUNTIME_DIR", &runtime)
            .env("XDG_STATE_HOME", &dirs.state)
            .env("ANANSI_OPEN_URL", page)
            .env_remove("ANANSI_WINDOW")
            .env_remove("ANANSI_HOST")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
    };
    let mut grouped = Command::new("setsid");
    grouped.arg(program);
    configure(&mut grouped);
    let (child, grouped) = match grouped.spawn() {
        Ok(child) => (child, true),
        Err(_) => {
            let mut direct = Command::new(program);
            configure(&mut direct);
            match direct.spawn() {
                Ok(child) => (child, false),
                Err(error) => {
                    return Err((
                        format!(
                            "the launcher {} could not be started: {error}",
                            program.display()
                        ),
                        Vec::new(),
                        String::new(),
                    ));
                }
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
        expect_all(
            &transcript,
            &mut child.child,
            &mut seen,
            &[stored, "view.create v1 attached"],
        )?;
        let status = wait_for_exit(&mut child.child)?;
        for line in transcript.drain() {
            println!("{line}");
            seen.push(line);
        }
        if !status.success() {
            return Err(format!("the {stage} visit's launcher ended with {status}"));
        }
        let denied = seen.iter().filter(|line| line.contains(stored)).count();
        if denied != 1 {
            return Err(format!(
                "the {stage} visit got {denied} stored permission answer(s), not one: {seen:?}"
            ));
        }
        if seen
            .iter()
            .any(|line| line.contains("view.permission-request") && line.contains("(prompt)"))
        {
            return Err(format!(
                "the {stage} visit opened a prompt instead of using the stored decision: {seen:?}"
            ));
        }
        Ok(())
    })();
    let failed = result.is_err();
    if failed {
        terminate(&mut child.child, child.grouped);
    }
    for line in transcript.drain() {
        println!("{line}");
        seen.push(line);
    }
    let stderr = if failed {
        stderr
            .recv_timeout(Duration::from_secs(2))
            .unwrap_or_default()
    } else {
        String::new()
    };
    match result {
        Ok(()) => Ok(seen),
        Err(reason) => Err((reason, seen, stderr)),
    }
}
