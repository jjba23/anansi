// navigisto-chrome -- the resize race, end to end, with a window.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The page surface and the window's texturing both prove the resize race without a
//! display: a state names one frame, the page holds a newer one, and the reader skips
//! it.  Neither of them proves the *window* does that -- that the state crosses the
//! pipe, the window reads the page at the moment a resize published over it, and the
//! pane keeps the picture it had instead of drawing another frame's rows.
//!
//! This binary is that proof.  It opens the real `navigisto-window` program through the
//! host's own [`ChromeWindow`] handle, writes real page files into the surface the host
//! created, and sends real state lines over the pipe.  Then it reads the window's
//! pixels off the display and asserts what a person would see:
//!
//! 1. frame 1 (200 by 100, red) is imported and drawn in a 200 by 100 pane;
//! 2. the host paints frame 2 (400 by 50, blue) and then frame 3 (400 by 50, green)
//!    over it.  The two have the same byte count, so only the header can tell them
//!    apart;
//! 3. the host shows the state that names frame 2, while the page already holds frame
//!    3.  The window's read must skip it and the pane must keep frame 1's red picture,
//!    scaled into the new 400 by 50 rectangle -- green would be the other picture's
//!    rows, which is the bug ADR-046 closes;
//! 4. the state that names frame 3 then arrives and the pane draws green.
//!
//! # Why this has its own `main` (`harness = false`)
//!
//! The test needs a display and a real window process, not a thread under libtest.
//! The parent starts a private Xvfb so the result does not depend on the developer's
//! desktop or on what else is on it: with no window manager the window is the only
//! thing on that screen and its top-left corner is the root's.  It then re-runs this
//! same binary with `DISPLAY` in the child's environment -- edition 2024 makes
//! `std::env::set_var` unsafe, and this tree does not mutate a running process's
//! environment (see `platform-linux/tests/paths.rs`) -- and the child is the one that
//! opens the window.  `Command::env` is safe, exact and invisible to everything else
//! running here.
//!
//! # Skipping, never passing silently
//!
//! A machine with no `Xvfb` or no ImageMagick cannot run this proof, and this run says
//! so by name and exits successfully, as README.org Section 9 asks.  A display that
//! starts but a window that does not is a failure: that is the code, not the machine.
//! The parent also keeps the child's stderr and fails on the window's own
//! `navigisto: ...` error line: a page read that *errors* instead of skipping keeps the
//! old picture too, so the pixels alone could not tell that regression from the skip
//! this test is about.  The child says nothing on success; the parent prints the verdict
//! only after that check, so a passing line never precedes a failure.

use std::env;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Output, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

use navigisto_chrome::window::WINDOW_TITLE;
use navigisto_chrome::{ChromeState, ChromeWindow, PageFrame, Pane, WindowState};
use navigisto_view::{FrameSerial, LoadState, Rect, Size, ViewId};

/// The variable that tells a re-run of this binary that it is the window's host.
const CHILD_MARKER: &str = "NAVIGISTO_WINDOWED_TEST_CHILD";

/// The argument that matches [`CHILD_MARKER`], so a person reading `ps` sees why.
const CHILD_ARGUMENT: &str = "--windowed-child";

/// The only view this test paints.
const VIEW: ViewId = ViewId::new(1);

/// Frame 1: the picture the pane has before the resize.
const FIRST: PageFrame = PageFrame::new(FrameSerial::new(1), Size::new(200, 100));

/// Frame 2: the frame the state after the resize names.
const SECOND: PageFrame = PageFrame::new(FrameSerial::new(2), Size::new(400, 50));

/// Frame 3: the frame the resize published over frame 2, at the same byte count.
const THIRD: PageFrame = PageFrame::new(FrameSerial::new(3), Size::new(400, 50));

/// The pane before the resize.
const FIRST_RECT: Rect = Rect::new(0, 0, Size::new(200, 100));

/// The pane after it.
const RESIZED_RECT: Rect = Rect::new(0, 0, Size::new(400, 50));

/// How long a state may take to become a picture.
///
/// A state is read every sixteen milliseconds and a frame is four megabytes at the
/// size a real page is; this is generous for a loaded machine and still bounded.
const PATIENCE: Duration = Duration::from_secs(10);

/// How long the private display may take to answer.
const DISPLAY_PATIENCE: Duration = Duration::from_secs(10);

/// How long one external tool may take before the test calls it wedged.
///
/// A test that waits forever is worse than one that fails: an X server or an
/// ImageMagick that accepts a request and never answers would otherwise hang the
/// suite instead of naming what happened.
const TOOL_PATIENCE: Duration = Duration::from_secs(5);

/// The first display number the parent tries for its own X server.
const FIRST_DISPLAY: u32 = 90;

/// The last one it tries.
const LAST_DISPLAY: u32 = 130;

fn main() -> ExitCode {
    if env::var_os(CHILD_MARKER).is_some() {
        return child();
    }
    parent()
}

/// Start a private display and run the proof in a child that can see it.
fn parent() -> ExitCode {
    if !screenshot_tools_are_present() {
        println!(
            "windowed resize race skipped: ImageMagick's `import` and `convert` are \
             not on PATH, so the window's pixels cannot be read"
        );
        return ExitCode::SUCCESS;
    }
    let display = match Display::start() {
        Ok(Some(display)) => display,
        Ok(None) => {
            println!(
                "windowed resize race skipped: `Xvfb` is not on PATH and this test \
                 owns its display so the window's position is known"
            );
            return ExitCode::SUCCESS;
        }
        Err(problem) => {
            eprintln!("windowed resize race: {problem}");
            return ExitCode::FAILURE;
        }
    };
    // The path is found before anything is staged: a failure here must not leave the
    // hard link behind.
    let current = match env::current_exe() {
        Ok(current) => current,
        Err(error) => {
            eprintln!("windowed resize race: this binary cannot find itself: {error}");
            return ExitCode::FAILURE;
        }
    };
    let staged = match stage_window_program() {
        Ok(staged) => staged,
        Err(problem) => {
            eprintln!("windowed resize race: {problem}");
            return ExitCode::FAILURE;
        }
    };
    let child = Command::new(current)
        .arg(CHILD_ARGUMENT)
        .env(CHILD_MARKER, "1")
        .env("DISPLAY", display.name())
        .env("GDK_BACKEND", "x11")
        .env("WAYLAND_DISPLAY", "")
        .stdout(Stdio::inherit())
        .stderr(Stdio::piped())
        .spawn();
    let output = match child {
        Ok(child) => child.wait_with_output(),
        Err(error) => {
            let _ = fs::remove_file(&staged);
            eprintln!("windowed resize race: the window's host could not be started: {error}");
            return ExitCode::FAILURE;
        }
    };
    let _ = fs::remove_file(&staged);
    let output = match output {
        Ok(output) => output,
        Err(error) => {
            eprintln!("windowed resize race: the window's host could not be waited for: {error}");
            return ExitCode::FAILURE;
        }
    };
    let complaints = String::from_utf8_lossy(&output.stderr);
    // The child's own stderr is the only place anything it was told goes: print it, and
    // fail on the window's complaints even when the pixels looked right.
    eprint!("{complaints}");
    let prefix = format!("{WINDOW_TITLE}: ");
    let reported: Vec<&str> = complaints
        .lines()
        .filter(|line| line.starts_with(&prefix))
        .collect();
    if !reported.is_empty() {
        eprintln!(
            "windowed resize race: the window reported a failure:\n{}",
            reported.join("\n")
        );
        return ExitCode::FAILURE;
    }
    if output.status.success() {
        println!("windowed resize race: ok");
        ExitCode::SUCCESS
    } else {
        eprintln!(
            "windowed resize race: the window's host ended {}",
            output.status
        );
        ExitCode::FAILURE
    }
}

/// The window's host: open the real window, force the race, read the pixels.
///
/// It says nothing on success: the parent prints the verdict only after it has also
/// read the window's stderr, so there is never an `ok` line before a failure.
fn child() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(problem) => {
            eprintln!("windowed resize race: {problem}");
            ExitCode::FAILURE
        }
    }
}

/// The proof itself, in the process that has the display and owns the window handle.
fn run() -> Result<(), String> {
    let root = TempRoot::create()?;
    // The host's handle starts the real `navigisto-window` beside this binary, waits
    // for its `ready`, and gives the pages and the state pipe the host actually uses.
    let window = ChromeWindow::open(root.path(), || {}, |_| {})
        .map_err(|error| format!("the window did not open: {error}"))?;
    let pages = window.pages();
    let screen = Screen::new(root.path());

    // 1. A pane with a picture: frame 1, solid red, in its own 200 by 100 rectangle.
    pages
        .store(VIEW.get(), FIRST, &solid(255, 0, 0, 200, 100))
        .map_err(|error| format!("the first page could not be written: {error}"))?;
    window.show(state(FIRST, FIRST_RECT));
    let first = wait_for(&screen, 100, 50, "frame 1's red", Pixel::is_red)?;
    // The sample the race will read is outside this pane until the resize: if it is
    // not, the test would be looking at the old picture in both states and prove
    // nothing.
    let outside = screen.pixel(300, 25)?;
    if !outside.is_background() {
        return Err(format!(
            "(300, 25) was already painted before the resize: {outside:?} (frame 1 is {first:?})"
        ));
    }

    // 2. The host paints the frame state 2 names, then the resize paints frame 3 over
    //    the page.  Both are 400 by 50, so the pixels alone cannot tell them apart.
    pages
        .store(VIEW.get(), SECOND, &solid(0, 0, 255, 400, 50))
        .map_err(|error| format!("the second page could not be written: {error}"))?;
    pages
        .store(VIEW.get(), THIRD, &solid(0, 255, 0, 400, 50))
        .map_err(|error| format!("the third page could not be written: {error}"))?;

    // 3. State 2 is handed to the window after the page already holds frame 3: this
    //    is the race, made deterministic.  The window cannot tell a state delivered
    //    late from one composed before the resize, and a real host's show is
    //    asynchronous, so this is the ordering a resize produces when the window's
    //    reader is busy for a tick.  A serial-blind reader imports green here.
    window.show(state(SECOND, RESIZED_RECT));
    let kept = wait_for(&screen, 300, 25, "a picture in the resized pane", |pixel| {
        !pixel.is_background()
    })?;
    if !kept.is_red() {
        return Err(format!(
            "the resized pane drew {kept:?}; it should have kept frame 1's red \
             picture and not imported frame 3, which the page held"
        ));
    }
    let centre = screen.pixel(100, 25)?;
    if !centre.is_red() {
        return Err(format!(
            "the resized pane's old centre is {centre:?}, not frame 1's red"
        ));
    }

    // 4. The state that names frame 3 imports it: the pane turns green.
    window.show(state(THIRD, RESIZED_RECT));
    let arrived = wait_for(&screen, 300, 25, "frame 3's green", Pixel::is_green)?;
    if !arrived.is_green() {
        return Err(format!("frame 3 did not arrive: {arrived:?}"));
    }

    Ok(())
}

/// A window state with one focused pane showing `frame` at `rect`.
fn state(frame: PageFrame, rect: Rect) -> WindowState {
    WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the resize race",
            LoadState::Finished,
        ),
        vec![Pane::new(VIEW, rect, true).showing(Some(frame))],
    )
}

/// A solid rectangle in the page's premultiplied BGRA layout.
fn solid(red: u8, green: u8, blue: u8, width: u32, height: u32) -> Vec<u8> {
    [blue, green, red, 255].repeat(width as usize * height as usize)
}

/// One pixel as the display shows it after GTK's drawing.
#[derive(Clone, Copy, Debug)]
struct Pixel {
    red: u8,
    green: u8,
    blue: u8,
}

impl Pixel {
    /// The page area's own dark background (0.063, 0.067, 0.078), with room for the
    /// display's rounding: what a sample outside every pane is.
    fn is_background(self) -> bool {
        self.red < 40 && self.green < 40 && self.blue < 40
    }

    /// Frame 1's red, allowing for the display's rounding and for cairo's scaling at
    /// the picture's edges.  The samples here are interior pixels, so the bands are
    /// only about not failing on a colour-managed display.
    fn is_red(self) -> bool {
        self.red > 180 && self.green < 80 && self.blue < 80
    }

    /// Frame 3's green, under the same allowance.
    fn is_green(self) -> bool {
        self.green > 180 && self.red < 80 && self.blue < 80
    }
}

/// The one screenshot file this run uses, and the display it captures.
struct Screen {
    shot: PathBuf,
}

impl Screen {
    /// A screen-capture helper whose only file lives in `root`.
    fn new(root: &Path) -> Self {
        Self {
            shot: root.join("screen.png"),
        }
    }

    /// The pixel at `(x, y)`, with the root's origin at the window's top-left corner.
    ///
    /// The window is the only client on the private display and there is no window
    /// manager, so no other window and no decoration moves it.  The capture and the
    /// crop are ImageMagick's, which is the test tool the tree already reaches for
    /// when it looks at a window.
    fn pixel(&self, x: u32, y: u32) -> Result<Pixel, String> {
        capture(None, &self.shot)?;
        let mut command = Command::new("convert");
        command.arg(&self.shot).args([
            "-crop",
            &format!("1x1+{x}+{y}"),
            "+repage",
            "-format",
            "%[fx:int(255*r)],%[fx:int(255*g)],%[fx:int(255*b)]",
            "info:",
        ]);
        let output = output_within(command, TOOL_PATIENCE)
            .map_err(|error| format!("the captured pixel could not be read: {error}"))?;
        if !output.status.success() {
            return Err(format!(
                "the captured pixel could not be read: convert ended {}: {}",
                output.status,
                String::from_utf8_lossy(&output.stderr).trim()
            ));
        }
        parse_pixel(&String::from_utf8_lossy(&output.stdout))
    }
}

/// Capture the root window of `display` (this process's when `None`) into `path`.
///
/// It is the one invocation both the parent's readiness probe and the child's pixel
/// reads use; the screen is the display's root because the private X server has no
/// window manager and this test's window is its only client.
fn capture(display: Option<&str>, path: &Path) -> Result<(), String> {
    let mut command = Command::new("import");
    command
        .args(["-window", "root", "-silent"])
        .arg(path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    if let Some(display) = display {
        command.env("DISPLAY", display);
    }
    let status = status_within(command, TOOL_PATIENCE)
        .map_err(|error| format!("the screen could not be captured: {error}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!(
            "the screen could not be captured: import ended {status}"
        ))
    }
}

/// Run a command that only has to answer an exit status, within `patience`.
fn status_within(
    mut command: Command,
    patience: Duration,
) -> Result<std::process::ExitStatus, String> {
    let program = command.get_program().to_string_lossy().into_owned();
    command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut child = command
        .spawn()
        .map_err(|error| format!("`{program}` could not be started: {error}"))?;
    let deadline = Instant::now() + patience;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return Ok(status),
            Ok(None) if Instant::now() < deadline => sleep(Duration::from_millis(10)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("`{program}` did not answer within {patience:?}"));
            }
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("`{program}` could not be waited for: {error}"));
            }
        }
    }
}

/// Run a command whose output is small and wanted, within `patience`.
fn output_within(mut command: Command, patience: Duration) -> Result<Output, String> {
    let program = command.get_program().to_string_lossy().into_owned();
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command
        .spawn()
        .map_err(|error| format!("`{program}` could not be started: {error}"))?;
    let deadline = Instant::now() + patience;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let mut stdout = Vec::new();
                let mut stderr = Vec::new();
                if let Some(mut pipe) = child.stdout.take() {
                    pipe.read_to_end(&mut stdout).map_err(|error| {
                        format!("`{program}`'s output could not be read: {error}")
                    })?;
                }
                if let Some(mut pipe) = child.stderr.take() {
                    pipe.read_to_end(&mut stderr).map_err(|error| {
                        format!("`{program}`'s output could not be read: {error}")
                    })?;
                }
                return Ok(Output {
                    status,
                    stdout,
                    stderr,
                });
            }
            Ok(None) if Instant::now() < deadline => sleep(Duration::from_millis(10)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("`{program}` did not answer within {patience:?}"));
            }
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("`{program}` could not be waited for: {error}"));
            }
        }
    }
}

/// Parse ImageMagick's `255,0,0` for one pixel.
fn parse_pixel(text: &str) -> Result<Pixel, String> {
    let numbers: Vec<u8> = text
        .trim()
        .split(',')
        .map(|part| {
            part.trim().parse::<u8>().map_err(|error| {
                format!("the display's colour {text:?} is not three bytes: {error}")
            })
        })
        .collect::<Result<_, _>>()?;
    match numbers.as_slice() {
        [red, green, blue] => Ok(Pixel {
            red: *red,
            green: *green,
            blue: *blue,
        }),
        _ => Err(format!(
            "the display's colour {text:?} is not three bytes: {numbers:?}"
        )),
    }
}

/// Poll `(x, y)` until it is `wanted`, with the last pixel in the sentence when it is
/// not.
fn wait_for(
    screen: &Screen,
    x: u32,
    y: u32,
    wanted: &str,
    predicate: impl Fn(Pixel) -> bool,
) -> Result<Pixel, String> {
    let deadline = Instant::now() + PATIENCE;
    let mut last = None;
    while Instant::now() < deadline {
        let pixel = screen.pixel(x, y)?;
        if predicate(pixel) {
            return Ok(pixel);
        }
        last = Some(pixel);
        sleep(Duration::from_millis(25));
    }
    Err(format!(
        "({x}, {y}) never became {wanted}; the last capture was {last:?}"
    ))
}

/// A private X server, killed and waited for when the test ends.
struct Display {
    child: Child,
    name: String,
    number: u32,
}

impl Display {
    /// Start an Xvfb on the first free number, or answer `None` when there is none on
    /// this machine.
    fn start() -> Result<Option<Self>, String> {
        for number in FIRST_DISPLAY..=LAST_DISPLAY {
            let name = format!(":{number}");
            // A socket is the display the server left behind (a live one or a stale
            // one); either way this run does not own that number.
            if Path::new(&format!("/tmp/.X11-unix/X{number}")).exists() {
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
                Err(error) => {
                    return Err(format!("a private display could not be started: {error}"));
                }
            };
            let mut display = Self {
                child,
                name,
                number,
            };
            if display.answers() {
                return Ok(Some(display));
            }
        }
        Err(format!(
            "no display between :{FIRST_DISPLAY} and :{LAST_DISPLAY} could be started"
        ))
    }

    /// The display's name, as an X client spells it.
    fn name(&self) -> &str {
        &self.name
    }

    /// Whether the server answers a request yet.
    fn answers(&mut self) -> bool {
        let probe = env::temp_dir().join(format!(
            "navigisto-windowed-probe-{}.png",
            std::process::id()
        ));
        let deadline = Instant::now() + DISPLAY_PATIENCE;
        while Instant::now() < deadline {
            if self.child.try_wait().is_ok_and(|status| status.is_some()) {
                let _ = fs::remove_file(&probe);
                return false;
            }
            if capture(Some(&self.name), &probe).is_ok() {
                let _ = fs::remove_file(&probe);
                return true;
            }
            sleep(Duration::from_millis(50));
        }
        let _ = fs::remove_file(&probe);
        false
    }
}

impl Drop for Display {
    fn drop(&mut self) {
        // `Child::kill` is SIGKILL on Unix, which leaves the server's socket and lock
        // behind; the display number was this run's, so they go with it.  Without this
        // a few runs would exhaust the numbers the next run can try.
        let _ = self.child.kill();
        let _ = self.child.wait();
        let _ = fs::remove_file(format!("/tmp/.X11-unix/X{}", self.number));
        let _ = fs::remove_file(format!("/tmp/.X{}-lock", self.number));
    }
}

/// A directory under the temporary directory, removed when the test ends.
struct TempRoot {
    path: PathBuf,
}

impl TempRoot {
    /// Make this run's directory, removing a stale one from a crashed run.
    fn create() -> Result<Self, String> {
        let path = env::temp_dir().join(format!("navigisto-windowed-{}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path)
            .map_err(|error| format!("the test's directory could not be created: {error}"))?;
        Ok(Self { path })
    }

    /// The directory itself.
    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

/// Whether both ImageMagick programs this test reads the screen with are runnable.
fn screenshot_tools_are_present() -> bool {
    ["import", "convert"].iter().all(|program| {
        let mut command = Command::new(program);
        command.arg("-version");
        status_within(command, TOOL_PATIENCE).is_ok_and(|status| status.success())
    })
}

/// Put the window program beside this test's binary, where `ChromeWindow` looks.
///
/// The library finds the program as a sibling of the running executable.  Under Cargo
/// that executable is this test's binary in `target/debug/deps`, while the bin target
/// is one directory up; a hard link is the smallest way to make the two paths agree
/// without teaching the library about Cargo's layout.
fn stage_window_program() -> Result<PathBuf, String> {
    let beside = env::current_exe()
        .map_err(|error| format!("this binary cannot find itself: {error}"))?
        .with_file_name("navigisto-window");
    let _ = fs::remove_file(&beside);
    let program = env!("CARGO_BIN_EXE_navigisto-window");
    // A link is instant and shares the build's inode; a copy is the fallback when the
    // build directory and this test's binary are on different filesystems, which a
    // link cannot cross.
    if let Err(link) = fs::hard_link(program, &beside) {
        fs::copy(program, &beside).map_err(|copy| {
            format!(
                "the window program could not be placed beside this test ({}): a link \
                 failed with {link}, and a copy failed with {copy}",
                beside.display()
            )
        })?;
    }
    Ok(beside)
}
