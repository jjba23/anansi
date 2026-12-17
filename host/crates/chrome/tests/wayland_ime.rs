// anansi-chrome -- the window's input method on Wayland.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The window's input method on Wayland, under a private headless compositor.
//!
//! M7-04 asks that pre-edit and commit are verified on Wayland as well as on X11
//! (ADR-083).  X11 has its proof in `tests/windowed.rs`, which injects a dead key
//! through XTest on a private Xvfb.  Wayland has no XTest: the compositor delivers
//! keys over the virtual-keyboard protocol, and `wtype` is a client for it.  This
//! binary owns a private headless `labwc` (wlroots' headless backend, no GPU and no
//! seat), re-runs itself inside it, opens the real `anansi-window` through
//! [`ChromeWindow`], and drives `wtype` against the compositor: a dead acute then `e`
//! must cross the window's wire as an `Ime(Preedit)` and an `Ime(Commit "é")`.
//!
//! # Skipping, never passing silently
//!
//! A machine with no `labwc` or no `wtype` cannot own a Wayland compositor or press a
//! key in it, so this test prints a named skip and passes; `maak ci` never needs
//! either.  A compositor that starts but a window that does not open, or a key that
//! never becomes a pre-edit, is a failure: that is the code, not the machine.

use std::env;
use std::fs;
use std::os::unix::fs::PermissionsExt as _;
use std::path::PathBuf;
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::{
    ChromeState, ChromeWindow, KeyClaims, PageEvent, Pane, WindowInput, WindowState,
};
use anansi_view::{ImeEvent, LoadState, Rect, Size, ViewId};

/// The variable that tells a re-run of this binary that it is the test's child.
const CHILD_MARKER: &str = "ANANSI_WAYLAND_IME_TEST_CHILD";

/// The one view and pane the child shows.
const VIEW: ViewId = ViewId::new(1);
const PANE: Rect = Rect::new(0, 0, Size::new(640, 480));

/// How long the test waits for one thing before failing.
const PATIENCE: Duration = Duration::from_secs(30);

fn main() -> ExitCode {
    if env::var_os(CHILD_MARKER).is_some() {
        return match run() {
            Ok(()) => ExitCode::SUCCESS,
            Err(reason) => {
                eprintln!("wayland ime: {reason}");
                ExitCode::FAILURE
            }
        };
    }
    match parent() {
        Ok(()) => ExitCode::SUCCESS,
        Err(reason) => {
            eprintln!("wayland ime: {reason}");
            ExitCode::FAILURE
        }
    }
}

/// Whether `program` is on PATH (a small shell probe; the test is display-only).
fn program_on_path(program: &str) -> bool {
    Command::new("sh")
        .arg("-c")
        .arg(format!("command -v {program} >/dev/null 2>&1"))
        .status()
        .is_ok_and(|status| status.success())
}

/// Start a private headless compositor, re-run this binary inside it, and report.
fn parent() -> Result<(), String> {
    if !program_on_path("labwc") || !program_on_path("wtype") {
        println!(
            "wayland ime skipped: `labwc` and `wtype` are needed for a private headless             Wayland compositor and virtual-keyboard key injection, and one is not on PATH"
        );
        return Ok(());
    }
    let runtime = TempDir::create()?;
    // A compositor reads its session's configuration and autostart from
    // `$XDG_CONFIG_HOME/labwc` (or `~/.config/labwc`).  A user's session runs its own
    // desktop there, which would take the seat and the focus from this private
    // compositor; `-C` points it at an empty directory so only this test's window exists.
    let config = runtime.path().join("config");
    fs::create_dir_all(&config).map_err(|error| {
        format!("the compositor configuration directory could not be made: {error}")
    })?;
    let labwc = Command::new("labwc")
        .env("XDG_RUNTIME_DIR", runtime.path())
        .env("XDG_CONFIG_HOME", &config)
        .env("HOME", runtime.path())
        .env("WLR_BACKENDS", "headless")
        .env("WLR_RENDERER", "pixman")
        .env("WLR_LIBINPUT_NO_DEVICES", "1")
        .env("XKB_DEFAULT_LAYOUT", "us")
        .env("XKB_DEFAULT_VARIANT", "intl")
        .env_remove("DISPLAY")
        .env_remove("WAYLAND_DISPLAY")
        .arg("-C")
        .arg(&config)
        .args(["-s", "sleep 60"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| format!("labwc could not be started: {error}"))?;
    let mut labwc = labwc;
    let _cleanup = ChildGuard(&mut labwc);
    let deadline = Instant::now() + PATIENCE;
    let wayland = loop {
        if let Ok(entries) = fs::read_dir(runtime.path())
            && let Some(name) = entries.filter_map(|entry| entry.ok()).find_map(|entry| {
                let name = entry.file_name().to_string_lossy().into_owned();
                (name.starts_with("wayland-") && !name.ends_with(".lock")).then_some(name)
            })
        {
            break name;
        }
        if Instant::now() >= deadline {
            return Err("labwc started but published no Wayland socket".to_owned());
        }
        sleep(Duration::from_millis(50));
    };
    // A headless compositor has no keyboard until a client creates one.  Warm the
    // seat with one virtual-keyboard connection before the window maps: a compositor
    // with no keyboard capability when the first view appears can leave that view
    // unfocused for every key that follows, which is a flake no retry of the keys
    // fixes.  `labwc` may also still be placing its first surface right after the
    // socket appears, so the warm-up waits for one round trip and then a moment more.
    let warm = Command::new("wtype")
        .args(["-k", "Shift_L"])
        .env("XDG_RUNTIME_DIR", runtime.path())
        .env("WAYLAND_DISPLAY", &wayland)
        .env("XKB_DEFAULT_LAYOUT", "us")
        .env("XKB_DEFAULT_VARIANT", "intl")
        .env_remove("DISPLAY")
        .status();
    if !warm.is_ok_and(|status| status.success()) {
        return Err("the compositor's virtual keyboard could not be opened".to_owned());
    }
    sleep(Duration::from_millis(500));
    stage_window_program()?;
    let current = env::current_exe().map_err(|error| format!("unknown binary: {error}"))?;
    let output = Command::new(current)
        .env(CHILD_MARKER, "1")
        .env("XDG_RUNTIME_DIR", runtime.path())
        .env("WAYLAND_DISPLAY", &wayland)
        .env("GDK_BACKEND", "wayland")
        // A headless labwc runs no input-method service (ibus, fcitx), so GTK's own
        // compose context is the session's method: the same `GtkIMMulticontext` the
        // window creates, driven by the toolkit's simple module instead of a session's
        // IME.  The producer and its signals are the same on both.
        .env("GTK_IM_MODULE", "simple")
        .env_remove("DISPLAY")
        // Cargo runs test binaries with `target/debug` on LD_LIBRARY_PATH, where a CEF
        // runtime places its own `libvulkan.so.1`; GTK's Wayland surface dies on that
        // Vulkan ("surface no longer available") before the window can say `ready`.
        // The child needs no cargo library path of its own.
        .env_remove("LD_LIBRARY_PATH")
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("the child could not be started: {error}"))?;
    let stderr = String::from_utf8_lossy(&output.stderr);
    if !output.status.success() {
        return Err(format!(
            "the Wayland IME session failed ({}):\n{stderr}",
            output.status
        ));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    if !stdout.trim().is_empty() {
        print!("{stdout}");
    }
    println!("wayland ime: a pre-edit and its commit crossed the window's wire");
    Ok(())
}

/// Kill the compositor when the parent returns, however it returns.
struct ChildGuard<'a>(&'a mut Child);

impl Drop for ChildGuard<'_> {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// The private runtime directory the compositor's socket lives in.
struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn create() -> Result<Self, String> {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |duration| duration.as_nanos());
        let path =
            env::temp_dir().join(format!("anansi-wayland-ime-{}-{nonce}", std::process::id()));
        fs::create_dir_all(&path)
            .map_err(|error| format!("the runtime directory could not be made: {error}"))?;
        // A Wayland compositor refuses a runtime directory other users can read.
        fs::set_permissions(&path, fs::Permissions::from_mode(0o700))
            .map_err(|error| format!("the runtime directory could not be made private: {error}"))?;
        Ok(Self { path })
    }

    fn path(&self) -> &PathBuf {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// Put the window program beside this test binary, as `ChromeWindow::open` finds it.
fn stage_window_program() -> Result<(), String> {
    let beside = env::current_exe()
        .map_err(|error| format!("this binary cannot find itself: {error}"))?
        .with_file_name("anansi-window");
    let _ = fs::remove_file(&beside);
    let program = env!("CARGO_BIN_EXE_anansi-window");
    if fs::hard_link(program, &beside).is_err() {
        fs::copy(program, &beside).map_err(|error| {
            format!(
                "the window program could not be placed beside this test ({}): {error}",
                beside.display()
            )
        })?;
    }
    Ok(())
}

/// The child: open the window on the compositor's Wayland socket and type a composition.
fn run() -> Result<(), String> {
    let root = TempDir::create()?;
    let (sender, inputs) = mpsc::channel();
    let window = ChromeWindow::open(
        root.path(),
        None,
        || {},
        move |input| {
            let _ = sender.send(input);
        },
    )
    .map_err(|error| format!("the window did not open on Wayland: {error}"))?;
    window.show(
        WindowState::new(
            ChromeState::mode_line("https://example.org/", "wayland ime", LoadState::Finished),
            vec![Pane::new(VIEW, PANE, true)],
        )
        .with_claims(KeyClaims::from_chords(["g", "C-x", "ESC"])),
    );
    // A Wayland compositor gives a new surface the keyboard a moment after it maps, and
    // the fake keyboard drops a key typed before that; so the composition is retried
    // until both phases arrive rather than sent once to a window that may not have the
    // seat yet.  Each attempt is a fresh dead acute and `e`.
    let deadline = Instant::now() + PATIENCE;
    let mut last_events: Vec<anansi_chrome::PageInput> = Vec::new();
    while Instant::now() < deadline {
        sleep(Duration::from_millis(300));
        type_key("dead_acute")?;
        type_key("e")?;
        let events: Vec<anansi_chrome::PageInput> = collect(&inputs, Duration::from_millis(400))
            .into_iter()
            .filter_map(|input| match input {
                WindowInput::Page(page) => Some(page),
                _ => None,
            })
            .collect();
        let preedit = events.iter().any(|input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Ime(ImeEvent::Preedit { text, .. }) if !text.is_empty()
                )
        });
        let commit = events.iter().any(|input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Ime(ImeEvent::Commit { text }) if text == "é"
                )
        });
        if preedit && commit {
            return Ok(());
        }
        last_events = events;
    }
    Err(format!(
        "the Wayland composition never arrived as a pre-edit and a commit; the last attempt \
         wrote: {last_events:#?}"
    ))
}

/// Press and release the key named by a keysym with `wtype` (the virtual keyboard).
fn type_key(name: &str) -> Result<(), String> {
    let status = Command::new("wtype")
        .args(["-k", name])
        .status()
        .map_err(|error| format!("wtype could not be started: {error}"))?;
    if !status.success() {
        return Err(format!("wtype -k {name} failed with {status}"));
    }
    sleep(Duration::from_millis(150));
    Ok(())
}

/// Collect every window input until the pipe is quiet for `patience`.
fn collect(inputs: &Receiver<WindowInput>, patience: Duration) -> Vec<WindowInput> {
    let mut events = Vec::new();
    loop {
        match inputs.recv_timeout(patience) {
            Ok(input) => events.push(input),
            Err(mpsc::RecvTimeoutError::Timeout) | Err(mpsc::RecvTimeoutError::Disconnected) => {
                return events;
            }
        }
    }
}
