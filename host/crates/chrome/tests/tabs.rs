// anansi-chrome -- the tab strip, allocated by GTK above the page.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The horizontal strip's one visual contract, proved with real GTK widgets: the
//! strip is allocated above the page, and the active row is mapped with a
//! non-empty allocation.  `tests/native.rs` proves the row's text and the missing
//! toolkit; this test proves the title row is actually on the window, above the
//! page area, and that the row the core marked active is one of the labels GTK
//! lays out.
//!
//! It is a `harness = false` binary because GTK must be initialised on the
//! process's main thread, and libtest runs each test on a thread it spawns.  A
//! display is required only for this check: when neither `DISPLAY` nor
//! `WAYLAND_DISPLAY` names one, the binary re-runs itself under `xvfb-run` when
//! that is available, and otherwise prints a named skip and exits successfully.
//! A display that is named but cannot be initialised is retried under Xvfb when
//! both `xvfb-run` and `Xvfb` are runnable; when no fallback exists it is the
//! same named skip, because the machine has no usable screen.  GTK failing on
//! the private Xvfb itself is a failure: a display was supplied.

use std::cell::Cell;
use std::env;
use std::process::{Command, ExitCode, Stdio};
use std::rc::Rc;
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::{
    ChromeBackend, ChromeState, NativeChrome, Prompt, PromptAnchor, PromptRow, TabRow, TabStrip,
};
use anansi_view::LoadState;
use gtk::prelude::*;
use gtk4 as gtk;

/// A page area large enough that the strip gets its natural height above it.
const PAGE_WIDTH: i32 = 640;
const PAGE_HEIGHT: i32 = 480;

/// The row title the active label must carry.
const ACTIVE_TITLE: &str = "Active";

/// The CSS class the active row carries.
const ACTIVE_CLASS: &str = "anansi-tab-active";

/// How long GTK may take to map and allocate the window.
const SETTLE_PATIENCE: Duration = Duration::from_secs(10);

/// How long `xvfb-run` may take to run the child before the test calls it wedged.
const XVFB_PATIENCE: Duration = Duration::from_secs(60);

/// Set in the child so a failed Xvfb attempt is a failure, not another retry.
const XVFB_MARKER: &str = "NAVISTO_TABS_TEST_XVFB";

/// The two kinds of ending: a toolkit that could not start (the machine may
/// have no usable display) and a layout that did not hold (the code is wrong).
enum Failure {
    Toolkit(String),
    Check(String),
}

impl From<String> for Failure {
    fn from(problem: String) -> Self {
        Self::Check(problem)
    }
}

fn main() -> ExitCode {
    if !has_display() {
        return without_display();
    }
    match run() {
        Ok(()) => {
            println!(
                "tab strip layout: the strip is above the page, the active row is visible, and the context menu opens at its anchor"
            );
            ExitCode::SUCCESS
        }
        Err(Failure::Toolkit(reason)) if env::var_os(XVFB_MARKER).is_none() => {
            if xvfb_run_is_available() {
                println!(
                    "the named display did not initialise ({reason}); retrying under `xvfb-run`"
                );
                under_xvfb()
            } else {
                println!(
                    "skipped: no usable display is available ({reason}) and `xvfb-run` \
                     is not on PATH, so GTK cannot allocate the tab strip and the page"
                );
                ExitCode::SUCCESS
            }
        }
        Err(Failure::Toolkit(reason)) => {
            eprintln!(
                "tab strip layout: GTK could not initialise even on the private display: \
                 {reason}"
            );
            ExitCode::FAILURE
        }
        Err(Failure::Check(problem)) => {
            eprintln!("tab strip layout: {problem}");
            ExitCode::FAILURE
        }
    }
}

/// Whether this process has a display the toolkit can try to use.
fn has_display() -> bool {
    ["DISPLAY", "WAYLAND_DISPLAY"]
        .iter()
        .any(|name| env::var_os(name).is_some_and(|value| !value.is_empty()))
}

/// A display-less run: give the check a private Xvfb when one is available,
/// otherwise say why it cannot run.
fn without_display() -> ExitCode {
    if !xvfb_run_is_available() {
        println!(
            "skipped: no DISPLAY or WAYLAND_DISPLAY is set and `xvfb-run` is not on \
             PATH, so GTK cannot allocate the tab strip and the page"
        );
        return ExitCode::SUCCESS;
    }
    under_xvfb()
}

/// Re-run this binary on a private Xvfb.  A child marks itself so a display that
/// still cannot initialise is reported as a toolkit failure rather than retried.
fn under_xvfb() -> ExitCode {
    let Ok(current) = env::current_exe() else {
        println!(
            "skipped: no display is available and this binary cannot find itself to \
             re-run under `xvfb-run`"
        );
        return ExitCode::SUCCESS;
    };
    // Xvfb is X11, so the child must not be lured back to a Wayland compositor
    // that happened to be named in the parent's environment.
    let mut child = match Command::new("xvfb-run")
        .args(["-a"])
        .arg(current)
        .env(XVFB_MARKER, "1")
        .env("GDK_BACKEND", "x11")
        .env_remove("WAYLAND_DISPLAY")
        .stdin(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            println!(
                "skipped: no display is available and `xvfb-run` could not be started: \
                 {error}"
            );
            return ExitCode::SUCCESS;
        }
    };
    let deadline = Instant::now() + XVFB_PATIENCE;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return ExitCode::from(status.code().unwrap_or(1) as u8),
            Ok(None) if Instant::now() < deadline => sleep(Duration::from_millis(20)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                eprintln!("tab strip layout: xvfb-run did not finish within {XVFB_PATIENCE:?}");
                return ExitCode::FAILURE;
            }
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                eprintln!("tab strip layout: xvfb-run could not be waited for: {error}");
                return ExitCode::FAILURE;
            }
        }
    }
}

/// Whether both halves of `xvfb-run` are runnable, not merely named on `PATH`.
fn xvfb_run_is_available() -> bool {
    let runner = Command::new("xvfb-run")
        .arg("--help")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    let server = Command::new("Xvfb")
        .arg("-help")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|status| status.success());
    runner && server
}

/// Build the bar, place a page under it, and measure what GTK allocated.
fn run() -> Result<(), Failure> {
    // The page widget is built before `page_window` can initialise GTK, so this
    // process initialises the toolkit first; a second init on one thread is
    // allowed and is what `NativeChrome::bar` does in its own callers.
    gtk::init().map_err(|error| Failure::Toolkit(error.to_string()))?;
    let page = gtk::DrawingArea::new();
    page.set_size_request(PAGE_WIDTH, PAGE_HEIGHT);
    page.set_hexpand(true);
    page.set_vexpand(true);
    // The page is empty in this check; a no-op gives the DrawingArea a draw
    // function even though there is no page frame to composite.
    page.set_draw_func(|_area, _context, _width, _height| {});

    // The real browser-window assembly, not a test-local arrangement: the same
    // call `window.rs::build` makes, with only the page widget supplied here.
    let (mut bar, window) =
        NativeChrome::page_window(&page).map_err(|error| Failure::Toolkit(error.to_string()))?;
    let new_tab_clicked = Rc::new(Cell::new(false));
    let clicked = Rc::clone(&new_tab_clicked);
    bar.connect_tab_click(move |choice| {
        if matches!(choice, anansi_chrome::native::TabChoice::New) {
            clicked.set(true);
        }
    });
    window.set_default_size(1280, 1080);
    window.present();
    let (body, strip_box) = window_parts(&window)?;

    let state = ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished)
        .with_tabs(TabStrip::new(
            1,
            vec![
                TabRow::new(1, "Home", false, false, 0),
                // The active row is pinned and nested, so the marker check sees
                // the real row format and not only its depth-0, unpinned case.
                TabRow::new(2, ACTIVE_TITLE, true, true, 1),
                TabRow::new(3, "Pinned", false, true, 0),
            ],
        ));
    bar.render(&state)
        .map_err(|error| format!("the tab strip could not be rendered: {error}"))?;
    bar.present()
        .map_err(|error| format!("the tab strip could not be presented: {error}"))?;

    // GTK allocates on its frame clock; the wait ends as soon as the strip and
    // page are mapped with non-empty bounds, and is bounded so a toolkit that
    // never maps is a failure with the allocations below rather than a hang.
    settle(&strip_box, &page, &body);

    if !window.is_visible() {
        return Err(Failure::Check(
            "the test window was not visible after present".to_owned(),
        ));
    }
    if !strip_box.is_visible() {
        return Err(Failure::Check(
            "the tab strip was not visible after it received three rows".to_owned(),
        ));
    }

    let strip = bounds(&strip_box, &body, "the tab strip")?;
    let pane = bounds(&page, &body, "the page")?;
    if strip.height() <= 0.0 || strip.width() <= 0.0 {
        return Err(Failure::Check(format!(
            "the tab strip has no allocated area: {strip:?}"
        )));
    }
    if pane.height() <= 0.0 || pane.width() <= 0.0 {
        return Err(Failure::Check(format!(
            "the page has no allocated area: {pane:?}"
        )));
    }
    let strip_bottom = strip.y() + strip.height();
    if strip.y() >= pane.y() || strip_bottom > pane.y() {
        return Err(Failure::Check(format!(
            "the strip is not entirely above the page: strip {strip:?} (bottom \
             {strip_bottom}) and page {pane:?}"
        )));
    }

    let labels = tab_labels(&strip_box)?;
    if labels.len() != 3 {
        return Err(Failure::Check(format!(
            "the strip has {} labels for three rows: {labels:?}",
            labels.len()
        )));
    }
    // Every row carries a close mark beside its title: one button per tab, so
    // closing a tab is a control a person can see and click.
    let closes = tab_closes(&strip_box)?;
    if closes.len() != labels.len() {
        return Err(Failure::Check(format!(
            "the strip has {} close marks for {} tabs",
            closes.len(),
            labels.len()
        )));
    }
    for close in &closes {
        if !close.is_visible() {
            return Err(Failure::Check(
                "a tab row's close mark is not visible for a live row".to_owned(),
            ));
        }
    }
    // The + button is the last child of the strip: a visible pointer target a
    // person clicks to open a new tab, after every row it adds to.
    let new_tab = find_class(strip_box.upcast_ref(), "anansi-tab-new")
        .ok_or_else(|| "the strip has no + button for a new tab".to_owned())?;
    if !new_tab.is_visible() {
        return Err(Failure::Check(
            "the strip's + button is not visible".to_owned(),
        ));
    }
    if strip_box.last_child().as_ref() != Some(&new_tab) {
        return Err(Failure::Check(
            "the strip's + button is not the last child of the strip".to_owned(),
        ));
    }
    let controllers = new_tab.observe_controllers();
    let gesture = (0..controllers.n_items())
        .filter_map(|index| controllers.item(index))
        .find_map(|item| item.downcast::<gtk::GestureClick>().ok())
        .ok_or_else(|| "the strip's + button has no click gesture".to_owned())?;
    gesture.emit_by_name::<()>("released", &[&1i32, &0.0f64, &0.0f64]);
    if !new_tab_clicked.get() {
        return Err(Failure::Check(
            "a click on the strip's + button did not send TabChoice::New".to_owned(),
        ));
    }
    for label in &labels {
        let marked = has_active_marker(label.text().as_str());
        let classed = label.has_css_class(ACTIVE_CLASS);
        if marked != classed {
            return Err(Failure::Check(format!(
                "the strip's text and CSS disagree about the active row: {:?} \
                 (marker {marked}, class {classed})",
                label.text()
            )));
        }
    }
    let classed: Vec<&gtk::Label> = labels
        .iter()
        .filter(|label| label.has_css_class(ACTIVE_CLASS))
        .collect();
    if classed.len() != 1 {
        return Err(Failure::Check(format!(
            "the strip must mark exactly one row active, got {}: {labels:?}",
            classed.len()
        )));
    }
    let active = classed[0];
    if !has_active_marker(active.text().as_str()) {
        return Err(Failure::Check(format!(
            "the active class is not accompanied by the active marker: {:?}",
            active.text()
        )));
    }
    if !active.text().contains(ACTIVE_TITLE) {
        return Err(Failure::Check(format!(
            "the active marker is on the wrong row: {:?}",
            active.text()
        )));
    }
    if !active.is_visible() || !active.is_mapped() {
        return Err(Failure::Check(format!(
            "the active row is not visible and mapped: visible {}, mapped {}, text {:?}",
            active.is_visible(),
            active.is_mapped(),
            active.text()
        )));
    }
    if !active.has_css_class(ACTIVE_CLASS) {
        return Err(Failure::Check(
            "the active row does not carry the active CSS class".to_owned(),
        ));
    }
    let row = bounds(active, &strip_box, "the active row")?;
    if row.width() <= 0.0 || row.height() <= 0.0 {
        return Err(Failure::Check(format!(
            "the active row has an empty allocation: {row:?}"
        )));
    }
    if row.y() < 0.0 || row.y() + row.height() > strip.height() {
        return Err(Failure::Check(format!(
            "the active row is outside the strip's allocated area: row {row:?}, \
             strip {strip:?}"
        )));
    }
    if row.x() < 0.0 || row.x() + row.width() > strip.width() {
        return Err(Failure::Check(format!(
            "the active row is clipped horizontally: row {row:?}, strip {strip:?}"
        )));
    }

    println!(
        "strip {strip:?} above page {pane:?}; active row {row:?} for {:?}",
        active.text()
    );
    // A traditional context-menu prompt opens at the frame anchor it names:
    // the pointer's frame position plus the page area's placement of the frame.
    // Rendering the same menu again with another selected row (what a hover
    // republish does) must keep it at that point; GTK's measurement includes a
    // widget's margins, so measuring before clearing the old margins would
    // inflate the menu and clamp it away from the pointer.
    let long_row =
        "Open in new tab — https://example.org/docs/a/long/path/to/a/configuration/file.html";
    let rows: Vec<PromptRow> = (0..13)
        .map(|index| {
            if index == 12 {
                PromptRow::new(format!("row{index}"), long_row)
            } else {
                PromptRow::new(
                    format!("row{index}"),
                    format!("Row number {index} — some detail text here"),
                )
            }
        })
        .collect();
    // Well inside the 1280-frame: the long row makes the menu wide enough that
    // an anchor closer to the right edge would clamp to the 8pt inset instead.
    let anchor = PromptAnchor::new(300, 287);
    let menu = Prompt::new("Context menu", "", 0, rows.clone()).with_menu(anchor);
    let menu_state = state.clone().with_prompt(Some(menu));
    bar.render(&menu_state)
        .map_err(|error| format!("the context menu could not be rendered: {error}"))?;
    bar.present()
        .map_err(|error| format!("the context menu could not be presented: {error}"))?;
    let menu_widget = find_class(window.upcast_ref(), "anansi-context-menu")
        .ok_or_else(|| "the window draws no widget carrying the context-menu class".to_owned())?;
    settle_widget(&menu_widget, &body);

    let frame_width = 1280.0;
    let frame_height = 800.0;
    let origin_x = (pane.width() - frame_width).max(0.0) / 2.0;
    let origin_y = (pane.height() - frame_height).max(0.0) / 2.0;
    let expected_x = pane.x() + origin_x + anchor.x() as f32;
    let expected_y = pane.y() + origin_y + anchor.y() as f32;
    let placed = bounds(&menu_widget, &body, "the context menu")?;
    if (placed.x() - expected_x).abs() > 1.0 || (placed.y() - expected_y).abs() > 1.0 {
        return Err(Failure::Check(format!(
            "the context menu did not open at its pointer anchor: menu {placed:?}, \
             expected top-left ({expected_x}, {expected_y})"
        )));
    }

    let republished = Prompt::new("Context menu", "", 1, rows.clone()).with_menu(anchor);
    let republished_state = state.clone().with_prompt(Some(republished));
    bar.render(&republished_state)
        .map_err(|error| format!("the menu republish could not be rendered: {error}"))?;
    bar.present()
        .map_err(|error| format!("the menu republish could not be presented: {error}"))?;
    settle_widget(&menu_widget, &body);
    let kept = bounds(&menu_widget, &body, "the republished context menu")?;
    if (kept.x() - expected_x).abs() > 1.0 || (kept.y() - expected_y).abs() > 1.0 {
        return Err(Failure::Check(format!(
            "republishing the menu after a hover moved it away from the pointer: \
             {kept:?}, expected ({expected_x}, {expected_y})"
        )));
    }

    // A menu anchored at the right and bottom edge moves left and up just
    // enough to stay inside the page area rather than clipping off-screen.
    let edge_anchor = PromptAnchor::new(1270, 790);
    let edge_menu = Prompt::new("Context menu", "", 0, rows).with_menu(edge_anchor);
    let edge_state = state.clone().with_prompt(Some(edge_menu));
    bar.render(&edge_state)
        .map_err(|error| format!("the edge menu could not be rendered: {error}"))?;
    bar.present()
        .map_err(|error| format!("the edge menu could not be presented: {error}"))?;
    settle_widget(&menu_widget, &body);
    let clamped = bounds(&menu_widget, &body, "the edge context menu")?;
    let inset = 8.0;
    if clamped.x() + clamped.width() > pane.x() + pane.width() - inset + 1.0
        || clamped.y() + clamped.height() > pane.y() + pane.height() - inset + 1.0
        || clamped.x() < pane.x() + inset - 1.0
        || clamped.y() < pane.y() + inset - 1.0
    {
        return Err(Failure::Check(format!(
            "the edge context menu left the page area: menu {clamped:?}, page {pane:?}"
        )));
    }

    println!(
        "context menu layout: the menu opens at its anchor ({expected_x}, {expected_y}), \
         keeps its place on republish, and clamps at the page edge"
    );
    Ok(())
}

/// Turn GTK's main loop until `widget` is mapped with a non-empty bound in `ancestor`.
fn settle_widget(widget: &impl IsA<gtk::Widget>, ancestor: &impl IsA<gtk::Widget>) {
    let deadline = Instant::now() + SETTLE_PATIENCE;
    while Instant::now() < deadline {
        if widget.is_mapped() && sized(widget, ancestor) {
            return;
        }
        pump(Duration::from_millis(20));
    }
}

/// Run GTK's main loop for `duration`.
fn pump(duration: Duration) {
    let main_loop = gtk::glib::MainLoop::new(None, false);
    let quit = main_loop.clone();
    gtk::glib::timeout_add_local_once(duration, move || quit.quit());
    main_loop.run();
}

/// The first descendant of `widget` carrying a CSS class.
fn find_class(widget: &gtk::Widget, class: &str) -> Option<gtk::Widget> {
    if widget.has_css_class(class) {
        return Some(widget.clone());
    }
    let mut child = widget.first_child();
    while let Some(current) = child {
        child = current.next_sibling();
        if let Some(found) = find_class(&current, class) {
            return Some(found);
        }
    }
    None
}

/// Whether a row's drawn text carries the `*` after its indentation and pin.
fn has_active_marker(text: &str) -> bool {
    let after_indent = text.trim_start_matches(' ');
    let after_pin = after_indent.strip_prefix("[p] ").unwrap_or(after_indent);
    after_pin.starts_with("* ")
}

/// The window's outer box and its tab strip, found by the strip's own CSS
/// class so the check still finds the strip when the layout places it beside the
/// page rather than above it.
fn window_parts(window: &gtk::Window) -> Result<(gtk::Box, gtk::Box), String> {
    let body = window
        .child()
        .and_then(|child| child.downcast::<gtk::Box>().ok())
        .ok_or_else(|| "the browser window has no page column".to_owned())?;
    let strip = find_strip(body.upcast_ref())
        .ok_or_else(|| "the window holds no box carrying the tab strip's class".to_owned())?;
    Ok((body, strip))
}

/// The first descendant of `widget` that is a box carrying `anansi-tab-strip`.
fn find_strip(widget: &gtk::Widget) -> Option<gtk::Box> {
    find_class(widget, "anansi-tab-strip")?
        .downcast::<gtk::Box>()
        .ok()
}

/// The bounds of `widget` in `parent`'s coordinate space.
fn bounds(
    widget: &impl IsA<gtk::Widget>,
    parent: &impl IsA<gtk::Widget>,
    what: &str,
) -> Result<gtk::graphene::Rect, String> {
    widget
        .compute_bounds(parent)
        .ok_or_else(|| format!("{what} has no bounds in its parent"))
}

/// Turn GTK's main loop until the strip and page are mapped with non-empty bounds.
fn settle(tabs: &gtk::Box, page: &gtk::DrawingArea, column: &gtk::Box) {
    let deadline = Instant::now() + SETTLE_PATIENCE;
    while Instant::now() < deadline {
        if tabs.is_mapped() && page.is_mapped() && sized(tabs, column) && sized(page, column) {
            return;
        }
        let main_loop = gtk::glib::MainLoop::new(None, false);
        let quit = main_loop.clone();
        gtk::glib::timeout_add_local_once(Duration::from_millis(20), move || quit.quit());
        main_loop.run();
    }
}

/// Whether `widget` has a non-empty bound in `parent`.
fn sized(widget: &impl IsA<gtk::Widget>, parent: &impl IsA<gtk::Widget>) -> bool {
    widget
        .compute_bounds(parent)
        .is_some_and(|bounds| bounds.width() > 0.0 && bounds.height() > 0.0)
}

/// The strip's direct label children, in drawing order.
/// The title label of each tab row in the strip.
///
/// A row is a box holding its title and its close mark (M7's UI work: closing a tab
/// is one click, not only a middle click); the title is the label carrying the
/// tab's own class, so a close mark beside it is not counted as another tab.
fn tab_labels(tabs: &gtk::Box) -> Result<Vec<gtk::Label>, String> {
    let mut labels = Vec::new();
    let mut child = tabs.first_child();
    while let Some(widget) = child {
        child = widget.next_sibling();
        if widget.has_css_class("anansi-tab-new") {
            continue;
        }
        let row = widget
            .downcast::<gtk::Box>()
            .map_err(|_| "the strip contains a widget that is not a row box".to_owned())?;
        let title = row
            .first_child()
            .and_then(|child| child.downcast::<gtk::Label>().ok())
            .filter(|label| label.has_css_class("anansi-tab"))
            .ok_or_else(|| "a tab row's first child is not its title label".to_owned())?;
        labels.push(title);
    }
    Ok(labels)
}

/// The close mark of each tab row, in the strip's order.
///
/// One per row, a `Button` to a screen reader (the mark is decoration and the
/// accessible name says which tab it closes), so closing a tab is a control and not
/// a gesture a person has to know.
fn tab_closes(tabs: &gtk::Box) -> Result<Vec<gtk::Label>, String> {
    let mut closes = Vec::new();
    let mut child = tabs.first_child();
    while let Some(widget) = child {
        child = widget.next_sibling();
        if widget.has_css_class("anansi-tab-new") {
            continue;
        }
        let row = widget
            .downcast::<gtk::Box>()
            .map_err(|_| "the strip contains a widget that is not a row box".to_owned())?;
        let close = row
            .last_child()
            .and_then(|child| child.downcast::<gtk::Label>().ok())
            .filter(|label| label.has_css_class("anansi-tab-close"))
            .ok_or_else(|| "a tab row has no close mark".to_owned())?;
        closes.push(close);
    }
    Ok(closes)
}
