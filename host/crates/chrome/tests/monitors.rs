// anansi-chrome -- the window reports its display: monitors and the surface's scale.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The window reports the display it is on, at a real scale (M7-04, ADR-083).
//!
//! `tests/windowed.rs` checks the scale-one report and the input-method path on a
//! private Xvfb.  This test is the scaled half: the child runs with `GDK_SCALE=2`, so
//! GDK's surface and monitor both report two device pixels per logical point, and the
//! window's `display` line must say so.  The host then attaches every view at that
//! scale, which is what makes an engine render at device pixels rather than a stretched
//! bitmap.
//!
//! A machine with no `Xvfb` prints a named skip and passes; `maak ci` needs no display.

use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::{Child, Command, ExitCode, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::{ChromeWindow, WindowInput};

/// The variable that tells a re-run of this binary that it is the test's child.
const CHILD_MARKER: &str = "ANANSI_MONITORS_TEST_CHILD";

/// How long the parent waits for its X server or the window to answer.
const PATIENCE: Duration = Duration::from_secs(15);

fn main() -> ExitCode {
    if env::var_os(CHILD_MARKER).is_some() {
        return match child() {
            Ok(()) => ExitCode::SUCCESS,
            Err(reason) => {
                eprintln!("monitors: {reason}");
                ExitCode::FAILURE
            }
        };
    }
    match parent() {
        Ok(()) => ExitCode::SUCCESS,
        Err(reason) => {
            eprintln!("monitors: {reason}");
            ExitCode::FAILURE
        }
    }
}

/// Start a private X server with `GDK_SCALE=2` and run the child on it.
fn parent() -> Result<(), String> {
    let Some(display) = start_xvfb()? else {
        println!(
            "monitors skipped: `Xvfb` is not on PATH, so this test cannot own a display to open a window in"
        );
        return Ok(());
    };
    stage_window_program()?;
    let current = env::current_exe().map_err(|error| format!("unknown binary: {error}"))?;
    let output = Command::new(current)
        .env(CHILD_MARKER, "1")
        .env("DISPLAY", &display.name)
        .env("GDK_BACKEND", "x11")
        .env("GDK_SCALE", "2")
        .env_remove("WAYLAND_DISPLAY")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .map_err(|error| format!("the child could not be started: {error}"))?;
    let _ = Command::new("kill")
        .arg(display.child.id().to_string())
        .status();
    let mut display = display;
    let _ = display.child.kill();
    let _ = display.child.wait();
    let stderr = String::from_utf8_lossy(&output.stderr);
    if !output.status.success() {
        return Err(format!(
            "the scaled display session failed ({}):\n{stderr}",
            output.status
        ));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    if !stdout.trim().is_empty() {
        print!("{stdout}");
    }
    println!("monitors: a 2x display reported its scale and its monitor layout");
    Ok(())
}

/// The child: open the window and require the display line to name scale two.
fn child() -> Result<(), String> {
    let root = env::temp_dir().join(format!("anansi-monitors-test-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    fs::create_dir_all(&root).map_err(|error| format!("temp dir: {error}"))?;
    let (sender, inputs) = mpsc::channel();
    let window = ChromeWindow::open(
        &root,
        None,
        || {},
        move |input| {
            let _ = sender.send(input);
        },
    )
    .map_err(|error| format!("the window did not open: {error}"))?;
    let info = initial_display(&inputs)?;
    let _ = window;
    let _ = fs::remove_dir_all(&root);
    if (info.effective_scale() - 2.0).abs() > 0.01 {
        return Err(format!(
            "the window drew at scale {} under GDK_SCALE=2, expected 2.0",
            info.effective_scale()
        ));
    }
    let monitor = info
        .primary()
        .ok_or_else(|| "the window reported no monitor".to_owned())?;
    if (monitor.effective_scale() - 2.0).abs() > 0.01 {
        return Err(format!(
            "the monitor reported scale {}, expected 2.0",
            monitor.effective_scale()
        ));
    }
    if monitor.width <= 0 || monitor.height <= 0 || monitor.connector.is_empty() {
        return Err(format!("the monitor is not a display: {monitor:?}"));
    }
    Ok(())
}

/// Read the display the window reports right after `ready`.
fn initial_display(inputs: &Receiver<WindowInput>) -> Result<anansi_chrome::DisplayInfo, String> {
    let deadline = Instant::now() + PATIENCE;
    loop {
        match inputs.recv_timeout(Duration::from_millis(100)) {
            Ok(WindowInput::Display(info)) => return Ok(info),
            Ok(_) => {}
            Err(mpsc::RecvTimeoutError::Timeout) if Instant::now() < deadline => {}
            Err(_) => {
                return Err("the window never reported the display it is on".to_owned());
            }
        }
    }
}

/// A private X server: the first free display number between :90 and :130.
struct XServer {
    child: Child,
    name: String,
}

fn start_xvfb() -> Result<Option<XServer>, String> {
    for number in 90..=130 {
        let name = format!(":{number}");
        if PathBuf::from(format!("/tmp/.X11-unix/X{number}")).exists() {
            continue;
        }
        let child = match Command::new("Xvfb")
            .arg(&name)
            .args(["-screen", "0", "1400x1000x24", "-nolisten", "tcp"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            Ok(child) => child,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(format!("Xvfb could not be started: {error}")),
        };
        let server = XServer { child, name };
        let deadline = Instant::now() + PATIENCE;
        while Instant::now() < deadline {
            if PathBuf::from(format!("/tmp/.X11-unix/X{number}")).exists() {
                return Ok(Some(server));
            }
            sleep(Duration::from_millis(50));
        }
        // The server never came up: try the next number.
    }
    Err("no Xvfb display between :90 and :130 could be started".to_owned())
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
