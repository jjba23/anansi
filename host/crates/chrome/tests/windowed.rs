// anansi-chrome -- the resize race, end to end, with a window.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The page surface and the window's texturing both prove the resize race without a
//! display: a state names one frame, the page holds a newer one, and the reader skips
//! it.  Neither of them proves the *window* does that -- that the state crosses the
//! pipe, the window reads the page at the moment a resize published over it, and the
//! pane keeps the picture it had instead of drawing another frame's rows.  The input
//! controllers have the same gap: their helpers are unit-tested, but no test drives the
//! real GTK event path they are connected to.
//!
//! This binary is both proofs.  It opens the real `anansi-window` program through the
//! host's own [`ChromeWindow`] handle, writes real page files into the surface the host
//! created, and sends real state lines over the pipe.  It reads the window's pixels off
//! the display and asserts what a person would see:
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
//! Then it shows two panes and drives the window's controllers with XTest events on the
//! private display: a pointer enters the left pane, Ctrl+Shift-click presses there, the
//! pointer moves into the right pane and releases (the release must stay with the left
//! pane and be clamped into it), a plain click lands in the right pane, and Ctrl+wheel
//! over it reaches that pane.  Then the two rectangles swap under the stationary
//! pointer: a wheel-up must follow the pane now under it, not the view it last entered
//! or the one with the keyboard.  A final gap between narrower panes is then closed
//! under the pointer, so the wheel must remember the pointer's place while it is over
//! no pane.  A prompt is shown last: a real click on one of its rows must carry that
//! row's id, a right click must not, and clicks on its chrome and on the page
//! background must report an outside choice.  Every event is read from the host's own
//! `on_input` callback, so the assertion is about the lines the window actually wrote.
//!
//! The which-key panel is shown after that: a real C-x and t go through the window's
//! keyboard controller, the panel's pixels appear at the pane's bottom-left and change
//! with the prefix, the window's size does not move, and a click on the panel reaches
//! the page instead of being swallowed by the label.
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
//! A machine with no `Xvfb` or ImageMagick cannot run either half; a machine without
//! XTest still runs the resize proof and is told that only the input half is skipped.
//! `ANANSI_XVFB` names an Xvfb that is not on `PATH`, as the film task already does.
//! Each skip says so by name and exits successfully, as README.md the testing and CI chapter asks.  A display
//! that starts but a window that does not is a failure: that is the code, not the
//! machine.  The parent also keeps the child's stderr and fails on the window's own
//! `anansi: ...` error line: a page read that *errors* instead of skipping keeps the
//! old picture too, so the pixels alone could not tell that regression from the skip
//! this test is about.  The child says nothing on success; the parent prints the verdict
//! only after that check, so a passing line never precedes a failure.

use std::env;
use std::ffi::{CString, c_char, c_int, c_uchar, c_uint, c_ulong, c_void};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Output, Stdio};
use std::ptr;
use std::sync::mpsc::{self, Receiver};
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::window::WINDOW_TITLE;
use anansi_chrome::{
    ChromeState, ChromeWindow, Faces, KeyClaims, PageEvent, PageFrame, PageInput, Pane, Prompt,
    PromptAnchor, PromptRow, WhichKey, WhichKeyRow, WindowInput, WindowState,
};
use anansi_view::{
    FrameSerial, ImeEvent, KeyState, LoadState, Modifiers, Point, PointerAction, PointerButton,
    Rect, Size, ViewId,
};
use libloading::Library;
use serde_json::json;

/// The variable that tells a re-run of this binary that it is the window's host.
const CHILD_MARKER: &str = "ANANSI_WINDOWED_TEST_CHILD";

/// The argument that matches [`CHILD_MARKER`], so a person reading `ps` sees why.
const CHILD_ARGUMENT: &str = "--windowed-child";

/// Whether the child should drive the input controllers (the parent's XTest probe).
///
/// The resize proof runs whether or not XTest is available; only the input half is
/// skipped on a machine without it.
const INPUT_MARKER: &str = "NAVISTO_WINDOWED_TEST_INPUT";

/// The only view this test paints.
const VIEW: ViewId = ViewId::new(1);

/// The second view the input proof paints beside it.
const SECOND_VIEW: ViewId = ViewId::new(2);

/// Frame 1: the picture the pane has before the resize.
const FIRST: PageFrame = PageFrame::new(FrameSerial::new(1), Size::new(200, 100));

/// Frame 2: the frame the state after the resize names.
const SECOND: PageFrame = PageFrame::new(FrameSerial::new(2), Size::new(400, 50));

/// Frame 3: the frame the resize published over frame 2, at the same byte count.
const THIRD: PageFrame = PageFrame::new(FrameSerial::new(3), Size::new(400, 50));

/// Frame 4: the right pane's picture in the input proof.
const RIGHT_FRAME: PageFrame = PageFrame::new(FrameSerial::new(4), Size::new(640, 800));

/// The pane before the resize.
const FIRST_RECT: Rect = Rect::new(0, 0, Size::new(200, 100));

/// The pane after it.
const RESIZED_RECT: Rect = Rect::new(0, 0, Size::new(400, 50));

/// The left pane in the input proof: view 1, with the keyboard.
const LEFT_RECT: Rect = Rect::new(0, 0, Size::new(640, 800));

/// The right pane: view 2, without it.
const RIGHT_RECT: Rect = Rect::new(640, 0, Size::new(640, 800));

/// The gap proof's narrower left pane.
const GAP_LEFT_RECT: Rect = Rect::new(0, 0, Size::new(580, 800));

/// The gap proof's right pane, with 40 points of background between them.
const GAP_RIGHT_RECT: Rect = Rect::new(620, 0, Size::new(660, 800));

/// How long the window may be quiet before the input lines it wrote are taken as all
/// of them.
///
/// The controller writes each line through a flushed pipe as it sees the event; the
/// quiet period is the margin for the last one still crossing it, not a deadline for
/// the X server to answer.
const INPUT_QUIET: Duration = Duration::from_millis(300);

/// The longest the input proof will read a window that never stops writing.
const INPUT_PATIENCE: Duration = Duration::from_secs(5);

/// How long the toolkit is given to react to one XTest event before the next one.
///
/// The events are delivered by the private X server, so this is a scheduling bound and
/// not a frame budget; 120 ms is long enough for a loaded machine and still keeps the
/// whole input proof under two seconds.
const INPUT_SETTLE: Duration = Duration::from_millis(120);

/// The keysyms for the two modifiers the modifier-click proof holds.
const XK_CONTROL_L: c_ulong = 0xffe3;
const XK_SHIFT_L: c_ulong = 0xffe1;

/// The keysyms the which-key proof presses after Control.
const XK_X: c_ulong = 0x78;
const XK_T: c_ulong = 0x74;

/// The private display's size: the window is 1280 by 800, so this is outside it.
const OUTSIDE_X: c_int = 1350;
const OUTSIDE_Y: c_int = 950;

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
            "windowed resize race and input paths skipped: ImageMagick's `import` and \
             `convert` are not on PATH, so the window's pixels cannot be read"
        );
        return ExitCode::SUCCESS;
    }
    let display = match Display::start() {
        Ok(Some(display)) => display,
        Ok(None) => {
            println!(
                "windowed resize race and input paths skipped: `Xvfb` is not on PATH and \
                 ANANSI_XVFB names none, and this test owns its display so the window's \
                 position is known"
            );
            return ExitCode::SUCCESS;
        }
        Err(problem) => {
            eprintln!("windowed: {problem}");
            return ExitCode::FAILURE;
        }
    };
    // The input proof needs the XTest extension, not only the libraries: ask the private
    // display before telling the child to drive anything.  The resize proof runs either
    // way, so a checkout without XTest still checks the pixels.
    let inputs = XTest::open(Some(display.name())).is_ok();
    // The path is found before anything is staged: a failure here must not leave the
    // hard link behind.
    let current = match env::current_exe() {
        Ok(current) => current,
        Err(error) => {
            eprintln!("windowed: this binary cannot find itself: {error}");
            return ExitCode::FAILURE;
        }
    };
    let staged = match stage_window_program() {
        Ok(staged) => staged,
        Err(problem) => {
            eprintln!("windowed: {problem}");
            return ExitCode::FAILURE;
        }
    };
    let child = Command::new(current)
        .arg(CHILD_ARGUMENT)
        .env(CHILD_MARKER, "1")
        .env(INPUT_MARKER, if inputs { "1" } else { "0" })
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
            eprintln!("windowed: the window's host could not be started: {error}");
            return ExitCode::FAILURE;
        }
    };
    let _ = fs::remove_file(&staged);
    let output = match output {
        Ok(output) => output,
        Err(error) => {
            eprintln!("windowed: the window's host could not be waited for: {error}");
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
            "windowed: the window reported a failure:\n{}",
            reported.join("\n")
        );
        return ExitCode::FAILURE;
    }
    if output.status.success() {
        println!("windowed resize race: ok");
        if inputs {
            println!("windowed input paths: ok");
        } else {
            println!(
                "windowed input paths skipped: XTest is not available on the private \
                 display, so the window's controllers cannot be driven"
            );
        }
        ExitCode::SUCCESS
    } else {
        eprintln!("windowed: the window's host ended {}", output.status);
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
            eprintln!("windowed: {problem}");
            ExitCode::FAILURE
        }
    }
}

/// The proof itself, in the process that has the display and owns the window handle.
fn run() -> Result<(), String> {
    let root = TempRoot::create()?;
    // The host's handle starts the real `anansi-window` beside this binary, waits
    // for its `ready`, and gives the pages and the state pipe the host actually uses.
    // Its input callback is the host's side of the pipe: every line the window writes
    // is put on the channel the input proof reads, in the order the window saw them.
    let (input_tx, inputs) = mpsc::channel();
    let window = ChromeWindow::open(
        root.path(),
        None,
        || {},
        move |input| {
            let _ = input_tx.send(input);
        },
    )
    .map_err(|error| format!("the window did not open: {error}"))?;
    let pages = window.pages();
    let screen = Screen::new(root.path());

    // The window reports the display it is on, right after `ready`: one monitor on
    // this private Xvfb, drawn at scale one.  The host attaches every page at this
    // scale (M7-04, ADR-083).
    let display = initial_display(&inputs)?;
    if display.effective_scale() != 1.0 {
        return Err(format!(
            "the window reported scale {} on an unscaled Xvfb display",
            display.effective_scale()
        ));
    }
    let monitor = display.primary().ok_or_else(|| {
        "the window reported no monitors; the display model needs the monitor it is on".to_owned()
    })?;
    if monitor.width <= 0 || monitor.height <= 0 || !monitor.contains(0, 0) {
        return Err(format!(
            "the reported primary monitor is not a display: {monitor:?}"
        ));
    }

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

    // 5. Two panes on the same window, then real X11 input through its controllers.
    //    A machine without XTest still gets the resize proof above; the input half is
    //    the only part it cannot run.
    if env::var_os(INPUT_MARKER).is_some_and(|value| value.to_str() == Some("1")) {
        pages
            .store(SECOND_VIEW.get(), RIGHT_FRAME, &solid(0, 0, 255, 640, 800))
            .map_err(|error| format!("the right pane's page could not be written: {error}"))?;
        exercise_input(&window, &inputs, &screen)?;
        exercise_menu_prompt(&window, &inputs)?;
        exercise_prompt(&window, &inputs)?;
        exercise_which_key(&window, &inputs, &screen)?;
        exercise_ime(&window, &inputs, &screen)?;
    }

    Ok(())
}

/// Show two panes and drive the window's pointer, click and wheel controllers with
/// real XTest events on the private display.
///
/// The pointer starts outside the window, so the first move into the left pane is the
/// one which enters it.  The pressed button is released after the pointer has crossed
/// into the right pane: the release must go back to the view that received the press,
/// clamped into that pane, while the hovered view is the other one.  The plain click
/// and the Ctrl+wheel that follow land in the right pane.  The rectangles then swap
/// while the pointer stands still, and later a gap closes under it: a handler which
/// trusted the remembered view, forgot the pointer's place, or fell back to focus would
/// send one of those wheels to the wrong pane.
fn exercise_input(
    window: &ChromeWindow,
    inputs: &Receiver<WindowInput>,
    screen: &Screen,
) -> Result<(), String> {
    let input = XTest::open(None)?;
    // Nothing is over a pane yet, and the window is the only client on the display.
    input.motion(OUTSIDE_X, OUTSIDE_Y)?;

    window.show(two_panes(THIRD));
    wait_for(screen, 100, 400, "the left pane's green", Pixel::is_green)?;
    wait_for(screen, 800, 400, "the right pane's blue", Pixel::is_blue)?;

    // Enter the left pane, hold Ctrl+Shift, and press there.
    input.motion(100, 100)?;
    input.motion(120, 110)?;
    input.key(XK_CONTROL_L, true)?;
    input.key(XK_SHIFT_L, true)?;
    input.button(1, true)?;

    // Drag into the right pane and release: the left pane must still get the release.
    input.motion(800, 100)?;
    input.button(1, false)?;
    input.key(XK_SHIFT_L, false)?;
    input.key(XK_CONTROL_L, false)?;

    // A plain click in the right pane, then Ctrl+wheel over it.
    input.button(1, true)?;
    input.button(1, false)?;
    input.key(XK_CONTROL_L, true)?;
    input.button(5, true)?;
    input.button(5, false)?;
    input.key(XK_CONTROL_L, false)?;

    // Keep both views but swap their rectangles under the same stationary pointer.
    // View 2 still exists, and still has the keyboard, but it is no longer under
    // (800, 100); the wheel must follow the geometry, not the remembered view or the
    // focused one.  A wheel-up notch keeps this event distinct from the down notches
    // above without adding a key press that could move the hover.
    window.show(swapped_panes(THIRD));
    wait_for(
        screen,
        800,
        400,
        "view 1's green on the right",
        Pixel::is_green,
    )?;
    wait_for(
        screen,
        100,
        400,
        "view 2's blue on the left",
        Pixel::is_blue,
    )?;
    input.button(4, true)?;
    input.button(4, false)?;

    // Now stand the pointer in a gap between the panes, then widen view 1 under it while
    // view 2 keeps the keyboard.  The gap cleared the hovered view but not the pointer's
    // place, so the wheel must still find view 1; a handler which dropped the position,
    // or which fell back to focus, would send it to view 2.
    window.show(gap_panes(THIRD));
    wait_for(screen, 100, 400, "the gap's left green", Pixel::is_green)?;
    wait_for(screen, 900, 400, "the gap's right blue", Pixel::is_blue)?;
    wait_for(
        screen,
        600,
        400,
        "the gap's background",
        Pixel::is_background,
    )?;
    input.motion(600, 100)?;
    window.show(gap_resolved_panes(THIRD));
    wait_for(
        screen,
        300,
        400,
        "view 1 under the old gap",
        Pixel::is_green,
    )?;
    wait_for(screen, 900, 400, "view 2 beside it", Pixel::is_blue)?;
    input.button(4, true)?;
    input.button(4, false)?;

    // Leaving the window must tell the pane it left; the pointer's exit is one more
    // way the page learns its hover ended.  It is in no pane here, so it has nothing
    // left to tell.
    input.motion(OUTSIDE_X, OUTSIDE_Y)?;

    let events = collect(inputs, INPUT_QUIET)?;
    prove_input(&events)
}

/// Show a traditional context menu and drive it with real XTest motion and a click.
///
/// The menu is anchored at frame point (100, 100), so its rows lie near the top of
/// the page area.  The proof scans a short column through the menu: moving over a
/// row must write `prompt.hover` with that row's id, and a real primary click on
/// the row must write `prompt.row` with the same id.  A click outside the rows
/// reaches the page or the chrome and does not end the test process; it writes
/// `prompt.outside`, which is why the scan stops only when a row is clicked.
fn exercise_menu_prompt(
    window: &ChromeWindow,
    inputs: &Receiver<WindowInput>,
) -> Result<(), String> {
    let input = XTest::open(None)?;
    let menu = Prompt::new(
        "Context menu",
        "",
        0,
        vec![
            PromptRow::new("context:first", "First row"),
            PromptRow::new("context:second", "Second row"),
        ],
    )
    .with_menu(PromptAnchor::new(100, 100));
    window.show(WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the menu paths",
            LoadState::Finished,
        )
        .with_prompt(Some(menu)),
        vec![Pane::new(VIEW, LEFT_RECT, true).showing(Some(THIRD))],
    ));
    sleep(Duration::from_millis(300));

    let mut hovered = Vec::new();
    let mut clicked = None;
    for y in (110..=210).step_by(4) {
        input.motion(140, y)?;
        input.button(1, true)?;
        input.button(1, false)?;
        sleep(Duration::from_millis(40));
        let events = collect_window(inputs, Duration::from_millis(40))?;
        for event in events {
            match event {
                WindowInput::PromptHover(id) => hovered.push(id),
                WindowInput::PromptRow(id) => clicked = Some((id, y)),
                _ => {}
            }
        }
        if clicked.is_some() {
            break;
        }
    }
    let (id, y) = clicked
        .ok_or_else(|| "a real click never reached a row in the context-menu column".to_owned())?;
    if id != "context:first" && id != "context:second" {
        return Err(format!(
            "a context-menu click ran the unexpected row {id:?}"
        ));
    }
    if !hovered.iter().any(|hovered| hovered == &id) {
        return Err(format!(
            "the context-menu click at y={y} ran {id:?}, but pointer motion over its rows wrote {hovered:?}"
        ));
    }
    Ok(())
}

/// Show a prompt, click one of its rows with a real XTest click, then click the
/// chrome and the page background outside it.
///
/// The row's place on the display depends on the theme's font metrics, so the proof
/// scans a short vertical column of the prompt area instead of hard-coding a pixel.
/// The first row it hits is the click a person would make; the assertion names that
/// row's id, which the window carries rather than its position.
fn exercise_prompt(window: &ChromeWindow, inputs: &Receiver<WindowInput>) -> Result<(), String> {
    let input = XTest::open(None)?;
    let prompt = Prompt::new(
        "Mouse proof",
        "",
        0,
        vec![
            PromptRow::new("context:first", "First row"),
            PromptRow::new("context:second", "Second row"),
        ],
    )
    .with_total(2);
    window.show(WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the prompt paths",
            LoadState::Finished,
        )
        .with_prompt(Some(prompt)),
        vec![Pane::new(VIEW, LEFT_RECT, true).showing(Some(THIRD))],
    ));
    sleep(Duration::from_millis(300));

    // A column through the prompt's title, input and rows.  The exact rows sit
    // above the prompt's bottom padding at the bottom of the page area, so scan
    // that band of the window; a click on the title or input is an outside choice
    // and leaves the prompt showing in this process, which never runs a host.
    let mut clicked = None;
    let mut row_y = None;
    let mut saw_outside = false;
    for y in (700..=830).step_by(4) {
        input.motion(60, y)?;
        input.button(1, true)?;
        input.button(1, false)?;
        sleep(Duration::from_millis(40));
        let events = collect_window(inputs, Duration::from_millis(40))?;
        saw_outside |= events
            .iter()
            .any(|event| matches!(event, WindowInput::PromptOutside));
        if let Some(id) = events.iter().find_map(|event| match event {
            WindowInput::PromptRow(id) => Some(id.clone()),
            _ => None,
        }) {
            clicked = Some(id);
            row_y = Some(y);
            break;
        }
    }
    let id = clicked.ok_or_else(|| {
        "a real click never reached a prompt row in the scanned column".to_owned()
    })?;
    let row_y = row_y.expect("a clicked row has the point that clicked it");
    if id != "context:first" && id != "context:second" {
        return Err(format!("a click ran the unexpected prompt row {id:?}"));
    }

    // A right click on the same row is not a menu action.
    input.motion(60, row_y)?;
    input.button(3, true)?;
    input.button(3, false)?;
    let secondary = collect_window(inputs, Duration::from_millis(80))?;
    if secondary
        .iter()
        .any(|event| matches!(event, WindowInput::PromptRow(_)))
    {
        return Err(format!(
            "a right click on a prompt row ran it; it wrote {secondary:#?}"
        ));
    }

    // The scan crosses the prompt's title or input line before its rows; either is
    // chrome outside the rows, and the state still names the prompt because this
    // process has no core to close it.
    if !saw_outside {
        return Err(
            "a real click on the prompt's chrome did not report an outside choice".to_owned(),
        );
    }

    // A click in the page background between the two panes is outside every page,
    // and must report the same choice even though no pane's pointer path saw it.
    window.show(WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the prompt paths",
            LoadState::Finished,
        )
        .with_prompt(Some(
            Prompt::new(
                "Mouse proof",
                "",
                0,
                vec![PromptRow::new("context:first", "First row")],
            )
            .with_total(1),
        )),
        vec![
            Pane::new(VIEW, GAP_LEFT_RECT, true).showing(Some(THIRD)),
            Pane::new(SECOND_VIEW, GAP_RIGHT_RECT, false).showing(Some(RIGHT_FRAME)),
        ],
    ));
    sleep(Duration::from_millis(300));
    input.motion(600, 400)?;
    input.button(1, true)?;
    input.button(1, false)?;
    let page_outside = collect_window(inputs, Duration::from_millis(80))?;
    if !page_outside
        .iter()
        .any(|event| matches!(event, WindowInput::PromptOutside))
    {
        return Err(format!(
            "a click in the page background did not report an outside choice; it wrote {page_outside:#?}"
        ));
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
                return Err("the window never reported its display; a window states the scale it draws at before any state".to_owned());
            }
        }
    }
}

/// The two-pane state whose claim set names `g`, `C-x` and `ESC` as the core's chords.
fn claimed_state() -> WindowState {
    WindowState::new(
        ChromeState::mode_line("https://example.org/", "the IME path", LoadState::Finished),
        vec![
            Pane::new(VIEW, LEFT_RECT, true).showing(Some(THIRD)),
            Pane::new(SECOND_VIEW, RIGHT_RECT, false).showing(Some(RIGHT_FRAME)),
        ],
    )
    .with_claims(KeyClaims::from_chords(["g", "C-x", "ESC"]))
}

/// Drive the window's input method with real XTest key events: a dead key's pre-edit
/// reaches the page, a chord the core claims cancels it and still reaches the host as a
/// key, the composition commits its character, and an ordinary unclaimed letter stays a
/// key press and its text (M7-04, ADR-083).
fn exercise_ime(
    window: &ChromeWindow,
    inputs: &Receiver<WindowInput>,
    screen: &Screen,
) -> Result<(), String> {
    let input = XTest::open(None)?;
    window.show(claimed_state());
    wait_for(screen, 100, 400, "the left pane's green", Pixel::is_green)?;
    wait_for(screen, 800, 400, "the right pane's blue", Pixel::is_blue)?;
    input.motion(100, 400)?;
    input.focus()?;
    input.button(1, true)?;
    input.button(1, false)?;
    let _ = collect(inputs, INPUT_QUIET)?;

    // A dead key is not a chord: the method composes it, the pre-edit reaches the page
    // as an Ime(Preedit), and no Key line is written for it.
    input.key_name("dead_acute", true)?;
    input.key_name("dead_acute", false)?;
    let preedit = collect(inputs, INPUT_QUIET)?;
    let has_preedit = preedit.iter().any(|input| {
        input.view() == VIEW
            && matches!(
                input.event(),
                PageEvent::Ime(ImeEvent::Preedit { text, .. }) if !text.is_empty()
            )
    });
    if !has_preedit {
        return Err(format!(
            "a dead key's pre-edit did not reach the page as an Ime(Preedit); the window \
             wrote: {preedit:#?}"
        ));
    }
    if preedit
        .iter()
        .any(|input| matches!(input.event(), PageEvent::Key(_)))
    {
        return Err(format!(
            "a key the method composed also reached the page as a key: {preedit:#?}"
        ));
    }

    // `g` is in the host's claim set: the composition is cancelled and `g` reaches the
    // host as a key press, never as an IME commit.
    input.key_name("g", true)?;
    input.key_name("g", false)?;
    let claimed = collect(inputs, INPUT_QUIET)?;
    let cancelled = claimed
        .iter()
        .position(|input| matches!(input.event(), PageEvent::Ime(ImeEvent::Cancelled)));
    let pressed = claimed.iter().position(|input| {
        matches!(
            input.event(),
            PageEvent::Key(key) if key.key == "g" && key.state == KeyState::Pressed
        )
    });
    match (cancelled, pressed) {
        (Some(cancel), Some(key)) if cancel < key => {}
        _ => {
            return Err(format!(
                "a claimed g during a pre-edit did not cancel the composition before reaching \
                 the host as a key; the window wrote: {claimed:#?}"
            ));
        }
    }
    if claimed
        .iter()
        .any(|input| matches!(input.event(), PageEvent::Ime(ImeEvent::Commit { .. })))
    {
        return Err(format!(
            "the claimed g was committed as IME text instead of reaching the core: {claimed:#?}"
        ));
    }

    // A complete composition (dead acute then `e`) commits its character.
    input.key_name("dead_acute", true)?;
    input.key_name("dead_acute", false)?;
    input.key_name("e", true)?;
    input.key_name("e", false)?;
    let committed = collect(inputs, INPUT_QUIET)?;
    let has_commit = committed.iter().any(|input| {
        input.view() == VIEW
            && matches!(
                input.event(),
                PageEvent::Ime(ImeEvent::Commit { text }) if text == "é"
            )
    });
    if !has_commit {
        return Err(format!(
            "a dead-key composition did not commit é; the window wrote: {committed:#?}"
        ));
    }

    // An unclaimed print key is still a key press and its text: the method's own commit
    // of that key's character is ordinary typing, not an IME event.
    input.key_name("t", true)?;
    input.key_name("t", false)?;
    let typing = collect(inputs, INPUT_QUIET)?;
    let has_key = typing.iter().any(|input| {
        matches!(
            input.event(),
            PageEvent::Key(key) if key.key == "t" && key.state == KeyState::Pressed
        )
    });
    let has_text = typing
        .iter()
        .any(|input| matches!(input.event(), PageEvent::Text(text) if text == "t"));
    if !has_key || !has_text {
        return Err(format!(
            "an unclaimed t did not reach the page as a key press and its text; the window \
             wrote: {typing:#?}"
        ));
    }
    if typing
        .iter()
        .any(|input| matches!(input.event(), PageEvent::Ime(_)))
    {
        return Err(format!(
            "an ordinary t was reported as an IME event: {typing:#?}"
        ));
    }
    println!(
        "ime: a pre-edit, a claimed key's cancellation, a commit and ordinary typing crossed \
         the window's wire"
    );
    Ok(())
}

/// Show the which-key panel after real C-x and t presses, then click it.
///
/// The keys go through the window's keyboard controller, so the lines the window writes
/// prove the prefix reached it.  The panel's pixels prove it was drawn over the page, and
/// the state that follows the panel is the same one the host would send.  The window's
/// size must not move when the panel appears, and the click on the panel must reach the
/// page: the label accepts no pointer events.
fn exercise_which_key(
    window: &ChromeWindow,
    inputs: &Receiver<WindowInput>,
    screen: &Screen,
) -> Result<(), String> {
    let input = XTest::open(None)?;

    window.show(which_key_state(None));
    wait_for(
        screen,
        100,
        400,
        "the left pane under the panel",
        Pixel::is_green,
    )?;
    wait_for(
        screen,
        800,
        400,
        "the right pane under the panel",
        Pixel::is_blue,
    )?;
    let size = input.window_size()?;
    let crop_height = size.1.saturating_sub(280).max(1);
    let page_bottom = page_bottom(screen, size.1.saturating_sub(20))?;

    // A click gives the page the keyboard.  The lines it writes are not this proof's;
    // drain them so the prefix assertions below start from a quiet pipe.
    input.motion(800, 400)?;
    input.focus()?;
    input.button(1, true)?;
    input.button(1, false)?;
    let _ = collect(inputs, INPUT_QUIET)?;

    let before = screen.signature(600, 250, 500, crop_height)?;

    input.key(XK_CONTROL_L, true)?;
    input.key(XK_X, true)?;
    input.key(XK_X, false)?;
    input.key(XK_CONTROL_L, false)?;
    let keys = collect(inputs, INPUT_QUIET)?;
    if !keys.iter().any(|input| {
        matches!(input.event(), PageEvent::Key(event)
            if event.key == "x"
                && event.state == KeyState::Pressed
                && event.modifiers.control)
    }) {
        return Err(format!(
            "C-x did not reach the page through the window's keyboard controller; \
             it wrote: {keys:#?}"
        ));
    }

    window.show(which_key_state(Some(c_x_panel())));
    wait_for_panel(screen, 660, page_bottom)?;
    let shown = screen.signature(600, 250, 500, crop_height)?;
    if shown == before {
        return Err(
            "the which-key panel was not drawn: the page's pixels did not change".to_owned(),
        );
    }
    if input.window_size()? != size {
        return Err(format!(
            "the which-key panel resized the window: {size:?} became {:?}",
            input.window_size()?
        ));
    }

    input.key(XK_T, true)?;
    input.key(XK_T, false)?;
    let keys = collect(inputs, INPUT_QUIET)?;
    if !keys.iter().any(|input| {
        matches!(input.event(), PageEvent::Key(event)
            if event.key == "t" && event.state == KeyState::Pressed)
    }) {
        return Err(format!(
            "t did not reach the page while the C-x panel was up; it wrote: {keys:#?}"
        ));
    }

    window.show(which_key_state(Some(c_x_t_panel())));
    let panel_bottom = wait_for_panel(screen, 660, page_bottom)?;
    let moved = screen.signature(600, 250, 500, crop_height)?;
    if moved == shown {
        return Err("pressing t did not change the panel's text".to_owned());
    }
    if input.window_size()? != size {
        return Err(format!(
            "the C-x t panel resized the window: {size:?} became {:?}",
            input.window_size()?
        ));
    }

    // The page must see the click at the point the panel covers.  The panel is on the
    // focused right pane, so the event names view 2 and the point inside that pane.
    let click = (660, panel_bottom.saturating_sub(20));
    input.motion(click.0 as c_int, click.1 as c_int)?;
    input.button(1, true)?;
    input.button(1, false)?;
    let clicks = collect(inputs, INPUT_QUIET)?;
    let reached = clicks.iter().any(|input| {
        input.view() == SECOND_VIEW
            && matches!(input.event(), PageEvent::Pointer(event)
                if event.action == PointerAction::Pressed
                    && event.button == Some(PointerButton::Primary)
                    && event.position.x == 20
                    && event.position.y < 800)
    });
    if !reached {
        return Err(format!(
            "a click at ({}, {}) on the which-key panel did not reach the page; \
             the window wrote: {clicks:#?}",
            click.0, click.1
        ));
    }

    // The host hides the panel after the click; the pixel it covered is the pane again.
    window.show(which_key_state(None));
    wait_for(
        screen,
        click.0,
        click.1,
        "the right pane again after the panel hid",
        Pixel::is_blue,
    )?;
    if input.window_size()? != size {
        return Err(format!(
            "the window changed size after the panel hid: {size:?} became {:?}",
            input.window_size()?
        ));
    }

    // The M-x palette floats over the bottom of the page: ten rows must not grow the
    // window (a bar row would), and closing it must leave the size where it was.
    let rows: Vec<PromptRow> = (0..10)
        .map(|index| {
            PromptRow::new(format!("cmd:{index}"), format!("command number {index}"))
                .with_detail("run this command")
        })
        .collect();
    let palette = Prompt::new("M-x", "", 3, rows).with_total(11);
    window.show(prompt_state(Some(palette)));
    sleep(Duration::from_millis(200));
    if input.window_size()? != size {
        return Err(format!(
            "the M-x prompt resized the window: {size:?} became {:?}",
            input.window_size()?
        ));
    }
    window.show(prompt_state(None));
    sleep(Duration::from_millis(100));
    if input.window_size()? != size {
        return Err(format!(
            "the window changed size after the M-x prompt closed: {size:?} became {:?}",
            input.window_size()?
        ));
    }
    println!(
        "which-key panel and M-x prompt: C-x, t, the focused pane's corner, an unchanged \
         size and a click reached the page"
    );
    Ok(())
}

/// The same pane pair as the which-key proof, with the prompt over the page.
fn prompt_state(prompt: Option<Prompt>) -> WindowState {
    WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the prompt path",
            LoadState::Finished,
        )
        .with_faces(which_key_faces())
        .with_prompt(prompt),
        vec![
            Pane::new(VIEW, LEFT_RECT, false).showing(Some(THIRD)),
            Pane::new(SECOND_VIEW, RIGHT_RECT, true).showing(Some(RIGHT_FRAME)),
        ],
    )
}

/// The page's bottom row: the last green row at `x`, found by scanning up from below.
fn page_bottom(screen: &Screen, from: u32) -> Result<u32, String> {
    let mut y = from;
    while y > 100 {
        if screen.pixel(100, y)?.is_green() {
            return Ok(y);
        }
        y = y.saturating_sub(2);
    }
    Err(format!(
        "the page's bottom edge was not found below y={from}"
    ))
}

/// The bottom of the which-key panel on the focused pane: the first dark row above the
/// page's bottom edge.
///
/// The panel sits at the focused pane's bottom-left, not the page area's corner.  Scanning
/// up from just above the page's bottom finds it in the focused pane's inset column; a
/// panel on the page's corner, the other pane or the top is not in this place.
fn wait_for_panel(screen: &Screen, x: u32, page_bottom: u32) -> Result<u32, String> {
    let deadline = Instant::now() + PATIENCE;
    let mut last = 0;
    loop {
        let mut y = page_bottom.saturating_sub(14);
        while y > 300 {
            let pixel = screen.pixel(x, y)?;
            if pixel.is_panel() {
                return Ok(y);
            }
            last = y;
            y = y.saturating_sub(4);
        }
        if Instant::now() >= deadline {
            let pixel = screen.pixel(x, last.max(300))?;
            return Err(format!(
                "the which-key panel never appeared at x={x} above y={page_bottom}; \
                 the last sample at ({x}, {last}) was {pixel:?}"
            ));
        }
        sleep(Duration::from_millis(50));
    }
}

/// Collect every window input until the window is quiet for `patience`.
fn collect_window(
    inputs: &Receiver<WindowInput>,
    patience: Duration,
) -> Result<Vec<WindowInput>, String> {
    let mut events = Vec::new();
    loop {
        match inputs.recv_timeout(patience) {
            Ok(input) => events.push(input),
            Err(mpsc::RecvTimeoutError::Timeout) => return Ok(events),
            Err(mpsc::RecvTimeoutError::Disconnected) => return Ok(events),
        }
    }
}

/// Assert the lines the window actually wrote, in the order it saw them.
fn prove_input(events: &[PageInput]) -> Result<(), String> {
    let both = Modifiers::new().with_control().with_shift();

    let entered = find(
        events,
        0,
        "the pointer entering view 1 at (100, 100)",
        |input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Entered
                            && event.position == Point::new(100, 100)
                            && event.modifiers == Modifiers::NONE
                )
        },
    )?;
    let pressed = find(
        events,
        entered + 1,
        "view 1 pressed at (120, 110) with Ctrl+Shift",
        |input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Pressed
                            && event.position == Point::new(120, 110)
                            && event.button == Some(PointerButton::Primary)
                            && event.modifiers == both
                )
        },
    )?;
    let left = find(
        events,
        pressed + 1,
        "view 1 left as the pointer crossed into view 2",
        |input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Left
                            && event.position == Point::new(120, 110)
                            && event.modifiers == both
                )
        },
    )?;
    let entered_right = find(
        events,
        left + 1,
        "the pointer entering view 2 at (160, 100)",
        |input| {
            input.view() == SECOND_VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Entered
                            && event.position == Point::new(160, 100)
                            && event.modifiers == both
                )
        },
    )?;
    let released = find(
        events,
        entered_right + 1,
        "view 1's release clamped to its own last pixel",
        |input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Released
                            && event.position == Point::new(639, 100)
                            && event.button == Some(PointerButton::Primary)
                            && event.modifiers == both
                )
        },
    )?;
    let pressed_right = find(
        events,
        released + 1,
        "view 2 pressed at (160, 100) with no modifiers",
        |input| {
            input.view() == SECOND_VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Pressed
                            && event.position == Point::new(160, 100)
                            && event.button == Some(PointerButton::Primary)
                            && event.modifiers == Modifiers::NONE
                )
        },
    )?;
    let released_right = find(
        events,
        pressed_right + 1,
        "view 2 released at (160, 100)",
        |input| {
            input.view() == SECOND_VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Released
                            && event.position == Point::new(160, 100)
                            && event.button == Some(PointerButton::Primary)
                            && event.modifiers == Modifiers::NONE
                )
        },
    )?;
    let wheel = find(
        events,
        released_right + 1,
        "view 2's Ctrl+wheel notch down",
        |input| {
            input.view() == SECOND_VIEW
                && matches!(
                    input.event(),
                    PageEvent::Wheel(event)
                        if event.delta_x == 0
                            && event.delta_y == 1
                            && event.modifiers.control
                            && !event.modifiers.shift
                )
        },
    )?;
    let moved = find(
        events,
        wheel + 1,
        "view 1's wheel up after the panes swapped under the pointer",
        |input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Wheel(event)
                        if event.delta_x == 0
                            && event.delta_y == -1
                            && event.modifiers == Modifiers::NONE
                )
        },
    )?;
    let left_right = find(
        events,
        moved + 1,
        "view 2 left when the pointer moved into the gap",
        |input| {
            input.view() == SECOND_VIEW
                && matches!(
                    input.event(),
                    PageEvent::Pointer(event)
                        if event.action == PointerAction::Left
                            && event.position == Point::new(160, 100)
                            && event.modifiers == Modifiers::NONE
                )
        },
    )?;
    let _gap = find(
        events,
        left_right + 1,
        "view 1's wheel after the gap closed under the pointer",
        |input| {
            input.view() == VIEW
                && matches!(
                    input.event(),
                    PageEvent::Wheel(event)
                        if event.delta_x == 0
                            && event.delta_y == -1
                            && event.modifiers == Modifiers::NONE
                )
        },
    )?;

    // A routing bug which addressed an event to both panes would still satisfy every
    // `find` above, so each pane's gesture events are counted exactly.  `Moved` is
    // excluded because the toolkit may coalesce motion and its count is not a routing
    // claim; entered, pressed, released and left are one gesture each.  The cross-pane
    // drag leaves view 1; view 2 is left once, when the pointer moves into the gap.
    for view in [VIEW, SECOND_VIEW] {
        for action in [
            PointerAction::Entered,
            PointerAction::Pressed,
            PointerAction::Released,
        ] {
            let count = pointer_count(events, action, view);
            if count != 1 {
                return Err(format!(
                    "view {} should have one {:?} pointer event, got {count}: {events:#?}",
                    view.get(),
                    action
                ));
            }
        }
    }
    for view in [VIEW, SECOND_VIEW] {
        let count = pointer_count(events, PointerAction::Left, view);
        if count != 1 {
            return Err(format!(
                "view {} should have one left pointer event, got {count}: {events:#?}",
                view.get()
            ));
        }
    }

    let wheels = events
        .iter()
        .filter(|input| matches!(input.event(), PageEvent::Wheel(_)))
        .count();
    if wheels != 3 {
        return Err(format!(
            "three wheel notches should be three wheel events, got {wheels}: {events:#?}"
        ));
    }
    if events
        .iter()
        .any(|input| matches!(input.event(), PageEvent::Scroll(_)))
    {
        return Err(format!(
            "an X11 wheel is notches, so it must not arrive as a trackpad gesture: {events:#?}"
        ));
    }
    Ok(())
}

/// How many `action` pointer events the window wrote for `view`.
fn pointer_count(events: &[PageInput], action: PointerAction, view: ViewId) -> usize {
    events
        .iter()
        .filter(|input| {
            input.view() == view
                && matches!(input.event(), PageEvent::Pointer(event) if event.action == action)
        })
        .count()
}

/// Find the first event at or after `from` which `wanted` accepts.
fn find(
    events: &[PageInput],
    from: usize,
    wanted: &str,
    predicate: impl Fn(&PageInput) -> bool,
) -> Result<usize, String> {
    events
        .iter()
        .enumerate()
        .skip(from)
        .find_map(|(index, input)| predicate(input).then_some(index))
        .ok_or_else(|| format!("the window never wrote {wanted}; it wrote: {events:#?}"))
}

/// Read the input lines until the window has been quiet for one patience period.
fn collect(inputs: &Receiver<WindowInput>, patience: Duration) -> Result<Vec<PageInput>, String> {
    let mut events = Vec::new();
    let deadline = Instant::now() + INPUT_PATIENCE;
    loop {
        if Instant::now() >= deadline {
            return Err(format!(
                "the window kept writing input for more than {INPUT_PATIENCE:?}: {events:#?}"
            ));
        }
        match inputs.recv_timeout(patience) {
            Ok(WindowInput::Page(input)) => events.push(input),
            // This collector is about the page area's controllers; the prompt and
            // tab proofs collect their own choices through `collect_window`.
            Ok(
                WindowInput::PromptRow(_)
                | WindowInput::PromptHover(_)
                | WindowInput::PromptOutside
                | WindowInput::TabClick { .. }
                | WindowInput::NewTab
                | WindowInput::Back
                | WindowInput::Forward
                | WindowInput::Display(_)
                | WindowInput::Resized { .. },
            ) => {}
            Err(mpsc::RecvTimeoutError::Timeout) => return Ok(events),
            Err(mpsc::RecvTimeoutError::Disconnected) => {
                return if events.is_empty() {
                    Err("the window closed before writing any input".to_owned())
                } else {
                    Ok(events)
                };
            }
        }
    }
}

/// The which-key proof's one pane, with the core's dark sheet and `which` when given.
fn which_key_state(which: Option<WhichKey>) -> WindowState {
    WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the which-key path",
            LoadState::Finished,
        )
        .with_faces(which_key_faces())
        .with_which_key(which),
        vec![
            Pane::new(VIEW, LEFT_RECT, false).showing(Some(THIRD)),
            Pane::new(SECOND_VIEW, RIGHT_RECT, true).showing(Some(RIGHT_FRAME)),
        ],
    )
}

/// The core's dark which-key face, as the host decodes `faces.changed`.
fn which_key_faces() -> Faces {
    serde_json::from_value(json!({
        "theme": "dark",
        "light": ".anansi-which-key { color: #333333; background-color: #f7f9fc; padding: 4px 8px; border: 1px solid #c9d6e8; }",
        "dark": ".anansi-which-key { color: #cccccc; background-color: #20262e; padding: 4px 8px; border: 1px solid #3a5f8a; }"
    }))
    .expect("the sheet is the shape the core sends")
}

/// The choices under C-x in the emacs scheme, as the host draws them.
fn c_x_panel() -> WhichKey {
    WhichKey::new(
        "C-x",
        vec![
            WhichKeyRow::new("C-f", "open", false),
            WhichKeyRow::new("t", "", true),
            WhichKeyRow::new("2", "split-window-below", false),
        ],
    )
}

/// The choices under C-x t, as a second panel that is taller than the first.
fn c_x_t_panel() -> WhichKey {
    WhichKey::new(
        "C-x t",
        vec![
            WhichKeyRow::new("0", "tab-close", false),
            WhichKeyRow::new("2", "tab-new", false),
            WhichKeyRow::new("O", "tab-previous", false),
            WhichKeyRow::new("U", "tab-unload", false),
            WhichKeyRow::new("m", "tab-move", false),
            WhichKeyRow::new("o", "tab-next", false),
            WhichKeyRow::new("p", "tab-pin", false),
        ],
    )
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

/// The input proof's frame: view 1 on the left with the keyboard, view 2 on the right.
fn two_panes(left: PageFrame) -> WindowState {
    WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the input paths",
            LoadState::Finished,
        ),
        vec![
            Pane::new(VIEW, LEFT_RECT, true).showing(Some(left)),
            Pane::new(SECOND_VIEW, RIGHT_RECT, false).showing(Some(RIGHT_FRAME)),
        ],
    )
}

/// Two panes with a gap between them, view 1 focused.
fn gap_panes(left: PageFrame) -> WindowState {
    WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the input paths",
            LoadState::Finished,
        ),
        vec![
            Pane::new(VIEW, GAP_LEFT_RECT, true).showing(Some(left)),
            Pane::new(SECOND_VIEW, GAP_RIGHT_RECT, false).showing(Some(RIGHT_FRAME)),
        ],
    )
}

/// The gap filled by widening view 1, with view 2 taking the keyboard.
fn gap_resolved_panes(left: PageFrame) -> WindowState {
    WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the input paths",
            LoadState::Finished,
        ),
        vec![
            Pane::new(VIEW, LEFT_RECT, false).showing(Some(left)),
            Pane::new(SECOND_VIEW, RIGHT_RECT, true).showing(Some(RIGHT_FRAME)),
        ],
    )
}

/// The same two views with their rectangles swapped, and the keyboard moved with them.
///
/// The pointer stands at (800, 100) throughout: view 2 exists here, but it is no longer
/// under that point, so a wheel must go to view 1.
fn swapped_panes(left: PageFrame) -> WindowState {
    WindowState::new(
        ChromeState::mode_line(
            "https://example.org/",
            "the input paths",
            LoadState::Finished,
        ),
        vec![
            Pane::new(VIEW, RIGHT_RECT, false).showing(Some(left)),
            Pane::new(SECOND_VIEW, LEFT_RECT, true).showing(Some(RIGHT_FRAME)),
        ],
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

    /// The right pane's blue, under the same allowance.
    fn is_blue(self) -> bool {
        self.blue > 180 && self.red < 80 && self.green < 80
    }

    /// The which-key panel's dark background (#20262e), with room for rounding.  The
    /// full green page and the chrome's own labels are not this colour.
    fn is_panel(self) -> bool {
        self.red < 80 && self.green < 80 && self.blue < 90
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

    /// A signature of the pixels in one rectangle, so two states can be compared without
    /// keeping either image.  ImageMagick's signature is its SHA-256 over the crop.
    fn signature(&self, x: u32, y: u32, width: u32, height: u32) -> Result<String, String> {
        capture(None, &self.shot)?;
        let mut command = Command::new("convert");
        command.arg(&self.shot).args([
            "-crop",
            &format!("{width}x{height}+{x}+{y}"),
            "+repage",
            "-format",
            "%#",
            "info:",
        ]);
        let output = output_within(command, TOOL_PATIENCE)
            .map_err(|error| format!("the panel's pixels could not be read: {error}"))?;
        if !output.status.success() {
            return Err(format!(
                "the panel's pixels could not be read: convert ended {}: {}",
                output.status,
                String::from_utf8_lossy(&output.stderr).trim()
            ));
        }
        let signature = String::from_utf8_lossy(&output.stdout).trim().to_owned();
        if signature.is_empty() {
            return Err("the panel's pixels have no signature".to_owned());
        }
        Ok(signature)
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

/// XTest's pointer and keyboard injection, loaded from the display's own libraries.
///
/// The window is a process, so the test cannot call its controllers directly; it sends
/// the events the toolkit would receive on a real display.  Loading the libraries at run
/// time keeps X11 out of the crate's link line: without them the parent skips the input
/// half with a named reason, and a headless build still builds this test binary.
struct XTest {
    display: *mut c_void,
    keysym_to_keycode: unsafe extern "C" fn(*mut c_void, c_ulong) -> c_uchar,
    string_to_keysym: unsafe extern "C" fn(*const c_char) -> c_ulong,
    display_keycodes: unsafe extern "C" fn(*mut c_void, *mut c_int, *mut c_int),
    get_keyboard_mapping:
        unsafe extern "C" fn(*mut c_void, c_int, c_int, *mut c_int) -> *mut c_ulong,
    change_keyboard_mapping:
        unsafe extern "C" fn(*mut c_void, c_int, c_int, *mut c_ulong, c_int) -> c_int,
    sync: unsafe extern "C" fn(*mut c_void, c_int) -> c_int,
    fake_motion: unsafe extern "C" fn(*mut c_void, c_int, c_int, c_int, c_ulong) -> c_int,
    fake_button: unsafe extern "C" fn(*mut c_void, c_uint, c_int, c_ulong) -> c_int,
    fake_key: unsafe extern "C" fn(*mut c_void, c_uint, c_int, c_ulong) -> c_int,
    default_root: unsafe extern "C" fn(*mut c_void) -> c_ulong,
    query_tree: unsafe extern "C" fn(
        *mut c_void,
        c_ulong,
        *mut c_ulong,
        *mut c_ulong,
        *mut *mut c_ulong,
        *mut c_uint,
    ) -> c_int,
    get_geometry: unsafe extern "C" fn(
        *mut c_void,
        c_ulong,
        *mut c_ulong,
        *mut c_int,
        *mut c_int,
        *mut c_uint,
        *mut c_uint,
        *mut c_uint,
        *mut c_uint,
    ) -> c_int,
    free: unsafe extern "C" fn(*mut c_void) -> c_int,
    set_input_focus: unsafe extern "C" fn(*mut c_void, c_ulong, c_int, c_ulong) -> c_int,
    flush: unsafe extern "C" fn(*mut c_void) -> c_int,
    close_display: unsafe extern "C" fn(*mut c_void) -> c_int,
    // The libraries outlive every function pointer above; `Drop` closes the display
    // before the libraries are unloaded.
    _x11: Library,
    _xtst: Library,
}

impl XTest {
    /// Open a display with the two libraries and the XTEST extension.
    ///
    /// `display_name` is the parent's probe of its private Xvfb; the child passes
    /// `None` and uses the `DISPLAY` the parent put in its environment.
    fn open(display_name: Option<&str>) -> Result<Self, String> {
        let x11 = unsafe { Library::new("libX11.so.6") }
            .map_err(|error| format!("libX11 could not be loaded: {error}"))?;
        let xtst = unsafe { Library::new("libXtst.so.6") }
            .map_err(|error| format!("libXtst could not be loaded: {error}"))?;
        let open: unsafe extern "C" fn(*const c_char) -> *mut c_void =
            symbol(&x11, b"XOpenDisplay")?;
        let keysym_to_keycode = symbol(&x11, b"XKeysymToKeycode")?;
        let string_to_keysym = symbol(&x11, b"XStringToKeysym")?;
        let display_keycodes = symbol(&x11, b"XDisplayKeycodes")?;
        let get_keyboard_mapping = symbol(&x11, b"XGetKeyboardMapping")?;
        let change_keyboard_mapping = symbol(&x11, b"XChangeKeyboardMapping")?;
        let sync = symbol(&x11, b"XSync")?;
        let close_display: unsafe extern "C" fn(*mut c_void) -> c_int =
            symbol(&x11, b"XCloseDisplay")?;
        let flush = symbol(&x11, b"XFlush")?;
        let query_extension: unsafe extern "C" fn(
            *mut c_void,
            *mut c_int,
            *mut c_int,
            *mut c_int,
            *mut c_int,
        ) -> c_int = symbol(&xtst, b"XTestQueryExtension")?;
        let fake_motion = symbol(&xtst, b"XTestFakeMotionEvent")?;
        let fake_button = symbol(&xtst, b"XTestFakeButtonEvent")?;
        let fake_key = symbol(&xtst, b"XTestFakeKeyEvent")?;
        let default_root = symbol(&x11, b"XDefaultRootWindow")?;
        let query_tree = symbol(&x11, b"XQueryTree")?;
        let get_geometry = symbol(&x11, b"XGetGeometry")?;
        let free = symbol(&x11, b"XFree")?;
        let set_input_focus = symbol(&x11, b"XSetInputFocus")?;
        let name = match display_name {
            Some(name) => Some(
                CString::new(name)
                    .map_err(|error| format!("the display name has a NUL in it: {error}"))?,
            ),
            None => None,
        };
        let display = unsafe { open(name.as_ref().map_or(ptr::null(), |name| name.as_ptr())) };
        if display.is_null() {
            return Err(
                "XTest could not open this process's display; the parent sets DISPLAY \
                 for the private Xvfb"
                    .to_owned(),
            );
        }
        let (mut event, mut error, mut major, mut minor) = (0, 0, 0, 0);
        if unsafe { query_extension(display, &mut event, &mut error, &mut major, &mut minor) } == 0
        {
            unsafe { close_display(display) };
            return Err(format!(
                "the display {} does not offer the XTEST extension",
                display_name.unwrap_or("named by DISPLAY")
            ));
        }
        Ok(Self {
            display,
            keysym_to_keycode,
            string_to_keysym,
            display_keycodes,
            get_keyboard_mapping,
            change_keyboard_mapping,
            sync,
            fake_motion,
            fake_button,
            fake_key,
            default_root,
            query_tree,
            get_geometry,
            free,
            set_input_focus,
            flush,
            close_display,
            _x11: x11,
            _xtst: xtst,
        })
    }

    /// Move the pointer to `(x, y)` on the display.
    fn motion(&self, x: c_int, y: c_int) -> Result<(), String> {
        // -1 is the screen the pointer is on: the private display has one.
        if unsafe { (self.fake_motion)(self.display, -1, x, y, 0) } == 0 {
            return Err(format!("XTest could not move the pointer to ({x}, {y})"));
        }
        self.settle()
    }

    /// Press or release `button` at the pointer's current position.
    fn button(&self, button: c_uint, pressed: bool) -> Result<(), String> {
        if unsafe { (self.fake_button)(self.display, button, i32::from(pressed), 0) } == 0 {
            return Err(format!(
                "XTest could not {} button {button}",
                if pressed { "press" } else { "release" }
            ));
        }
        self.settle()
    }

    /// Press or release the key named by `keysym`.
    fn key(&self, keysym: c_ulong, pressed: bool) -> Result<(), String> {
        let code = unsafe { (self.keysym_to_keycode)(self.display, keysym) };
        if code == 0 {
            return Err(format!(
                "the display has no key code for keysym {keysym:#x}"
            ));
        }
        if unsafe { (self.fake_key)(self.display, c_uint::from(code), i32::from(pressed), 0) } == 0
        {
            return Err(format!(
                "XTest could not {} keysym {keysym:#x}",
                if pressed { "press" } else { "release" }
            ));
        }
        self.settle()
    }

    /// Press or release the key named by a keysym name (`dead_acute`, `g`, `e`).
    ///
    /// An Xvfb keymap has no key code for a dead key, so when the keymap has none this
    /// maps an unused key code to the keysym for the duration of the test (the same
    /// thing xdotool does).  The keymap's width is preserved so no other key moves.
    fn key_name(&self, name: &str, pressed: bool) -> Result<(), String> {
        let name = CString::new(name)
            .map_err(|error| format!("the key name {name:?} has a NUL in it: {error}"))?;
        let keysym = unsafe { (self.string_to_keysym)(name.as_ptr()) };
        if keysym == 0 {
            return Err(format!("the display knows no keysym named {name:?}"));
        }
        let mut code = self.keycode(keysym);
        if code == 0 {
            code = self.map_spare_keycode(keysym)?;
        }
        if unsafe { (self.fake_key)(self.display, c_uint::from(code), i32::from(pressed), 0) } == 0
        {
            return Err(format!(
                "XTest could not {} keysym {keysym:#x}",
                if pressed { "press" } else { "release" }
            ));
        }
        self.settle()
    }

    /// The display's key code for `keysym`, or zero when it has none.
    fn keycode(&self, keysym: c_ulong) -> u8 {
        unsafe { (self.keysym_to_keycode)(self.display, keysym) }
    }

    /// Map an unused key code to `keysym`, answering the code the display picked.
    fn map_spare_keycode(&self, keysym: c_ulong) -> Result<u8, String> {
        let (mut min, mut max) = (0, 0);
        unsafe { (self.display_keycodes)(self.display, &mut min, &mut max) };
        if min == 0 || max < min {
            return Err("the display reported no key codes".to_owned());
        }
        let mut per_keycode = 0;
        let map = unsafe {
            (self.get_keyboard_mapping)(self.display, min, max - min + 1, &mut per_keycode)
        };
        if map.is_null() || per_keycode <= 0 {
            if !map.is_null() {
                unsafe { (self.free)(map.cast()) };
            }
            return Err("the display's keyboard mapping could not be read".to_owned());
        }
        let per = per_keycode as usize;
        let mut spare = None;
        for code in min..=max {
            let base = (code - min) as usize * per;
            let empty = (0..per).all(|index| unsafe { *map.add(base + index) } == 0);
            if empty {
                spare = Some(code);
                break;
            }
        }
        unsafe { (self.free)(map.cast()) };
        let Some(spare) = spare else {
            return Err("every key code on the display is in use".to_owned());
        };
        let mut symbols = vec![0 as c_ulong; per];
        symbols[0] = keysym;
        unsafe {
            (self.change_keyboard_mapping)(
                self.display,
                spare,
                per_keycode,
                symbols.as_mut_ptr(),
                1,
            );
            (self.sync)(self.display, 0);
        }
        let code = self.keycode(keysym);
        if code == 0 {
            return Err(format!(
                "mapping key code {spare} to keysym {keysym:#x} did not take"
            ));
        }
        Ok(code)
    }

    /// Give the window the keyboard, so the key events below go to its controllers.
    fn focus(&self) -> Result<(), String> {
        let window = self.window()?;
        // RevertToParent (2) is the focus the private display's only client wants.
        if unsafe { (self.set_input_focus)(self.display, window, 2, 0) } == 0 {
            return Err("XSetInputFocus refused the window".to_owned());
        }
        self.settle()
    }

    /// The size of the display's one client window, in points.
    fn window_size(&self) -> Result<(u32, u32), String> {
        self.geometry(self.window()?)
    }

    /// The largest top-level window on this display: the test's only client.
    fn window(&self) -> Result<c_ulong, String> {
        let root = unsafe { (self.default_root)(self.display) };
        let (mut root_return, mut parent_return) = (0, 0);
        let mut children = ptr::null_mut();
        let mut count = 0;
        if unsafe {
            (self.query_tree)(
                self.display,
                root,
                &mut root_return,
                &mut parent_return,
                &mut children,
                &mut count,
            )
        } == 0
        {
            return Err("XQueryTree refused the root window".to_owned());
        }
        let mut best: Option<(u32, u32, c_ulong)> = None;
        for index in 0..count {
            let window = unsafe { *children.add(index as usize) };
            let Ok((width, height)) = self.geometry(window) else {
                continue;
            };
            if width > 100
                && height > 100
                && best.is_none_or(|(best_width, best_height, _)| {
                    width.saturating_mul(height) > best_width.saturating_mul(best_height)
                })
            {
                best = Some((width, height, window));
            }
        }
        unsafe { (self.free)(children.cast()) };
        best.map(|(_, _, window)| window)
            .ok_or_else(|| "the display has no window larger than a decoration".to_owned())
    }

    /// One X window's width and height, in points.
    fn geometry(&self, window: c_ulong) -> Result<(u32, u32), String> {
        let (mut root, mut x, mut y) = (0, 0, 0);
        let (mut width, mut height) = (0, 0);
        let (mut border, mut depth) = (0, 0);
        if unsafe {
            (self.get_geometry)(
                self.display,
                window,
                &mut root,
                &mut x,
                &mut y,
                &mut width,
                &mut height,
                &mut border,
                &mut depth,
            )
        } == 0
        {
            return Err("XGetGeometry refused a window".to_owned());
        }
        Ok((width, height))
    }

    /// Flush the request and let the toolkit's loop see it before the next event.
    fn settle(&self) -> Result<(), String> {
        unsafe { (self.flush)(self.display) };
        sleep(INPUT_SETTLE);
        Ok(())
    }
}

impl Drop for XTest {
    fn drop(&mut self) {
        unsafe { (self.close_display)(self.display) };
    }
}

/// Read one function from a library, with the name in the error when it is absent.
fn symbol<T: Copy>(library: &Library, name: &[u8]) -> Result<T, String> {
    let printable = String::from_utf8_lossy(name);
    // SAFETY: the caller names the signature for each symbol; these are the X11 and
    // XTest functions the display's ABI defines with those signatures.
    unsafe { library.get::<T>(name) }
        .map(|symbol| *symbol)
        .map_err(|error| format!("the display library has no {printable}: {error}"))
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
        let named = env::var_os("ANANSI_XVFB").filter(|value| !value.is_empty());
        let program = named
            .clone()
            .map_or_else(|| PathBuf::from("Xvfb"), PathBuf::from);
        for number in FIRST_DISPLAY..=LAST_DISPLAY {
            let name = format!(":{number}");
            // A socket is the display the server left behind (a live one or a stale
            // one); either way this run does not own that number.
            if Path::new(&format!("/tmp/.X11-unix/X{number}")).exists() {
                continue;
            }
            let child = match Command::new(&program)
                .arg(&name)
                .args(["-screen", "0", "1400x1000x24", "-nolisten", "tcp"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(child) => child,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound && named.is_none() => {
                    return Ok(None);
                }
                Err(error) => {
                    return Err(format!(
                        "the X server `{}` could not be started: {error}",
                        program.display()
                    ));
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
        let probe =
            env::temp_dir().join(format!("anansi-windowed-probe-{}.png", std::process::id()));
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
        let path = env::temp_dir().join(format!("anansi-windowed-{}", std::process::id()));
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
        .with_file_name("anansi-window");
    let _ = fs::remove_file(&beside);
    let program = env!("CARGO_BIN_EXE_anansi-window");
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
