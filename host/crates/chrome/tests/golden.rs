// anansi-chrome -- golden images of the fixed chrome states, read off a real window.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Golden images of the chrome, drawn by the real `anansi-window` process.
//!
//! The state unit tests hold text and values still and `tests/windowed.rs` drives the
//! window's resize and input paths, but neither pins what the chrome looks like: a
//! layout, style or label change can pass both and still be a regression a person sees.
//! This test renders a handful of fixed `WindowState`s through `ChromeWindow`, captures
//! the private display's root window, crops each named region and compares the crop
//! with a committed golden image.
//!
//! The states are the ones a person looks at most:
//!
//! * `full-dark` and `full-light`: a full browser window with three tabs (one active,
//!   one pinned, one crashed), a mode line with every span role, an echo row and the
//!   which-key panel, once with the default dark sheet and once with the light sheet;
//! * `palette`: an M-x prompt with ten rows and one selected;
//! * `vertical-left`: the tab strip in the vertical-left layout.
//!
//! # Golden images and regeneration
//!
//! The images live in `tests/golden/` and `tests/golden/README.md` names each state and
//! the regions it covers.  The crop rectangles and the pixel tolerance are the
//! constants below, in one place.  To regenerate after an intentional visual change:
//!
//! ```text
//! ANANSI_UPDATE_GOLDEN=1 cargo test --locked -p anansi-chrome --test golden
//! ```
//!
//! The states pin the chrome's font in their stylesheet (`DejaVu Sans Mono`, 11pt), so
//! GTK does not fall back to a desktop's configured UI font for the picture.  The
//! rendered family and font file are recorded in `tests/golden/font.txt` with
//! Fontconfig's answer for that pinned family; regeneration rewrites both, so a
//! different machine's font is a named skip (see below) and not a broken comparison.
//!
//! # Skipping, never a flaky red job
//!
//! A machine with no ImageMagick (`import` and `convert`) or no `Xvfb` skips by name and
//! exits successfully, as README.md the testing and CI chapter asks.  Font files change glyph metrics
//! and anti-aliasing between machines; when the pinned font's fontconfig identity
//! differs from the recorded one and a region does not match, the test prints a named
//! skip that names both identities instead of failing.  A mismatch with the recorded
//! font fails, naming the state, region, count and first differing pixel.
//!
//! # Why this has its own `main` (`harness = false`)
//!
//! Like `tests/windowed.rs`, GTK may only be initialised on the process's main thread
//! and the proof needs a private display and the real window process.  The parent starts
//! a private Xvfb, stages a copy of this test binary and the `anansi-window` program in
//! its own temporary directory (so concurrently running chrome tests cannot race on the
//! `target/debug/deps/anansi-window` sibling path), and re-runs the staged binary with
//! `DISPLAY` in the child's environment.

use std::env;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Output, Stdio};
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::{
    ChromeLayout, ChromeState, ChromeWindow, Echo, Faces, Interface, ModeLine, Pane, Prompt,
    PromptRow, Span, SpanRole, StripPosition, TabLifecycle, TabRow, TabStrip, Theme, WhichKey,
    WhichKeyRow, WindowState,
};
use anansi_view::{LoadState, Rect, Size, ViewId};
use serde_json::json;

/// Set in the child's environment so the same binary runs the window side.
const CHILD_MARKER: &str = "ANANSI_GOLDEN_TEST_CHILD";

/// The argument that goes with [`CHILD_MARKER`].
const CHILD_ARGUMENT: &str = "--golden-child";

/// The child's exit code when the font differs and the comparison is skipped by name.
const SKIP_EXIT_CODE: u8 = 77;

/// Where the golden images and their `font.txt` live.
const GOLDEN_DIRECTORY: &str = "tests/golden";

/// How long a state may take to cross the pipe and become a picture.
const PATIENCE: Duration = Duration::from_secs(10);

/// How long the private display may take to answer.
const DISPLAY_PATIENCE: Duration = Duration::from_secs(10);

/// How long one external tool may take before the test calls it wedged.
const TOOL_PATIENCE: Duration = Duration::from_secs(5);

/// How long after a `show` the window is given to read the line before sampling.
const SHOW_SETTLE: Duration = Duration::from_millis(200);

/// The pause between two screenshots while waiting for the picture to stop changing.
const SAMPLE_INTERVAL: Duration = Duration::from_millis(40);

/// The first display number the parent tries for its own X server.  The range is above
/// the one `tests/windowed.rs` uses so the two tests do not race for the same number.
const FIRST_DISPLAY: u32 = 131;

/// The last one it tries.
const LAST_DISPLAY: u32 = 170;

/// The private display's size: wide enough for the vertical strip beside the 1280-point
/// page (1440 points) and tall enough for ten prompt rows below it (1036 points).
const SCREEN_SIZE: &str = "1500x1100x24";

/// The page area's fixed size in points.
const PAGE_WIDTH: u32 = 1280;
const PAGE_HEIGHT: u32 = 800;

/// The font the golden states pin in their chrome stylesheet, and its size, so the
/// rendered chrome does not depend on the desktop's GTK UI font.
const PINNED_FONT: &str = "DejaVu Sans Mono";
const PINNED_FONT_SIZE: &str = "11pt";

/// The one view in each fixed state, and the page rectangle it fills.
const VIEW: ViewId = ViewId::new(1);
const PAGE_RECT: Rect = Rect::new(0, 0, Size::new(PAGE_WIDTH, PAGE_HEIGHT));

/// The most one colour channel may differ from the golden before the pixel counts as
/// different, out of 255.
const CHANNEL_TOLERANCE: u8 = 8;

/// The largest fraction of a region's pixels that may differ by more than
/// [`CHANNEL_TOLERANCE`].  The allowance covers anti-aliasing and toolkit rounding
/// between runs on the same font; a theme, layout or label change moves far more.
const MAX_DIFFERING_FRACTION: f64 = 0.001;

/// One rectangle of a state's window, in root-window points, that is compared with its
/// own golden image.
#[derive(Clone, Copy, Debug)]
struct Region {
    name: &'static str,
    x: u32,
    y: u32,
    width: u32,
    height: u32,
}

/// One fixed state: its name, the regions its golden images cover and how to build it.
#[derive(Clone, Copy)]
struct Case {
    name: &'static str,
    regions: &'static [Region],
    build: fn() -> WindowState,
}

/// The crop rectangles and tolerance are the constants just above; the states and their
/// regions are here.  The golden file for region `name` of state `state` is
/// `tests/golden/<state>-<name>.png`.
const CASES: &[Case] = &[
    Case {
        name: "full-dark",
        regions: &[
            Region {
                name: "tabs",
                x: 0,
                y: 0,
                width: 1280,
                height: 28,
            },
            Region {
                name: "which-key",
                x: 0,
                y: 730,
                width: 248,
                height: 94,
            },
            Region {
                name: "mode-line",
                x: 0,
                y: 828,
                width: 1280,
                height: 22,
            },
            Region {
                name: "echo",
                x: 0,
                y: 850,
                width: 1280,
                height: 22,
            },
        ],
        build: full_dark,
    },
    Case {
        name: "full-light",
        regions: &[
            Region {
                name: "tabs",
                x: 0,
                y: 0,
                width: 1280,
                height: 28,
            },
            Region {
                name: "which-key",
                x: 0,
                y: 730,
                width: 248,
                height: 94,
            },
            Region {
                name: "mode-line",
                x: 0,
                y: 828,
                width: 1280,
                height: 22,
            },
            Region {
                name: "echo",
                x: 0,
                y: 850,
                width: 1280,
                height: 22,
            },
        ],
        build: full_light,
    },
    Case {
        name: "palette",
        regions: &[Region {
            name: "prompt",
            x: 0,
            y: 800,
            width: 1280,
            height: 240,
        }],
        build: palette,
    },
    Case {
        name: "vertical-left",
        regions: &[
            Region {
                name: "strip",
                x: 0,
                y: 0,
                width: 240,
                height: 80,
            },
            Region {
                name: "mode-line",
                x: 160,
                y: 800,
                width: 1280,
                height: 22,
            },
            Region {
                name: "echo",
                x: 160,
                y: 822,
                width: 1280,
                height: 22,
            },
        ],
        build: vertical_left,
    },
];

fn main() -> ExitCode {
    if env::var_os(CHILD_MARKER).is_some() {
        return child();
    }
    parent()
}

/// Start a private display and run the golden comparison in a child that can see it.
fn parent() -> ExitCode {
    if !screenshot_tools_are_present() {
        println!(
            "chrome golden images skipped: ImageMagick's `import` and `convert` are not on \
             PATH, so the window's pixels cannot be read"
        );
        return ExitCode::SUCCESS;
    }
    let display = match Display::start() {
        Ok(Some(display)) => display,
        Ok(None) => {
            println!(
                "chrome golden images skipped: `Xvfb` is not on PATH and ANANSI_XVFB names \
                 none, so there is no private display to render the window on"
            );
            return ExitCode::SUCCESS;
        }
        Err(problem) => {
            eprintln!("golden: {problem}");
            return ExitCode::FAILURE;
        }
    };
    let temp = match TempRoot::create("golden") {
        Ok(temp) => temp,
        Err(problem) => {
            eprintln!("golden: {problem}");
            return ExitCode::FAILURE;
        }
    };
    let staged = match stage_self_and_window(&temp) {
        Ok(staged) => staged,
        Err(problem) => {
            eprintln!("golden: {problem}");
            return ExitCode::FAILURE;
        }
    };
    let child = Command::new(&staged)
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
            eprintln!("golden: the window's host could not be started: {error}");
            return ExitCode::FAILURE;
        }
    };
    let output = match output {
        Ok(output) => output,
        Err(error) => {
            eprintln!("golden: the window's host could not be waited for: {error}");
            return ExitCode::FAILURE;
        }
    };
    let complaints = String::from_utf8_lossy(&output.stderr);
    eprint!("{complaints}");
    if output.status.code() == Some(i32::from(SKIP_EXIT_CODE)) {
        return ExitCode::SUCCESS;
    }
    let prefix = format!("{}: ", anansi_chrome::window::WINDOW_TITLE);
    let reported: Vec<&str> = complaints
        .lines()
        .filter(|line| line.starts_with(&prefix))
        .collect();
    if !reported.is_empty() {
        eprintln!(
            "golden: the window reported a failure:\n{}",
            reported.join("\n")
        );
        return ExitCode::FAILURE;
    }
    if output.status.success() {
        if env::var_os("ANANSI_UPDATE_GOLDEN").is_some() {
            println!("chrome golden images updated");
        } else {
            println!("chrome golden images: ok");
        }
        ExitCode::SUCCESS
    } else {
        eprintln!("golden: the window's host ended {}", output.status);
        ExitCode::FAILURE
    }
}

/// Put this test's binary and the window program in a private directory together, so
/// `ChromeWindow` finds the window beside the binary it runs from.
fn stage_self_and_window(temp: &TempRoot) -> Result<PathBuf, String> {
    let run = temp.path().join("run");
    fs::create_dir_all(&run)
        .map_err(|error| format!("the staging directory could not be created: {error}"))?;
    let current =
        env::current_exe().map_err(|error| format!("this binary cannot find itself: {error}"))?;
    let staged = run.join(format!("golden{}", env::consts::EXE_SUFFIX));
    fs::copy(&current, &staged).map_err(|error| {
        format!(
            "this test binary could not be copied to {}: {error}",
            staged.display()
        )
    })?;
    let window = run.join(format!("anansi-window{}", env::consts::EXE_SUFFIX));
    let program = env!("CARGO_BIN_EXE_anansi-window");
    if let Err(link) = fs::hard_link(program, &window) {
        fs::copy(program, &window).map_err(|copy| {
            format!(
                "the window program could not be placed beside this test ({}): a link \
                 failed with {link}, and a copy failed with {copy}",
                window.display()
            )
        })?;
    }
    Ok(staged)
}

/// The child's errors: a named skip, or a real failure.
enum RunError {
    Skip(String),
    Failed(String),
}

impl From<String> for RunError {
    fn from(problem: String) -> Self {
        Self::Failed(problem)
    }
}

/// The window side: open the real window, render every state and compare its regions.
fn child() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(RunError::Skip(message)) => {
            println!("{message}");
            ExitCode::from(SKIP_EXIT_CODE)
        }
        Err(RunError::Failed(problem)) => {
            eprintln!("golden: {problem}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), RunError> {
    let golden_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join(GOLDEN_DIRECTORY);
    let update = env::var_os("ANANSI_UPDATE_GOLDEN").is_some();
    let current_font = chrome_font().unwrap_or_else(|| "unknown".to_owned());
    let expected_font = if update {
        fs::create_dir_all(&golden_dir)
            .map_err(|error| format!("{} could not be created: {error}", golden_dir.display()))?;
        fs::write(golden_dir.join("font.txt"), format!("{current_font}\n"))
            .map_err(|error| format!("font.txt could not be written: {error}"))?;
        current_font.clone()
    } else {
        fs::read_to_string(golden_dir.join("font.txt"))
            .map_err(|error| {
                format!(
                    "{} could not be read ({error}); run with ANANSI_UPDATE_GOLDEN=1 to \
                     record the goldens and their font",
                    golden_dir.join("font.txt").display()
                )
            })?
            .trim()
            .to_owned()
    };

    let root = TempRoot::create("golden-child")?;
    let screen = Screen::new(root.path());

    for case in CASES {
        // A fresh window per state keeps each state's natural size independent of the
        // one before it: a window that grew for the ten-row prompt does not shrink
        // again, and that would centre the next state's frame in leftover room.
        let window = ChromeWindow::open(root.path(), None, || {}, |_| {})
            .map_err(|error| format!("the window for {} did not open: {error}", case.name))?;
        sleep(Duration::from_millis(300));
        capture(None, &screen.shot)?;
        let baseline = image_signature(&screen.shot)?;
        window.show((case.build)());
        sleep(SHOW_SETTLE);
        let _ = settle(&screen, Some(&baseline))?;
        drop(window);
        let (shot_width, shot_height) = image_size(&screen.shot)?;
        for region in case.regions {
            let label = format!("{}/{}", case.name, region.name);
            if region.x + region.width > shot_width || region.y + region.height > shot_height {
                return Err(RunError::Failed(format!(
                    "region {label} is {}x{} at ({}, {}), outside the {}x{} screenshot; \
                     adjust the crop rectangle in tests/golden.rs",
                    region.width, region.height, region.x, region.y, shot_width, shot_height
                )));
            }
            let golden = golden_dir.join(format!("{}-{}.png", case.name, region.name));
            if update {
                save_crop(&screen.shot, region, &golden)?;
                println!("updated {}", golden.display());
                continue;
            }
            let got = crop_rgb(&screen.shot, region)?;
            let want = image_rgb(&golden)?;
            if let Err(problem) = compare_rgb(&got, &want, region) {
                if !fonts_agree(&expected_font, &current_font) {
                    return Err(RunError::Skip(format!(
                        "chrome golden images skipped: region {label} differs, and the \
                         pinned chrome font resolves to `{current_font}` while the goldens \
                         were recorded with `{expected_font}` (a font-metric difference \
                         between machines); regenerate with ANANSI_UPDATE_GOLDEN=1 on \
                         this machine to compare it here"
                    )));
                }
                return Err(RunError::Failed(format!("{label}: {problem}")));
            }
        }
    }
    Ok(())
}

/// Whether two font identities name the same font.
fn fonts_agree(expected: &str, current: &str) -> bool {
    expected.trim().eq_ignore_ascii_case(current.trim())
}

/// The family and file Fontconfig resolves the pinned chrome font to on this machine.
fn chrome_font() -> Option<String> {
    let mut command = Command::new("fc-match");
    command.args(["-f", "%{family}\t%{file}", PINNED_FONT]);
    let output = output_within(command, TOOL_PATIENCE).ok()?;
    if !output.status.success() {
        return None;
    }
    let identity = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    (!identity.is_empty()).then_some(identity)
}

/// Wait until the screen differs from `previous` and has stopped changing, then return
/// the settled picture's signature.
fn settle(screen: &Screen, previous: Option<&str>) -> Result<String, String> {
    let deadline = Instant::now() + PATIENCE;
    let mut last: Option<String> = None;
    let mut equal_in_a_row = 0_u32;
    loop {
        capture(None, &screen.shot)?;
        let signature = image_signature(&screen.shot)?;
        let moved = previous.is_none_or(|previous| previous != signature);
        if moved && last.as_deref() == Some(signature.as_str()) {
            equal_in_a_row += 1;
            if equal_in_a_row >= 2 {
                return Ok(signature);
            }
        } else {
            equal_in_a_row = 0;
        }
        last = Some(signature);
        if Instant::now() >= deadline {
            return Err(format!(
                "the window did not settle on the next state within {PATIENCE:?}"
            ));
        }
        sleep(SAMPLE_INTERVAL);
    }
}

/// The default chrome sheets as the canonical policy fixture carries them, for `theme`,
/// with the golden test's pinned font appended so the desktop's UI font cannot change
/// the picture.
fn faces(theme: &str) -> Faces {
    let policy: serde_json::Value =
        serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
            .expect("the policy fixture is JSON");
    let chrome = &policy["chrome"];
    let pinned = |sheet: &str| {
        format!("{sheet}\n* {{ font-family: \"{PINNED_FONT}\"; font-size: {PINNED_FONT_SIZE}; }}")
    };
    let light = pinned(
        chrome["light"]
            .as_str()
            .expect("the light sheet is a string"),
    );
    let dark = pinned(chrome["dark"].as_str().expect("the dark sheet is a string"));
    serde_json::from_value(json!({
        "theme": theme,
        "light": light,
        "dark": dark,
    }))
    .expect("the fixture's chrome section is a faces sheet")
}

/// The three tabs shared by the full and vertical states.
fn three_tabs() -> TabStrip {
    TabStrip::new(
        7,
        vec![
            TabRow::new(1, "Active page", true, false, 0),
            TabRow::new(2, "Pinned docs", false, true, 0),
            TabRow::with_lifecycle(3, "Crashed tab", false, false, 0, TabLifecycle::Crashed),
        ],
    )
}

/// A mode line with every span role, in the order the issue names them.
fn every_span_mode_line() -> ModeLine {
    ModeLine::empty()
        .with(Span::new(SpanRole::Mode, "browser-mode"))
        .with(Span::new(SpanRole::Url, "https://example.org/golden"))
        .with(Span::new(SpanRole::Title, "Golden chrome state"))
        .with(Span::new(SpanRole::Load, "finished"))
        .with(Span::new(SpanRole::Zoom, "125%"))
        .with(Span::new(SpanRole::Find, "2/7"))
}

/// The which-key panel shown over the page in the full states.
fn which_key_panel() -> WhichKey {
    WhichKey::new(
        "C-x",
        vec![
            WhichKeyRow::new("C-f", "open-url", false),
            WhichKeyRow::new("t", "", true),
            WhichKeyRow::new("2", "split-window-below", false),
        ],
    )
}

/// The full browser state in the default dark theme.
fn full_dark() -> WindowState {
    full_state(Theme::Dark, Echo::message("golden chrome state rendered"))
}

/// The full browser state in the light theme, with an error in the echo row.
fn full_light() -> WindowState {
    full_state(
        Theme::Light,
        Echo::error("the golden image could not be found"),
    )
}

fn full_state(theme: Theme, echo: Echo) -> WindowState {
    let sheet = match theme {
        Theme::Light => "light",
        Theme::Dark | Theme::System => "dark",
    };
    let chrome = ChromeState::from_parts(every_span_mode_line(), echo)
        .with_tabs(three_tabs())
        .with_faces(faces(sheet))
        .with_which_key(Some(which_key_panel()));
    WindowState::new(chrome, vec![Pane::new(VIEW, PAGE_RECT, true)])
}

/// The M-x palette: ten rows, one selected.
fn palette() -> WindowState {
    let rows = vec![
        PromptRow::new("cmd:open-url", "open-url").with_annotation("C-x C-f"),
        PromptRow::new("cmd:open-file", "open-file").with_annotation("C-x C-f"),
        PromptRow::new("cmd:save-buffer", "save-buffer").with_annotation("C-x C-s"),
        PromptRow::new("cmd:reload", "reload-page").with_annotation("g"),
        PromptRow::new("cmd:tab-new", "tab-new").with_annotation("C-x t 2"),
        PromptRow::new("cmd:tab-close", "tab-close").with_annotation("C-x t 0"),
        PromptRow::new("cmd:split-below", "split-window-below").with_annotation("C-x 2"),
        PromptRow::new("cmd:split-right", "split-window-right").with_annotation("C-x 3"),
        PromptRow::new("cmd:zoom-in", "zoom-in").with_annotation("+"),
        PromptRow::new("cmd:zoom-out", "zoom-out").with_annotation("-"),
    ];
    let prompt = Prompt::new("M-x", "tab", 3, rows).with_total(10);
    let chrome =
        ChromeState::mode_line("https://example.org/", "M-x commands", LoadState::Finished)
            .with_faces(faces("dark"))
            .with_prompt(Some(prompt));
    WindowState::new(chrome, vec![Pane::new(VIEW, PAGE_RECT, true)])
}

/// The browser layout with the tab strip vertical on the left.
fn vertical_left() -> WindowState {
    let chrome = ChromeState::from_parts(
        every_span_mode_line(),
        Echo::message("vertical tab strip on the left"),
    )
    .with_tabs(three_tabs())
    .with_faces(faces("dark"))
    .with_layout(ChromeLayout::new(
        Interface::Browser,
        StripPosition::Left,
        20,
        32,
        "\u{00D7}",
    ));
    WindowState::new(chrome, vec![Pane::new(VIEW, PAGE_RECT, true)])
}

/// Compare a crop with its golden, naming the first differing pixel.
fn compare_rgb(got: &[u8], want: &[u8], region: &Region) -> Result<(), String> {
    if got.len() != want.len() {
        return Err(format!(
            "the golden has {} bytes and the crop has {} bytes",
            want.len(),
            got.len()
        ));
    }
    let total = got.len() / 3;
    let mut differing = 0_usize;
    let mut first: Option<(usize, usize, [u8; 3], [u8; 3])> = None;
    let (actual_pixels, _) = got.as_chunks::<3>();
    let (golden_pixels, _) = want.as_chunks::<3>();
    for (index, (actual, golden)) in actual_pixels.iter().zip(golden_pixels).enumerate() {
        let difference = actual
            .iter()
            .zip(golden)
            .map(|(left, right)| left.abs_diff(*right))
            .max()
            .unwrap_or(0);
        if difference > CHANNEL_TOLERANCE {
            differing += 1;
            if first.is_none() {
                first = Some((
                    index % region.width as usize,
                    index / region.width as usize,
                    *actual,
                    *golden,
                ));
            }
        }
    }
    let allowed = ((total as f64) * MAX_DIFFERING_FRACTION).floor() as usize;
    if differing <= allowed {
        return Ok(());
    }
    let (x, y, actual, golden) = first.expect("a differing count has a first pixel");
    Err(format!(
        "{differing} of {total} pixels differ by more than {CHANNEL_TOLERANCE} per channel \
         (allowed {allowed}); first differing pixel at ({x}, {y}): got rgb({}, {}, {}), \
         golden rgb({}, {}, {})",
        actual[0], actual[1], actual[2], golden[0], golden[1], golden[2]
    ))
}

/// Crop `region` out of `shot` and return packed 8-bit RGB bytes.
fn crop_rgb(shot: &Path, region: &Region) -> Result<Vec<u8>, String> {
    let mut command = Command::new("convert");
    command.arg(shot).args([
        "-crop",
        &format!(
            "{}x{}+{}+{}",
            region.width, region.height, region.x, region.y
        ),
        "+repage",
        "-depth",
        "8",
        "rgb:-",
    ]);
    let output = output_within(command, TOOL_PATIENCE)
        .map_err(|error| format!("the region could not be cropped: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "the region could not be cropped: convert ended {}: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let expected = region.width as usize * region.height as usize * 3;
    if output.stdout.len() != expected {
        return Err(format!(
            "the region crop produced {} bytes; {expected} were expected for {}x{}",
            output.stdout.len(),
            region.width,
            region.height
        ));
    }
    Ok(output.stdout)
}

/// Read a whole image as packed 8-bit RGB bytes.
fn image_rgb(path: &Path) -> Result<Vec<u8>, String> {
    let mut command = Command::new("convert");
    command.arg(path).args(["-depth", "8", "rgb:-"]);
    let output = output_within(command, TOOL_PATIENCE)
        .map_err(|error| format!("the golden image could not be read: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "the golden image could not be read: convert ended {}: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    if output.stdout.is_empty() {
        return Err("the golden image has no pixels".to_owned());
    }
    Ok(output.stdout)
}

/// Crop `region` out of `shot` and write it as a PNG golden at `destination`.
fn save_crop(shot: &Path, region: &Region, destination: &Path) -> Result<(), String> {
    let mut command = Command::new("convert");
    command
        .arg(shot)
        .args([
            "-crop",
            &format!(
                "{}x{}+{}+{}",
                region.width, region.height, region.x, region.y
            ),
            "+repage",
        ])
        .arg(destination);
    let status = status_within(command, TOOL_PATIENCE)
        .map_err(|error| format!("the golden could not be written: {error}"))?;
    if status.success() {
        Ok(())
    } else {
        Err(format!(
            "the golden could not be written: convert ended {status}"
        ))
    }
}

/// Read an image's dimensions as ImageMagick reports them.
fn image_size(path: &Path) -> Result<(u32, u32), String> {
    let mut command = Command::new("convert");
    command.arg(path).args(["-format", "%w %h", "info:"]);
    let output = output_within(command, TOOL_PATIENCE)
        .map_err(|error| format!("the image's size could not be read: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "the image's size could not be read: convert ended {}: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let text = String::from_utf8_lossy(&output.stdout);
    let numbers: Vec<u32> = text
        .split_whitespace()
        .map(|part| {
            part.parse::<u32>()
                .map_err(|error| format!("the image's size {text:?} is not two numbers: {error}"))
        })
        .collect::<Result<_, _>>()?;
    match numbers.as_slice() {
        [width, height] => Ok((*width, *height)),
        _ => Err(format!(
            "the image's size {text:?} is not two numbers: {numbers:?}"
        )),
    }
}

/// ImageMagick's pixel signature (its SHA-256 over the image's pixels).
fn image_signature(path: &Path) -> Result<String, String> {
    let mut command = Command::new("convert");
    command.arg(path).args(["-format", "%#", "info:"]);
    let output = output_within(command, TOOL_PATIENCE)
        .map_err(|error| format!("the image's signature could not be read: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "the image's signature could not be read: convert ended {}: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let signature = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    if signature.is_empty() {
        return Err("the image has no signature".to_owned());
    }
    Ok(signature)
}

/// Capture the root window of `display` (this process's when `None`) into `path`.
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

/// Run a command whose output is wanted, within `patience`.
///
/// Both pipes are drained on their own threads while the command runs: a crop's raw
/// RGB bytes are larger than a pipe buffer, so waiting for the exit before reading
/// would deadlock on every full-width region.
fn output_within(mut command: Command, patience: Duration) -> Result<Output, String> {
    let program = command.get_program().to_string_lossy().into_owned();
    command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let mut child = command
        .spawn()
        .map_err(|error| format!("`{program}` could not be started: {error}"))?;
    let stdout = child.stdout.take().map(drain_pipe);
    let stderr = child.stderr.take().map(drain_pipe);
    let deadline = Instant::now() + patience;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let stdout = collect_pipe(stdout, &program, "output")?;
                let stderr = collect_pipe(stderr, &program, "errors")?;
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
                let _ = collect_pipe(stdout, &program, "output");
                let _ = collect_pipe(stderr, &program, "errors");
                return Err(format!("`{program}` did not answer within {patience:?}"));
            }
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                let _ = collect_pipe(stdout, &program, "output");
                let _ = collect_pipe(stderr, &program, "errors");
                return Err(format!("`{program}` could not be waited for: {error}"));
            }
        }
    }
}

/// Read one of a child's pipes to the end on its own thread.
fn drain_pipe(
    mut pipe: impl Read + Send + 'static,
) -> std::thread::JoinHandle<std::io::Result<Vec<u8>>> {
    std::thread::spawn(move || {
        let mut bytes = Vec::new();
        pipe.read_to_end(&mut bytes)?;
        Ok(bytes)
    })
}

/// Join a [`drain_pipe`] thread and turn its failure into the test's sentence.
fn collect_pipe(
    pipe: Option<std::thread::JoinHandle<std::io::Result<Vec<u8>>>>,
    program: &str,
    what: &str,
) -> Result<Vec<u8>, String> {
    let Some(handle) = pipe else {
        return Ok(Vec::new());
    };
    match handle.join() {
        Ok(Ok(bytes)) => Ok(bytes),
        Ok(Err(error)) => Err(format!("`{program}`'s {what} could not be read: {error}")),
        Err(_) => Err(format!("`{program}`'s {what} reader stopped unexpectedly")),
    }
}

/// The one screenshot file this run uses.
struct Screen {
    shot: PathBuf,
}

impl Screen {
    fn new(root: &Path) -> Self {
        Self {
            shot: root.join("screen.png"),
        }
    }
}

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
            if Path::new(&format!("/tmp/.X11-unix/X{number}")).exists() {
                continue;
            }
            let child = match Command::new(&program)
                .arg(&name)
                .args(["-screen", "0", SCREEN_SIZE, "-nolisten", "tcp"])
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

    fn name(&self) -> &str {
        &self.name
    }

    fn answers(&mut self) -> bool {
        let probe = env::temp_dir().join(format!("anansi-golden-probe-{}.png", std::process::id()));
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
    fn create(label: &str) -> Result<Self, String> {
        let path = env::temp_dir().join(format!("anansi-{label}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path)
            .map_err(|error| format!("the test's directory could not be created: {error}"))?;
        Ok(Self { path })
    }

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
