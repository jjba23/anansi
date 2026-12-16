// anansi-chrome -- the native WebKit session, end to end, in a window.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! A windowed WebKit session hosts its engine in the window (ADR-080), and this is what
//! proves it: the real `anansi-window` is opened with `--engine webkit`, its adapter is
//! attached and navigated through the engine-control wire, and the pixels the window
//! drew are read back off a private display.
//!
//! 1. the window opens and says `ready`;
//! 2. the engine attaches a 640 by 480 pane and loads a `data:` page with a red body;
//! 3. the load's events cross the wire (`started`, `url-changed`, `finished`,
//!    `title-changed`) -- the host's `drain_events` takes them without asking;
//! 4. a pixel inside the pane is the page's red and a pixel outside it is the page
//!    area's own dark: the native widget is in the pane and nowhere else;
//! 5. `text` reaches the page's field -- focus it, type, read the value back -- which is
//!    the input path ADR-045 keeps crossing the window and the host;
//! 6. `take_frame` answers `None`: no snapshot, no page surface, no pixels in a file;
//! 7. the pane shrinks and the widget follows it: the old area outside the new rectangle
//!    is the page area's dark again.
//!
//! # Why this has its own `main` (`harness = false`)
//!
//! The window program is another process and it needs a display.  The parent starts a
//! private Xvfb (no window manager, so the window is the root's top-left corner) and
//! re-runs this binary with `DISPLAY` in the child's environment; `std::env::set_var` is
//! unsafe in edition 2024 and this tree does not mutate a running process's environment.
//!
//! # Skipping, never passing silently
//!
//! A machine with no `Xvfb` (and no `ANANSI_XVFB` naming one) or no ImageMagick cannot
//! read a pixel, so it prints a named skip and exits successfully.  A window that does not
//! open, a load that never finishes or a pane that is not the colour its page said is a
//! failure: that is the code, not the machine.

use std::env;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Output, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::{ChromeState, ChromeWindow, HostedEngine, Pane, WindowState};
use anansi_view::{Engine, LoadState, Rect, Scale, Size, ViewEvent, ViewId};

/// The variable that tells a re-run of this binary that it is the window's host.
const CHILD_MARKER: &str = "ANANSI_NATIVE_ENGINE_TEST_CHILD";

/// The view this test attaches, loads and types into.
const VIEW: ViewId = ViewId::new(1);

/// The pane the page is first placed in.
const PANE: Rect = Rect::new(0, 0, Size::new(640, 480));

/// The pane after the resize: narrower and shorter, so a pixel can be inside one and
/// outside the other.
const SMALLER: Rect = Rect::new(0, 0, Size::new(320, 200));

/// The page the engine loads: a red body and one field, no network.
const PAGE: &str = "data:text/html,<title>native</title>\
<body style='margin:0;background:%23ff0000'>\
<h1 style='color:white'>anansi</h1><input id=f></body>";

/// How long the child waits for one thing before failing.
const PATIENCE: Duration = Duration::from_secs(30);

fn main() -> ExitCode {
    if env::var_os(CHILD_MARKER).is_some() {
        return match child() {
            Ok(()) => ExitCode::SUCCESS,
            Err(reason) => {
                eprintln!("native engine test: {reason}");
                ExitCode::FAILURE
            }
        };
    }
    match parent() {
        Ok(()) => ExitCode::SUCCESS,
        Err(reason) => {
            eprintln!("native engine test: {reason}");
            ExitCode::FAILURE
        }
    }
}

/// Run this same binary on a private display, with the child's marker set.
fn parent() -> Result<(), String> {
    let Some(xvfb) = xvfb_program() else {
        println!(
            "native engine test skipped: `Xvfb` is not on PATH (set ANANSI_XVFB to an Xvfb \
             binary), so this check cannot own a display to open a window in"
        );
        return Ok(());
    };
    if !tools_available() {
        println!(
            "native engine test skipped: ImageMagick's `import` and `convert` are not on \
             PATH, so the window's pixels cannot be read"
        );
        return Ok(());
    }
    stage_window_program()?;
    let display = format!(":{}", free_display()?);
    let server = Command::new(&xvfb)
        .args(["-screen", "0", "1400x1000x24"])
        .arg(&display)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| format!("Xvfb could not be started: {error}"))?;
    let program = env::current_exe().map_err(|error| format!("this binary is unknown: {error}"))?;
    let output = Command::new(&program)
        .env("DISPLAY", &display)
        .env_remove("WAYLAND_DISPLAY")
        .env(CHILD_MARKER, "1")
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("the child could not be started: {error}"))?;
    let _ = Command::new("kill").arg(server.id().to_string()).status();
    let mut server = server;
    let _ = server.kill();
    let _ = server.wait();
    let stderr = String::from_utf8_lossy(&output.stderr).into_owned();
    if !output.status.success() {
        return Err(format!(
            "the windowed native engine session failed ({}):\n{stderr}",
            output.status
        ));
    }
    println!("native engine test: the window hosted the WebKit page in its pane and drew it");
    Ok(())
}

/// The child: open the window with the hosted engine and drive it.
fn child() -> Result<(), String> {
    let root = TempRoot::create()?;
    let (closed, closed_rx) = std::sync::mpsc::channel();
    let window = ChromeWindow::open(
        root.path(),
        Some(HostedEngine::webkit(
            anansi_engine_webkit::capabilities::engine_capabilities(),
        )),
        move || {
            let _ = closed.send(());
        },
        |_input| {},
    )
    .map_err(|error| format!("the window did not open: {error}"))?;
    if closed_rx.try_recv().is_ok() {
        return Err("the window reported itself closed on open".to_owned());
    }
    let mut engine = window
        .engine()
        .ok_or_else(|| "the window did not host an engine it was asked to host".to_owned())?;
    if !engine
        .capabilities()
        .supports(anansi_view::EngineCapability::Navigate)
    {
        return Err("the hosted engine does not declare that it can navigate".to_owned());
    }

    // The state the host sends: the chrome and the one pane, focused.
    let state = |rect: Rect| {
        WindowState::new(
            ChromeState::mode_line("about:native", "native", LoadState::Finished),
            vec![Pane::new(VIEW, rect, true)],
        )
    };

    engine
        .attach(VIEW, PANE, Scale::ONE)
        .map_err(|error| format!("the engine refused to attach: {error}"))?;
    window.show(state(PANE));
    sleep(Duration::from_millis(200));
    engine
        .navigate(VIEW, PAGE)
        .map_err(|error| format!("the engine refused to navigate: {error}"))?;

    // The load's events, and the page's title, without one call to the host's tick.
    let deadline = Instant::now() + PATIENCE;
    let mut events: Vec<ViewEvent> = Vec::new();
    while Instant::now() < deadline {
        engine.drain_events(&mut events);
        let finished = events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished,
                    ..
                }
            )
        });
        let titled = events.iter().any(
            |event| matches!(event, ViewEvent::TitleChanged { title, .. } if title == "native"),
        );
        if finished && titled {
            break;
        }
        sleep(Duration::from_millis(50));
    }
    if !events.iter().any(|event| {
        matches!(
            event,
            ViewEvent::LoadChanged {
                state: LoadState::Finished,
                ..
            }
        )
    }) {
        return Err(format!(
            "the page never reported a finished load; the events were {events:?}"
        ));
    }
    if !events
        .iter()
        .any(|event| matches!(event, ViewEvent::TitleChanged { title, .. } if title == "native"))
    {
        return Err(format!("the page's title never arrived: {events:?}"));
    }

    // The pane's pixels: the page's red where the pane is, the page area's own dark
    // where it is not.
    let screen = Screen::new(&root);
    let inside = screen.wait_for(100, 100, true)?;
    if !inside.is_page_red() {
        return Err(format!(
            "the page's red did not reach the pane: the pixel at (100, 100) is {inside:?}"
        ));
    }
    let outside = screen.wait_for(1000, 700, false)?;
    if outside.is_page_red() {
        return Err(format!(
            "the page painted outside its pane: the pixel at (1000, 700) is {outside:?}"
        ));
    }

    // Input: the adapter's own path, which ADR-045 keeps crossing the window and the host.
    engine
        .evaluate(VIEW, "document.getElementById('f').focus(); 'focused'")
        .map_err(|error| format!("the engine refused to focus the field: {error}"))?;
    engine
        .text(VIEW, "hello")
        .map_err(|error| format!("the engine refused the text: {error}"))?;
    let value = engine
        .evaluate(VIEW, "document.getElementById('f').value")
        .map_err(|error| format!("the engine refused the question: {error}"))?;
    if value != "hello" {
        return Err(format!(
            "typed text did not reach the page's field: it holds {value:?}"
        ));
    }

    // No frame crosses: the widget paints itself.
    if engine
        .take_frame(VIEW)
        .map_err(|error| format!("take_frame refused: {error}"))?
        .is_some()
    {
        return Err("a pane-hosted view produced a frame to carry".to_owned());
    }

    // The pane shrinks; the widget follows it, so what used to be page is the page
    // area's dark again.
    engine
        .set_view_rect(VIEW, SMALLER, Scale::ONE)
        .map_err(|error| format!("the engine refused the new rectangle: {error}"))?;
    window.show(state(SMALLER));
    let still_inside = screen.wait_for(100, 100, true)?;
    if !still_inside.is_page_red() {
        return Err(format!(
            "the page left its smaller pane: the pixel at (100, 100) is {still_inside:?}"
        ));
    }
    let now_outside = screen.wait_for(500, 400, false)?;
    if now_outside.is_page_red() {
        return Err(format!(
            "the widget did not follow the smaller pane: the pixel at (500, 400) is \
             {now_outside:?}"
        ));
    }

    engine
        .destroy(VIEW)
        .map_err(|error| format!("the engine refused to destroy the view: {error}"))?;
    root.keep();
    Ok(())
}

/// One pixel, as the window drew it.
#[derive(Clone, Copy, Debug)]
struct Pixel {
    /// The red channel.
    red: u8,
    /// The green channel.
    green: u8,
    /// The blue channel.
    blue: u8,
}

impl Pixel {
    /// Whether this is the test page's red, with room for the toolkit's own shading.
    fn is_page_red(self) -> bool {
        self.red > 180 && self.green < 80 && self.blue < 80
    }
}

/// The one screenshot this run reads, and the crops it takes from it.
struct Screen {
    /// Where the capture is written.
    shot: PathBuf,
}

impl Screen {
    /// A capture helper whose only file lives in `root`.
    fn new(root: &TempRoot) -> Self {
        Self {
            shot: root.path().join("screen.png"),
        }
    }

    /// The pixel at `(x, y)` once it is the colour the test expects, or the last one
    /// read when the patience runs out.
    ///
    /// A page is painted on the toolkit's frame clock, so a frame that was loaded is not
    /// always a frame that is on screen yet: polling is what tells the two apart without
    /// guessing a sleep.
    fn wait_for(&self, x: u32, y: u32, red: bool) -> Result<Pixel, String> {
        let deadline = Instant::now() + PATIENCE;
        loop {
            let pixel = self.pixel(x, y)?;
            if pixel.is_page_red() == red || Instant::now() >= deadline {
                return Ok(pixel);
            }
            sleep(Duration::from_millis(100));
        }
    }

    /// The pixel at `(x, y)` of the private display's root window.
    ///
    /// There is no window manager on the private display and the window is its only
    /// client, so the root's top-left corner is the window's.
    fn pixel(&self, x: u32, y: u32) -> Result<Pixel, String> {
        let status = Command::new("import")
            .args(["-window", "root", "-silent"])
            .arg(&self.shot)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map_err(|error| format!("the screen could not be captured: {error}"))?;
        if !status.success() {
            return Err(format!(
                "the screen could not be captured: import ended {status}"
            ));
        }
        let output: Output = Command::new("convert")
            .arg(&self.shot)
            .args([
                "-crop",
                &format!("1x1+{x}+{y}"),
                "+repage",
                "-format",
                "%[fx:int(255*r)],%[fx:int(255*g)],%[fx:int(255*b)]",
                "info:",
            ])
            .output()
            .map_err(|error| format!("the pixel could not be read: {error}"))?;
        if !output.status.success() {
            return Err(format!(
                "the pixel could not be read: convert ended {}: {}",
                output.status,
                String::from_utf8_lossy(&output.stderr).trim()
            ));
        }
        let text = String::from_utf8_lossy(&output.stdout);
        let mut parts = text.trim().split(',');
        let mut channel = || {
            parts
                .next()
                .and_then(|part| part.parse::<u8>().ok())
                .ok_or_else(|| format!("the pixel's answer was not three channels: {text:?}"))
        };
        Ok(Pixel {
            red: channel()?,
            green: channel()?,
            blue: channel()?,
        })
    }
}

/// A temporary directory this run owns, removed unless [`TempRoot::keep`] says otherwise.
struct TempRoot {
    /// The directory, named for this process.
    path: PathBuf,
}

impl TempRoot {
    /// A fresh directory under the system temporary directory.
    fn create() -> Result<Self, String> {
        let path = env::temp_dir().join(format!("anansi-native-engine-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path)
            .map_err(|error| format!("{} could not be created: {error}", path.display()))?;
        Ok(Self { path })
    }

    /// The directory's path.
    fn path(&self) -> &Path {
        &self.path
    }

    /// Leave the directory behind, for a person reading a failure.
    fn keep(self) {
        std::mem::forget(self);
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

/// Put the window program beside this test's binary, where `ChromeWindow` looks.
///
/// The library finds the program as a sibling of the running executable, and under Cargo
/// that executable is this test's binary in `target/debug/deps` while the bin target is
/// one directory up: a hard link is the smallest way to make the two paths agree without
/// teaching the library about Cargo's layout (the same step `tests/windowed.rs` makes).
fn stage_window_program() -> Result<PathBuf, String> {
    let beside = env::current_exe()
        .map_err(|error| format!("this binary cannot find itself: {error}"))?
        .with_file_name("anansi-window");
    let _ = std::fs::remove_file(&beside);
    let program = env!("CARGO_BIN_EXE_anansi-window");
    if let Err(link) = std::fs::hard_link(program, &beside) {
        std::fs::copy(program, &beside).map_err(|copy| {
            format!(
                "the window program could not be placed beside this test ({}): a link \
                 failed with {link}, and a copy failed with {copy}",
                beside.display()
            )
        })?;
    }
    Ok(beside)
}

/// The Xvfb binary to run, or `None` when this machine has none.
fn xvfb_program() -> Option<PathBuf> {
    if let Some(named) = env::var_os("ANANSI_XVFB") {
        let named = PathBuf::from(named);
        if named.is_file() {
            return Some(named);
        }
    }
    let path = env::var_os("PATH")?;
    env::split_paths(&path)
        .map(|directory| directory.join("Xvfb"))
        .find(|candidate| candidate.is_file())
}

/// Whether ImageMagick's `import` and `convert` are on the path.
fn tools_available() -> bool {
    ["import", "convert"].iter().all(|program| {
        env::var_os("PATH").is_some_and(|path| {
            env::split_paths(&path).any(|directory| directory.join(program).is_file())
        })
    })
}

/// A display number nothing is listening on yet.
fn free_display() -> Result<u32, String> {
    for number in 90..120 {
        if !Path::new(&format!("/tmp/.X{number}-lock")).exists() {
            return Ok(number);
        }
    }
    Err("no free X display number between :90 and :119".to_owned())
}
