// anansi-host -- the platform side of anansi: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `anansi-host` program.
//!
//! Two modes, decided by the environment and by nothing else, because the real
//! CLI (`--version`, `--engines`, `--doctor`) is M0-09 and a flag invented now
//! would be a flag to un-invent:
//!
//! - *Serve mode.*  When the launcher has set `ANANSI_IPC_SOCKET` and
//!   `ANANSI_IPC_TOKEN`, this program is the IPC server the core connects to
//!   ([`anansi_host::serve`]).  It binds the socket, serves one core
//!   connection, and exits 0 once the core has asked to quit and been answered.
//! - *A plain run.*  With neither variable set it says what it is and exits
//!   successfully, which is what a bare `anansi-host` does and what lets the
//!   workspace's first test keep working before anything is wired up.
//!
//! A *half*-set environment is neither of those: it is a launcher that got its
//! own contract wrong, so it is reported as such (one sentence, non-zero exit)
//! rather than papered over by picking a mode.
//!
//! # Which thread, and why the runtime is built by hand
//!
//! The engine decides the thread before the runtime exists (ADR-042).  Chromium
//! must be initialised on, pumped on and called from one thread, so when the
//! environment asks for it this program bootstraps CEF on the main thread and then
//! builds a *current-thread* runtime on that same thread: every task, and so every
//! engine call, lands where CEF was started.  Every other engine -- the scripted
//! double included -- keeps the multi-threaded runtime the rest of the tree uses.
//!
//! That is why `main` is not `#[tokio::main]`: the attribute picks the runtime
//! before any of this can be read.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use anansi_chrome::{ChromeWindow, WindowInput};
use anansi_host::cli;
use anansi_host::serve::{self, Ended, HostError, Start};
use anansi_ipc::Served;
use tokio::sync::oneshot;

fn main() -> ExitCode {
    // CEF's child processes come first, before any option is parsed: CEF spawns
    // them by re-executing this binary with `--type=…`, and a child that answered
    // "that is not an option this program knows" would take the browser down with
    // it.  A child is recognised by that flag and by nothing else.
    #[cfg(feature = "cef-runtime")]
    if std::env::args().any(|argument| argument.starts_with("--type=")) {
        return match anansi_engine_chromium_cef::bootstrap() {
            Ok(Some(code)) => exit_code(code),
            // A child that CEF did not claim is still a child of this program, and
            // leaving quietly is the only safe answer.
            Ok(None) | Err(_) => ExitCode::SUCCESS,
        };
    }
    // The flags come second: someone asking `--doctor` wants the report, not a
    // session, even when a launcher's environment happens to be in reach.
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    match cli::parse(&arguments) {
        Err(error) => {
            eprintln!("{}: {error}", anansi_host::NAME);
            return ExitCode::FAILURE;
        }
        Ok(Some(mode)) => return cli::run(mode),
        Ok(None) => {}
    }
    match serve::start_from_env() {
        Start::Skeleton => {
            // The one line a plain run prints: the name and version of the
            // library, so that a test can compare the two instead of keeping a
            // copy of either.
            println!("{} {}", anansi_host::NAME, anansi_host::version());
            ExitCode::SUCCESS
        }
        Start::Misconfigured(error) => {
            eprintln!("{}: {error}", anansi_host::NAME);
            ExitCode::FAILURE
        }
        Start::Serve(endpoint) => serve_session(&endpoint),
    }
}

/// Serve one session on the runtime shape the engine needs.
fn serve_session(endpoint: &anansi_ipc::Endpoint) -> ExitCode {
    // ADR-042: the thread that initialises CEF is the thread that serves.  A child
    // process CEF spawned answers with an exit code and leaves; the browser process
    // goes on to build the runtime here.
    #[cfg(feature = "cef-runtime")]
    if asks_for_chromium() {
        // M6-03: a distribution older than the adapter's floor is refused before
        // the library is loaded.  Loading it first is how a version mismatch
        // becomes a crash inside CEF instead of a sentence a person can act on.
        if let Some(reason) = cli::engine_refusal(|name| std::env::var_os(name)) {
            eprintln!("{}: {reason}", anansi_host::NAME);
            return ExitCode::FAILURE;
        }
        match anansi_engine_chromium_cef::bootstrap() {
            Ok(Some(code)) => return exit_code(code),
            Ok(None) => {}
            Err(reason) => {
                eprintln!("{}: {reason}", anansi_host::NAME);
                return ExitCode::FAILURE;
            }
        }
    }
    // ADR-064: GTK 4 owns the thread that initialised it, and the WebKit adapter renders
    // through a GTK surface.  Initialising GTK before the runtime exists is the same
    // shape CEF's bootstrap has, with GLib in place of CEF's message pump.
    #[cfg(feature = "webkit-runtime")]
    if asks_for_webkit()
        && let Err(reason) = anansi_engine_webkit::bootstrap()
    {
        eprintln!("{}: {reason}", anansi_host::NAME);
        return ExitCode::FAILURE;
    }
    // M12 (ADR-082): the experimental Servo adapter is `Rc`-based, so it runs on the
    // thread that bootstrapped it, like CEF and WebKitGTK do for their own reasons.
    // Its first use says what it is: experimental and never a release gate.
    #[cfg(feature = "servo-runtime")]
    if asks_for_servo() {
        if let Err(reason) = anansi_engine_servo::bootstrap() {
            eprintln!("{}: {reason}", anansi_host::NAME);
            return ExitCode::FAILURE;
        }
        eprintln!(
            "{}: servo is an experimental engine: libservo {} is young, several capabilities \
             are named refusals, and it is never a release gate (ADR-082)",
            anansi_host::NAME,
            anansi_engine_servo::SERVO_VERSION
        );
    }
    // The window is opened before the socket is bound, and it is the whole reason a
    // machine with no display gets a sentence instead of a session nobody can see: a
    // requested window that cannot exist is a failure to serve, reported here, before
    // the core is told to connect.
    let window = match open_window(&pages_root(endpoint)) {
        Ok(window) => window,
        Err(error) => {
            eprintln!("{}: {error}", anansi_host::NAME);
            return ExitCode::FAILURE;
        }
    };
    let runtime = match runtime() {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!(
                "{}: the host could not start its runtime: {error}",
                anansi_host::NAME
            );
            return ExitCode::FAILURE;
        }
    };
    runtime.block_on(async {
        match window {
            Some((window, closed, inputs)) => {
                match serve::run_windowed(endpoint, window, closed, inputs).await {
                    Ok(Ended::Core(served)) => ended(served),
                    Ok(Ended::Window) => {
                        // The user closed the window: the socket goes with it, the core
                        // reads that as its host going away, and the launcher stops it
                        // (the failure model).
                        println!(
                            "{}: the window was closed, so the session ends",
                            anansi_host::NAME
                        );
                        ExitCode::SUCCESS
                    }
                    Err(error) => failed(&error),
                }
            }
            None => match serve::run(endpoint).await {
                Ok(served) => ended(served),
                Err(error) => failed(&error),
            },
        }
    })
}

/// The directory a session's page surface lives in.
///
/// It is the directory the socket is in: the launcher creates it owner-only (mode 0700,
/// ADR-043), so a page -- the user's screen -- is as private as the connection that names
/// it.
///
/// The fallback is for a path with no directory at all, which only the filesystem root
/// is: the ipc crate refuses a relative endpoint, and every absolute path but `/` has a
/// parent.  It is written as an answer rather than an `expect` so that a path rule
/// changing somewhere else costs a page surface in the temporary directory, not a panic
/// before the window opens.
fn pages_root(endpoint: &anansi_ipc::Endpoint) -> PathBuf {
    endpoint
        .path()
        .parent()
        .map_or_else(std::env::temp_dir, Path::to_path_buf)
}

/// The window the environment asked for, and the two channels that reach it: the close
/// signal and the page area's input events.
type OpenedWindow = (
    ChromeWindow,
    oneshot::Receiver<()>,
    tokio::sync::mpsc::UnboundedReceiver<WindowInput>,
);

/// The chrome window the environment asked for, and the other halves of its handle.
///
/// `ANANSI_WINDOW=1` asks for one; [`serve::window_requested`] is the one place that
/// decides what counts as asking, so this process and the core cannot disagree.  The
/// close channel is what the window fires when it closes, and the host's select in
/// [`serve::run_windowed`] is what turns that into the end of the session.  The input
/// channel is the other direction: every event the page area produced, which the frame
/// clock forwards to the view's engine (ADR-045).
fn open_window(pages_root: &Path) -> Result<Option<OpenedWindow>, anansi_chrome::ChromeError> {
    if !serve::window_requested() {
        return Ok(None);
    }
    let (closed, receiver) = oneshot::channel();
    let (inputs, receiver_inputs) = tokio::sync::mpsc::unbounded_channel();
    match ChromeWindow::open(
        pages_root,
        hosted_engine(),
        move || {
            // The receiver may be gone if the session ended first; a closed window with
            // nobody listening is not an error, it is a window that was closed.
            let _ = closed.send(());
        },
        move |input| {
            // The session's end drops the receiver; an event with nobody listening is a
            // window that is already closing, and nothing to report.
            let _ = inputs.send(input);
        },
    ) {
        Ok(window) => Ok(Some((window, receiver, receiver_inputs))),
        Err(error) => Err(error),
    }
}

/// The engine the window is asked to host, when the session's engine is one it can host.
///
/// A windowed WebKit session hosts WebKit in the window (ADR-080): the window is the
/// process that owns GTK 4, so its page area is where a native `WebKitWebView` can be the
/// pane a person looks at.  Every other engine -- and a build without the adapter -- asks
/// the window for nothing and keeps the engine in the host, exactly as before.  What the
/// engine declares about itself is the adapter's own table, the one `--capabilities`
/// prints: the host hands it over rather than the window keeping a second copy.
#[cfg(feature = "webkit-runtime")]
fn hosted_engine() -> Option<anansi_chrome::HostedEngine> {
    if !asks_for_webkit() {
        return None;
    }
    Some(anansi_chrome::HostedEngine::webkit(
        anansi_engine_webkit::capabilities::engine_capabilities(),
    ))
}

/// The engine the window is asked to host: none, in a build that has no adapter to host.
#[cfg(not(feature = "webkit-runtime"))]
fn hosted_engine() -> Option<anansi_chrome::HostedEngine> {
    None
}

/// Whether the environment asks for the engine that owns its own thread.
#[cfg(feature = "cef-runtime")]
fn asks_for_chromium() -> bool {
    std::env::var(anansi_host::browser::ENGINE_VARIABLE)
        .map(|name| name == anansi_host::browser::DEFAULT_ENGINE)
        .unwrap_or(true)
}

/// Whether the environment asks for WebKit, which also owns its thread (ADR-064).
#[cfg(feature = "webkit-runtime")]
fn asks_for_webkit() -> bool {
    std::env::var(anansi_host::browser::ENGINE_VARIABLE).is_ok_and(|name| name == "webkit")
}

/// Whether the environment asks for the experimental Servo engine (M12, ADR-082).
#[cfg(feature = "servo-runtime")]
fn asks_for_servo() -> bool {
    std::env::var(anansi_host::browser::ENGINE_VARIABLE).is_ok_and(|name| name == "servo")
}

/// The runtime this session serves on.
///
/// Current-thread when the engine owns its thread -- Chromium (ADR-042) or WebKit
/// (ADR-064) -- and multi-threaded otherwise.
fn runtime() -> std::io::Result<tokio::runtime::Runtime> {
    #[cfg(feature = "cef-runtime")]
    if asks_for_chromium() {
        return tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
    }
    #[cfg(feature = "webkit-runtime")]
    if asks_for_webkit() {
        return tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
    }
    #[cfg(feature = "servo-runtime")]
    if asks_for_servo() {
        return tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
    }
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
}

/// A child process's exit code, as the process's own.
#[cfg(feature = "cef-runtime")]
fn exit_code(code: i32) -> ExitCode {
    ExitCode::from(u8::try_from(code).unwrap_or(1))
}

/// The exit code a finished session gives the process.
///
/// `quit` is a clean end.  A core that closed the socket without quitting is one
/// that went away, and the host has nothing left to serve: the session is over
/// and this process did not fail, so it says so on stderr and exits 0 -- the
/// launcher's policy (README.md, the failure model) is what decides whether another
/// core follows.  A core that had to be disconnected for breaking the protocol
/// is a failure of *this* session and exits non-zero, with the reason named.
fn ended(served: Served) -> ExitCode {
    match served {
        Served::Quit => ExitCode::SUCCESS,
        Served::Disconnected => {
            eprintln!(
                "{}: the core closed the connection without quitting",
                anansi_host::NAME
            );
            ExitCode::SUCCESS
        }
        Served::Rejected { reason } => {
            eprintln!("{}: disconnected the core: {reason}", anansi_host::NAME);
            ExitCode::FAILURE
        }
    }
}

/// One sentence about why serving failed, and a non-zero code.
fn failed(error: &HostError) -> ExitCode {
    eprintln!("{}: {error}", anansi_host::NAME);
    ExitCode::FAILURE
}

#[cfg(test)]
mod tests {
    //! The window's page surface lives beside the socket the session already owns, which
    //! is the directory the launcher made owner-only.

    use std::path::PathBuf;

    use anansi_ipc::Endpoint;

    use super::pages_root;

    /// An endpoint at `path`, with the 64-character token the rule wants.
    fn endpoint(path: &str) -> Endpoint {
        Endpoint::new(path, "0".repeat(64)).expect("an absolute path and a 64-hex token")
    }

    #[test]
    fn a_sessions_pages_live_beside_its_socket() {
        assert_eq!(
            pages_root(&endpoint("/run/user/1000/anansi/anansi.sock")),
            PathBuf::from("/run/user/1000/anansi"),
            "the page surface is in the directory the launcher made owner-only"
        );
    }

    #[test]
    fn a_socket_at_the_root_has_the_root_as_its_directory() {
        assert_eq!(
            pages_root(&endpoint("/anansi.sock")),
            PathBuf::from("/"),
            "a socket directly under the root still has a directory"
        );
    }

    #[test]
    fn the_root_itself_falls_back_to_the_temporary_directory() {
        // The fallback exists for the only path with no directory, which is the root.
        // No session binds a socket there, so this is a safety net, not a mode.
        assert_eq!(
            pages_root(&endpoint("/")),
            std::env::temp_dir(),
            "an endpoint with no directory falls back to the temporary directory"
        );
    }
}
