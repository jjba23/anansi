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
//! 7. two views in a split export their own accessibility trees from the AT-SPI bus --
//!    each tree carries the heading of its own page (skipped by name when the session
//!    has no accessibility bus; a `dbus-run-session` is enough);
//! 8. the pane shrinks and the widget follows it: the old area outside the new rectangle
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
use anansi_view::{Engine, EngineError, ImeEvent, LoadState, Rect, Scale, Size, ViewEvent, ViewId};
use serde_json::Value;

/// The variable that tells a re-run of this binary that it is the window's host.
const CHILD_MARKER: &str = "ANANSI_NATIVE_ENGINE_TEST_CHILD";

/// The view this test attaches, loads and types into.
const VIEW: ViewId = ViewId::new(1);

/// The second view in the split whose accessibility export must be its own.
const SECOND_VIEW: ViewId = ViewId::new(2);

/// The pane the page is first placed in.
const PANE: Rect = Rect::new(0, 0, Size::new(640, 480));

/// The second pane, beside the first, with room for both in the page area.
const SECOND_PANE: Rect = Rect::new(680, 0, Size::new(500, 400));

/// The pane after the resize: narrower and shorter, so a pixel can be inside one and
/// outside the other.
const SMALLER: Rect = Rect::new(0, 0, Size::new(320, 200));

/// The page the engine loads: a red body, a distinct heading and one field, no network.
const PAGE: &str = "data:text/html,<title>native</title>\
<body style='margin:0;background:%23ff0000'>\
<h1 style='color:white'>first heading</h1><input id=f></body>";

/// The second view's page: a blue body and its own heading, no network.
const SECOND_PAGE: &str = "data:text/html,<title>second</title>\
<body style='margin:0;background:%230000ff'><h1>second heading</h1></body>";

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
    check_skip_classification()?;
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
        // This test asks the AT-SPI bus for the two views' trees, so the child does not
        // inherit a parent's `NO_AT_BRIDGE=1`; a session with no accessibility bus still
        // prints its named skip from the child.
        .env_remove("NO_AT_BRIDGE")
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
    let stdout = String::from_utf8_lossy(&output.stdout);
    if !stdout.trim().is_empty() {
        print!("{stdout}");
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
    wait_for_view(&mut engine, VIEW, "native")?;

    // The pane's pixels: the page's red where the pane is, the page area's own dark
    // where it is not.
    let screen = Screen::new(&root);
    let inside = screen.wait_for(100, 100, Expected::Red)?;
    if !inside.is_page_red() {
        return Err(format!(
            "the page's red did not reach the pane: the pixel at (100, 100) is {inside:?}"
        ));
    }
    let outside = screen.wait_for(1000, 700, Expected::Dark)?;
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
    // An IME commit crosses the engine-control wire and reaches the pane's field
    // through the page's own input method context (M7-04, ADR-083).
    engine
        .ime(VIEW, &ImeEvent::commit("にほん"))
        .map_err(|error| format!("the engine refused the IME commit: {error}"))?;
    let deadline = Instant::now() + PATIENCE;
    let mut composed = String::new();
    while Instant::now() < deadline {
        composed = engine
            .evaluate(VIEW, "document.getElementById('f').value")
            .unwrap_or_default();
        if composed == "helloにほん" {
            break;
        }
        sleep(Duration::from_millis(50));
    }
    if composed != "helloにほん" {
        return Err(format!(
            "an IME commit did not reach the pane's field: it holds {composed:?}, expected \
             \"helloにほん\""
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
    let still_inside = screen.wait_for(100, 100, Expected::Red)?;
    if !still_inside.is_page_red() {
        return Err(format!(
            "the page left its smaller pane: the pixel at (100, 100) is {still_inside:?}"
        ));
    }
    let now_outside = screen.wait_for(500, 400, Expected::Dark)?;
    if now_outside.is_page_red() || now_outside.is_page_blue() {
        return Err(format!(
            "the widget did not follow the smaller pane: the pixel at (500, 400) is \
             {now_outside:?}"
        ));
    }

    // A split: two views, two pages with different headings, and each export carries
    // its own page and never the other's.
    engine
        .attach(SECOND_VIEW, SECOND_PANE, Scale::ONE)
        .map_err(|error| format!("the engine refused to attach the second view: {error}"))?;
    window.show(WindowState::new(
        ChromeState::mode_line("about:native", "native", LoadState::Finished),
        vec![
            Pane::new(VIEW, PANE, true),
            Pane::new(SECOND_VIEW, SECOND_PANE, false),
        ],
    ));
    sleep(Duration::from_millis(100));
    engine
        .navigate(SECOND_VIEW, SECOND_PAGE)
        .map_err(|error| format!("the engine refused to navigate the second view: {error}"))?;
    wait_for_view(&mut engine, SECOND_VIEW, "second")?;
    let second_inside = screen.wait_for(800, 100, Expected::Blue)?;
    if !second_inside.is_page_blue() {
        return Err(format!(
            "the second page's blue did not reach its pane: the pixel at (800, 100) is \
             {second_inside:?}"
        ));
    }
    if let Some(skip) = check_split_accessibility(&mut engine)? {
        println!("{skip}");
    }

    // Showing only the first view again hides the second view's wrapper, not just its
    // WebView: the pane it occupied is the page area's dark again.
    engine
        .set_view_rect(VIEW, SMALLER, Scale::ONE)
        .map_err(|error| format!("the engine refused the new rectangle: {error}"))?;
    window.show(state(SMALLER));
    let hidden_second = screen.wait_for(800, 100, Expected::Dark)?;
    if hidden_second.is_page_red() || hidden_second.is_page_blue() {
        return Err(format!(
            "hiding the second view left its page painted: the pixel at (800, 100) is \
             {hidden_second:?}"
        ));
    }

    engine
        .destroy(VIEW)
        .map_err(|error| format!("the engine refused to destroy the view: {error}"))?;
    engine
        .destroy(SECOND_VIEW)
        .map_err(|error| format!("the engine refused to destroy the second view: {error}"))?;
    root.keep();
    Ok(())
}

/// Wait until `view` reports a finished load and a page titled `title`.
fn wait_for_view(engine: &mut impl Engine, view: ViewId, title: &str) -> Result<(), String> {
    let deadline = Instant::now() + PATIENCE;
    let mut events: Vec<ViewEvent> = Vec::new();
    loop {
        engine.drain_events(&mut events);
        let finished = events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    view: event_view,
                    state: LoadState::Finished,
                    ..
                } if *event_view == view
            )
        });
        let titled = events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::TitleChanged { view: event_view, title: event_title }
                    if *event_view == view && event_title.as_str() == title
            )
        });
        if finished && titled {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "{view} never reported a finished load titled {title:?}; the events were \
                 {events:?}"
            ));
        }
        sleep(Duration::from_millis(50));
    }
}

/// One accessibility export, or the named skip when the session has no accessibility bus.
enum HeadingExport {
    /// A parsed tree carrying the heading the check asked for.
    Tree(Value),
    /// No accessibility bus is reachable from this session, with the reason.
    NoAccessibilityBus(String),
}

/// Ask `view` for its accessibility tree until it carries `heading`.
fn wait_for_heading(
    engine: &mut impl Engine,
    view: ViewId,
    heading: &str,
) -> Result<HeadingExport, String> {
    wait_for_heading_with(
        |view| engine.accessibility_tree(view),
        view,
        heading,
        PATIENCE,
    )
}

/// The polling half of [`wait_for_heading`], with the export call injected for the
/// skip-classification check.
fn wait_for_heading_with(
    mut export: impl FnMut(ViewId) -> Result<String, EngineError>,
    view: ViewId,
    heading: &str,
    patience: Duration,
) -> Result<HeadingExport, String> {
    let deadline = Instant::now() + patience;
    let mut last = String::from("no export was asked for");
    while Instant::now() < deadline {
        match export(view) {
            Ok(text) => match serde_json::from_str::<Value>(&text) {
                Ok(tree) => {
                    if tree_has(&tree, "heading", heading) {
                        return Ok(HeadingExport::Tree(tree));
                    }
                    last = format!("the export does not carry the heading {heading:?} yet: {text}");
                }
                Err(error) => last = format!("the export is not JSON: {error}"),
            },
            Err(error) => {
                let reason = error.to_string();
                if accessibility_bus_unavailable(&reason) {
                    return Ok(HeadingExport::NoAccessibilityBus(reason));
                }
                last = format!("the accessibility tree could not be read: {reason}");
            }
        }
        sleep(Duration::from_millis(100));
    }
    Err(format!(
        "{view}'s accessibility export never carried the heading {heading:?}: {last}"
    ))
}

/// Whether the error says this session has no usable accessibility bus.
///
/// Only the bus's absence is a skip; a missing application, missing view name, missing
/// WebKit page or a timeout on a present bus is the code's own failure.
fn accessibility_bus_unavailable(reason: &str) -> bool {
    reason.contains("no D-Bus session bus") || reason.contains("no accessibility bus service")
}

/// Check that only an absent session/accessibility bus is classified as a skip.
fn check_skip_classification() -> Result<(), String> {
    let no_session_bus = "the engine refused: this session has no D-Bus session bus, so the accessibility bus \
         cannot be reached: Could not connect";
    let no_a11y_service = "the engine refused: the session has no accessibility bus service \
         (org.a11y.Bus): The name org.a11y.Bus was not provided by any .service files";
    let no_application = "the engine refused: this process (pid 1) has no application on the \
         accessibility bus: the GTK accessibility bridge is not registered yet or is not \
         active";
    let no_view = "the engine refused: the accessibility bus has no view accessible named \
         \"anansi webkit view 1\": the view's page has not been published for assistive \
         technology yet";
    let get_address_timeout =
        "the engine refused: org.a11y.Bus.GetAddress on /org/a11y/bus failed: Timeout was reached";
    for (reason, expected) in [
        (no_session_bus, true),
        (no_a11y_service, true),
        (no_application, false),
        (no_view, false),
        (get_address_timeout, false),
    ] {
        if accessibility_bus_unavailable(reason) != expected {
            return Err(format!(
                "the skip classification disagrees about {reason:?}: expected skip={expected}"
            ));
        }
    }
    // A present accessibility bus whose application is missing must fail after its
    // patience runs out, never return the named skip.
    let failed = wait_for_heading_with(
        |_| {
            Err(EngineError::Refused {
                reason: no_application
                    .strip_prefix("the engine refused: ")
                    .unwrap_or(no_application)
                    .to_owned(),
            })
        },
        VIEW,
        "first heading",
        Duration::from_millis(30),
    );
    match failed {
        Err(reason) if reason.contains("has no application on the accessibility bus") => Ok(()),
        Err(reason) => Err(format!(
            "a present bus with no registered application failed for the wrong reason: {reason}"
        )),
        Ok(HeadingExport::NoAccessibilityBus(reason)) => Err(format!(
            "a present bus with no registered application was skipped: {reason}"
        )),
        Ok(HeadingExport::Tree(_)) => {
            Err("a failing export unexpectedly returned a tree".to_owned())
        }
    }
}

/// Every node of an accessibility export, depth first.
fn flatten(tree: &Value) -> Vec<&Value> {
    let mut nodes = vec![tree];
    if let Some(children) = tree
        .get("children")
        .and_then(|children| children.as_array())
    {
        for child in children {
            nodes.extend(flatten(child));
        }
    }
    nodes
}

/// Whether an accessibility export has a node with this role and this name.
fn tree_has(tree: &Value, role: &str, name: &str) -> bool {
    flatten(tree).into_iter().any(|node| {
        node.get("name").and_then(Value::as_str) == Some(name)
            && node
                .get("role")
                .and_then(Value::as_str)
                .is_some_and(|node_role| node_role.contains(role))
    })
}

/// Check both split panes' accessibility exports, or return a named skip.
fn check_split_accessibility(engine: &mut impl Engine) -> Result<Option<String>, String> {
    let first = match wait_for_heading(engine, VIEW, "first heading")? {
        HeadingExport::Tree(tree) => tree,
        HeadingExport::NoAccessibilityBus(reason) => return Ok(Some(skip(&reason))),
    };
    let second = match wait_for_heading(engine, SECOND_VIEW, "second heading")? {
        HeadingExport::Tree(tree) => tree,
        HeadingExport::NoAccessibilityBus(reason) => return Ok(Some(skip(&reason))),
    };
    for (label, tree) in [("first", &first), ("second", &second)] {
        if tree.get("source").and_then(Value::as_str) != Some("at-spi") {
            return Err(format!(
                "the {label} pane's accessibility export does not say it came from AT-SPI: {tree}"
            ));
        }
        if tree.get("truncated").and_then(Value::as_bool) != Some(false) {
            return Err(format!(
                "the {label} pane's accessibility export is truncated: {tree}"
            ));
        }
    }
    if tree_has(&first, "heading", "second heading") {
        return Err(format!(
            "the first pane's accessibility export carried the second pane's heading: {first}"
        ));
    }
    if tree_has(&second, "heading", "first heading") {
        return Err(format!(
            "the second pane's accessibility export carried the first pane's heading: {second}"
        ));
    }
    Ok(None)
}

/// The named skip when the session has no accessibility bus.
fn skip(reason: &str) -> String {
    format!(
        "native engine accessibility test skipped: this session has no accessibility bus \
         ({reason}); run the test under `dbus-run-session` to check the split's exports"
    )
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

    /// Whether this is the second test page's blue, with room for the toolkit's shading.
    fn is_page_blue(self) -> bool {
        self.blue > 180 && self.red < 80 && self.green < 80
    }
}

/// The colour a pixel is expected to settle on.
#[derive(Clone, Copy, Debug)]
enum Expected {
    /// One of the test pages' red.
    Red,
    /// The second test page's blue.
    Blue,
    /// The page area's dark: neither page colour.
    Dark,
}

impl Expected {
    /// Whether `pixel` is this colour.
    fn matches(self, pixel: Pixel) -> bool {
        match self {
            Self::Red => pixel.is_page_red(),
            Self::Blue => pixel.is_page_blue(),
            Self::Dark => !pixel.is_page_red() && !pixel.is_page_blue(),
        }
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
    fn wait_for(&self, x: u32, y: u32, expected: Expected) -> Result<Pixel, String> {
        let deadline = Instant::now() + PATIENCE;
        loop {
            let pixel = self.pixel(x, y)?;
            if expected.matches(pixel) || Instant::now() >= deadline {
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
