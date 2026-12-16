// anansi-chrome -- the native backend, in a process of its own.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M0-08's native backend claim, proved without a display: GTK cannot initialise here, and
//! that is reported as a named error rather than a panic.  The GTK backend still has to
//! *compile* and be *reachable*, which is what importing and calling it proves.
//!
//! This is a binary with its own `main` rather than tests under libtest, for the reason
//! `platform-linux`'s path test owns its process: GTK may only be initialised on the
//! process's main thread, and libtest runs each test on a thread it spawns.  A test in a
//! spawned thread would either fail for the wrong reason or panic inside the toolkit,
//! which is the one outcome this test exists to rule out.
//!
//! The test is guarded so that it passes on a machine *with* a display: there the
//! constructor succeeds and the missing-display path is simply not exercised, which the
//! run says out loud instead of pretending.  What cannot be verified anywhere in this
//! environment is drawing itself -- a window needs a display and an event loop -- and the
//! milestone's evidence for drawing is the repaint counter in `tests/repaint.rs`.
//!
//! Run it with `cargo test -p anansi-chrome --test native --locked -- --nocapture` (or
//! `cargo run`-style through the harness) to read the sentences it prints.

use std::env;
use std::process::{Command, ExitCode, Stdio};
use std::sync::{Arc, Mutex};
use std::thread::sleep;
use std::time::{Duration, Instant};

use anansi_chrome::{
    ChromeBackend, ChromeCapabilities, ChromeCapability, ChromeError, ChromeState, NativeChrome,
    Prompt, PromptRow, TabRow, TabStrip, native,
};
use anansi_view::{LoadState, Support};

use gtk::glib::translate::{IntoGlib, ToGlibPtr};
use gtk::prelude::*;
use gtk4 as gtk;

/// One widget's accessible handle, for GTK's test helpers (M7-03).
fn accessible(widget: &gtk::Widget) -> *mut gtk::ffi::GtkAccessible {
    let accessible: &gtk::Accessible = widget.upcast_ref();
    accessible.to_glib_none().0
}

fn has_role(widget: &gtk::Widget, role: gtk::AccessibleRole) -> bool {
    // SAFETY: the widget is alive for the call and its accessible pointer is
    // owned by the widget; GTK's test helper only reads it.
    unsafe { gtk::ffi::gtk_test_accessible_has_role(accessible(widget), role.into_glib()) != 0 }
}

/// Whether `state` is set to `value` on `widget`, using GTK's value check.
///
/// `has_state` answers only whether the state is present; a boolean state's value
/// needs the check helper, whose `...` argument is the `gboolean`/enum value.  An
/// index or a gboolean are both 32-bit here, so the call is the same either way.
fn state_is(widget: &gtk::Widget, state: gtk::ffi::GtkAccessibleState, value: i32) -> bool {
    // SAFETY: as above; the returned message is owned by GTK and freed here.
    unsafe {
        let message = gtk::ffi::gtk_test_accessible_check_state(accessible(widget), state, value);
        if message.is_null() {
            true
        } else {
            gtk::glib::ffi::g_free(message.cast());
            false
        }
    }
}

fn has_property(widget: &gtk::Widget, property: gtk::ffi::GtkAccessibleProperty) -> bool {
    // SAFETY: as above.
    unsafe { gtk::ffi::gtk_test_accessible_has_property(accessible(widget), property) != 0 }
}

/// The accessible label of `widget`, read through GTK's own test helper.
///
/// `gtk_test_accessible_check_property` compares a property with a value and
/// answers the difference or null, so the label is checked by naming what it has
/// to be.  The variadic call is declared here because gtk-rs wraps the boolean
/// helpers and not this one.
fn has_property_value(widget: &gtk::Widget, value: &str) -> bool {
    unsafe extern "C" {
        fn gtk_test_accessible_check_property(
            accessible: *mut gtk::ffi::GtkAccessible,
            property: gtk::ffi::GtkAccessibleProperty,
            ...
        ) -> *mut std::ffi::c_char;
    }
    let Some(text) = std::ffi::CString::new(value).ok() else {
        return false;
    };
    // SAFETY: the widget is alive for the call, its accessible pointer is owned by
    // it, the property is a string one, and the returned message is freed here.
    unsafe {
        let message = gtk_test_accessible_check_property(
            accessible(widget),
            gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL,
            text.as_ptr(),
        );
        if message.is_null() {
            true
        } else {
            gtk::glib::ffi::g_free(message.cast());
            false
        }
    }
}

/// What a close button's accessible label says, for a failure message.
fn accessible_label(widget: &gtk::Widget) -> String {
    widget
        .downcast_ref::<gtk::Label>()
        .map(|label| label.text().to_string())
        .unwrap_or_default()
}

fn has_relation(widget: &gtk::Widget, relation: gtk::ffi::GtkAccessibleRelation) -> bool {
    // SAFETY: as above.
    unsafe { gtk::ffi::gtk_test_accessible_has_relation(accessible(widget), relation) != 0 }
}

/// Every widget at or below `root`, the root included.
fn widgets_under(root: &gtk::Widget) -> Vec<gtk::Widget> {
    let mut found = Vec::new();
    let mut stack = vec![root.clone()];
    while let Some(widget) = stack.pop() {
        found.push(widget.clone());
        let mut child = widget.first_child();
        while let Some(current) = child {
            stack.push(current.clone());
            child = current.next_sibling();
        }
    }
    found
}

/// The label text of a widget, for telling the tabs apart by what they draw.
fn label_text(widget: &gtk::Widget) -> String {
    widget
        .downcast_ref::<gtk::Label>()
        .map(|label| label.text().to_string())
        .unwrap_or_default()
}

/// Assert the accessible tree M7-03 asks for: a tab list whose tabs report
/// selected and expanded state, a status mode line, an alert echo, and a prompt
/// whose rows are list items with a selected one.
fn check_accessibility(chrome: &NativeChrome) -> Option<String> {
    let window = chrome.window()?;
    let widgets = widgets_under(window.upcast_ref::<gtk::Widget>());

    // The tab strip: a tab list with a name, two tabs, the active one selected
    // and the parent one expanded, each with a label and a position.
    let tab_lists: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::TabList))
        .collect();
    if tab_lists.len() != 1 {
        return Some(format!("expected one tab list, found {}", tab_lists.len()));
    }
    if !has_property(tab_lists[0], gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL) {
        return Some("the tab list must carry an accessible label".to_owned());
    }
    let tabs: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Tab))
        .collect();
    if tabs.len() != 2 {
        return Some(format!("expected two tabs, found {}", tabs.len()));
    }
    let selected: Vec<&gtk::Widget> = tabs
        .iter()
        .copied()
        .filter(|widget| state_is(widget, gtk::ffi::GTK_ACCESSIBLE_STATE_SELECTED, 1))
        .collect();
    if selected.len() != 1 {
        return Some(format!(
            "exactly one tab must be selected, found {}",
            selected.len()
        ));
    }
    if !label_text(selected[0]).contains("Docs") {
        return Some(format!(
            "the selected tab is {:?}, not the active Docs tab",
            label_text(selected[0])
        ));
    }
    let expanded: Vec<&gtk::Widget> = tabs
        .iter()
        .copied()
        .filter(|widget| state_is(widget, gtk::ffi::GTK_ACCESSIBLE_STATE_EXPANDED, 1))
        .collect();
    if expanded.len() != 1 || !label_text(expanded[0]).contains("Docs") {
        return Some(format!(
            "the tab with a child must be the only expanded one, found {}",
            expanded.len()
        ));
    }
    if !tabs
        .iter()
        .all(|widget| has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL))
    {
        return Some("every tab must carry its title as its accessible label".to_owned());
    }
    if !tabs.iter().all(|widget| {
        has_relation(widget, gtk::ffi::GTK_ACCESSIBLE_RELATION_POS_IN_SET)
            && has_relation(widget, gtk::ffi::GTK_ACCESSIBLE_RELATION_SET_SIZE)
    }) {
        return Some("every tab must carry its position and the strip's size".to_owned());
    }

    // The close mark on each tab: a button with a name, one per tab, so a reader
    // can close a tab without knowing the middle click.  The accessible name is the
    // sentence a reader hears, and the glyph it draws is `×`, so the name is what
    // this checks: GTK's own helper compares a property value and hands back the
    // difference, which is the same shape the state check above uses.
    let close_buttons: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Button))
        .collect();
    if close_buttons.len() != tabs.len() {
        return Some(format!(
            "expected one close button per tab ({}), found {}",
            tabs.len(),
            close_buttons.len()
        ));
    }
    for button in &close_buttons {
        if !label_text(button).starts_with('\u{00D7}') {
            return Some(format!(
                "a tab's close button draws {:?}, not the close mark",
                label_text(button)
            ));
        }
        let named = ["Close Docs", "Close Sub"]
            .iter()
            .any(|name| has_property_value(button, name));
        if !named {
            return Some(format!(
                "a tab's close button is not named after the tab it closes: {:?}",
                accessible_label(button)
            ));
        }
    }

    // The mode line: a status region with an accessible label.
    let statuses: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Status))
        .collect();
    if !statuses
        .iter()
        .any(|widget| has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL))
    {
        return Some("the mode line must be a status region with a label".to_owned());
    }

    // The echo area: the error drawn in this state is an alert with a label.
    let alerts: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::Alert))
        .collect();
    if alerts.is_empty()
        || !alerts
            .iter()
            .any(|widget| has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL))
    {
        return Some("an echoed error must be an alert with an accessible label".to_owned());
    }

    // The prompt: a named group holding a list whose rows are list items, one of
    // them selected, each with a label and a position.
    let lists: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::List))
        .collect();
    if lists.len() != 1 || !has_property(lists[0], gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL) {
        return Some("the prompt rows must be one named list".to_owned());
    }
    let items: Vec<&gtk::Widget> = widgets
        .iter()
        .filter(|widget| has_role(widget, gtk::AccessibleRole::ListItem))
        .collect();
    if items.len() != 2 {
        return Some(format!("expected two prompt rows, found {}", items.len()));
    }
    let selected_items = items
        .iter()
        .filter(|widget| state_is(widget, gtk::ffi::GTK_ACCESSIBLE_STATE_SELECTED, 1))
        .count();
    if selected_items != 1 {
        return Some(format!(
            "exactly one prompt row must be selected, found {selected_items}"
        ));
    }
    if !items.iter().all(|widget| {
        has_property(widget, gtk::ffi::GTK_ACCESSIBLE_PROPERTY_LABEL)
            && has_relation(widget, gtk::ffi::GTK_ACCESSIBLE_RELATION_POS_IN_SET)
    }) {
        return Some("every prompt row must carry its title and position".to_owned());
    }
    println!("the accessible tree names the tab strip, mode line, echo and prompt");
    None
}

/// The outcome of the run: every claim held, a toolkit this machine cannot start, or
/// the sentence of the first claim that did not hold.
fn check() -> Ending {
    // The capability set needs no display, so it is asserted before anything asks GTK for
    // a window: a chrome that could not say what it can do would be a backend that lies
    // about itself on the machines that cannot run it.
    let capabilities: ChromeCapabilities = native::capabilities();
    for capability in ChromeCapability::ALL {
        if capabilities.support(capability) != Support::Yes {
            return Ending::Failed(format!(
                "the native backend must claim {capability}: a GTK 4 label does it, and the \
                 report is where a caller reads that"
            ));
        }
        if capabilities.missing(capability).is_some() {
            return Ending::Failed(format!("a yes for {capability} must carry no reason"));
        }
    }
    if capabilities.absent().count() != 0 {
        return Ending::Failed(format!(
            "the native backend claims nothing absent, got {}",
            capabilities
        ));
    }
    println!("native capabilities: {capabilities}");
    println!("native, in full:\n{}", capabilities.report());

    // Now the constructor.  Both outcomes are correct and neither is a panic; which one is
    // correct depends on whether this machine has a display.
    match NativeChrome::new() {
        Ok(mut chrome) => {
            println!(
                "GTK initialised on this machine (a display is present), so the \
                 missing-display path is not exercised by this run; the {} window exists",
                ChromeBackend::name(&chrome)
            );
            // Where a display exists, the drawing calls run for real: two states through
            // the GTK backend, so a panic in a label, a CSS class or a present would be a
            // failure here instead of a report that says "it compiles".  What is still not
            // asserted is the *picture*: that needs a screenshot and the golden-image test
            // of README.org, Section 9's chrome row.
            for load in [LoadState::Started, LoadState::Finished] {
                let state = ChromeState::mode_line("https://example.org/", "Example", load)
                    .with_error("the native backend drew this");
                if let Err(error) = chrome.render(&state).and_then(|()| chrome.present()) {
                    return Ending::Failed(format!("the native backend must draw: {error}"));
                }
            }
            // The prompt area is a second kind of state, not another mode line:
            // render rows, a selected row and a preview, then hide the area again.
            let prompt = Prompt::new(
                "Open URL",
                "code",
                1,
                vec![
                    PromptRow::new("bookmark", "Codeberg").with_detail("a forge"),
                    PromptRow::new("history", "Docs").with_marked(true),
                ],
            )
            .with_preview("https://codeberg.org/");
            for state in [
                ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished)
                    .with_prompt(Some(prompt)),
                ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished),
            ] {
                if let Err(error) = chrome.render(&state).and_then(|()| chrome.present()) {
                    return Ending::Failed(format!("the native prompt area must draw: {error}"));
                }
            }
            println!("the native backend rendered and presented four states");

            // M7-03: the accessible tree.  One state draws a two-row tab strip (one
            // tab under the other, so one is expanded), a mode line, an error echo
            // and an open prompt with two rows.
            let strip = TabStrip::new(
                1,
                vec![
                    TabRow::new(1, "Docs", true, false, 0),
                    TabRow::new(2, "Sub", false, true, 1),
                ],
            );
            let prompt = Prompt::new(
                "Execute command",
                "do",
                1,
                vec![
                    PromptRow::new("r1", "reload")
                        .with_detail("load the page again")
                        .with_annotation("F5"),
                    PromptRow::new("r2", "quit").with_detail("leave the browser"),
                ],
            );
            let accessible_state =
                ChromeState::mode_line("https://example.org/docs", "Docs", LoadState::Finished)
                    .with_tabs(strip)
                    .with_prompt(Some(prompt))
                    .with_error("an echoed error");
            if let Err(error) = chrome
                .render(&accessible_state)
                .and_then(|()| chrome.present())
            {
                return Ending::Failed(format!("the accessible state must draw: {error}"));
            }
            if let Some(failure) = check_accessibility(&chrome) {
                return Ending::Failed(failure);
            }

            // A page's URL and title are arbitrary text: the Google search URL is
            // thousands of characters, and a mode line that let it size the window
            // made the page area wider than the GPU's largest texture, which GSK
            // reports as `gsk_gpu_upload_cairo_op: assertion failed: (image != NULL)`.
            // A long URL and a long tab title must not move the window's minimum
            // width past a window's worth of pixels.
            let long_url = format!("https://example.org/?q={}", "u".repeat(20_000));
            let long_title = "T".repeat(2_000);
            let wide =
                ChromeState::mode_line(&long_url, &long_title, LoadState::Finished).with_tabs(
                    TabStrip::new(1, vec![TabRow::new(1, long_title, true, false, 0)]),
                );
            if let Err(error) = chrome.render(&wide).and_then(|()| chrome.present()) {
                return Ending::Failed(format!("the long-URL state must draw: {error}"));
            }
            let Some(window) = chrome.window() else {
                return Ending::Failed("the native chrome has no window to measure".to_owned());
            };
            let (minimum, _natural, _, _) = window.measure(gtk::Orientation::Horizontal, -1);
            if minimum > 4096 {
                return Ending::Failed(format!(
                    "a long URL and title must not widen the window's minimum \
                     (measured {minimum} px); the page area would be allocated that \
                     wide and GSK could not upload it"
                ));
            }
            println!(
                "a 20,000-character URL and a 2,000-character tab title leave the \
                 window's minimum width at {minimum} px"
            );
            Ending::Ok
        }
        Err(error) => {
            let sentence = error.to_string();
            println!("the native backend could not be constructed: {sentence}");
            match &error {
                ChromeError::ToolkitUnavailable { reason } => {
                    if reason.is_empty() {
                        return Ending::Failed(
                            "the toolkit's reason is empty, so a caller cannot report why the \
                             chrome is missing"
                                .to_owned(),
                        );
                    }
                    if !sentence.contains("chrome toolkit could not be initialised") {
                        return Ending::Failed(format!(
                            "the error's sentence must name what failed, got {sentence:?}"
                        ));
                    }
                    if !sentence.contains(reason.as_str()) {
                        return Ending::Failed(format!(
                            "the error's sentence must carry the toolkit's own words \
                             ({reason:?}), got {sentence:?}"
                        ));
                    }
                    Ending::NoToolkit(reason.clone())
                }
                other => Ending::Failed(format!(
                    "a machine with no display must report a missing toolkit, got {other:?}"
                )),
            }
        }
    }
}

// The harness is off, so the binary owns its process and its exit status.
fn main() -> ExitCode {
    println!("== anansi-chrome: the native backend, where GTK may have no display ==");
    // Every role is set once, before a widget is realised: GTK refuses to change a
    // widget's accessible role afterwards and logs a Gtk-CRITICAL instead, so a
    // second render must not produce one.  The handler counts exactly that message
    // and the run fails if it saw one.
    let role_criticals: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&role_criticals);
    let handler = gtk::glib::log_set_handler(
        Some("Gtk"),
        gtk::glib::LogLevels::LEVEL_CRITICAL | gtk::glib::LogLevels::LEVEL_WARNING,
        false,
        false,
        move |_domain, _level, message| {
            if message.contains("already has an accessible role")
                && let Ok(mut seen) = sink.lock()
            {
                seen.push(message.to_owned());
            }
        },
    );
    let ending = check();
    gtk::glib::log_remove_handler(Some("Gtk"), handler);
    let repeated_roles = role_criticals
        .lock()
        .map(|seen| seen.clone())
        .unwrap_or_default();
    if let Some(first) = repeated_roles.first() {
        eprintln!(
            "native backend: GTK was asked {} time(s) to set an accessible role twice, \
             which it refuses: {first}",
            repeated_roles.len()
        );
        return ExitCode::FAILURE;
    }
    match ending {
        Ending::Ok => {
            println!("native backend: ok");
            ExitCode::SUCCESS
        }
        // A machine with no display is not a failed check: it is a check the gate
        // could not run yet.  `xvfb-run` is how this tree gives a headless runner a
        // private display (the tab strip check already does), so the accessible
        // tree is asserted there rather than silently skipped.
        Ending::NoToolkit(reason) if env::var_os(XVFB_MARKER).is_none() => {
            if xvfb_run_is_available() {
                println!(
                    "the toolkit did not initialise on the named display ({reason}); \
                     retrying under `xvfb-run`"
                );
                under_xvfb()
            } else {
                println!(
                    "skipped: no usable display is available ({reason}) and `xvfb-run` is not \
                     on PATH, so the native accessible tree (M7-03) was not asserted"
                );
                ExitCode::SUCCESS
            }
        }
        Ending::NoToolkit(reason) => {
            eprintln!(
                "native backend: GTK could not initialise even on the private display: {reason}"
            );
            ExitCode::FAILURE
        }
        Ending::Failed(failure) => {
            eprintln!("native backend: {failure}");
            ExitCode::FAILURE
        }
    }
}

/// How the check ended: green, a toolkit this machine cannot start, or a claim that
/// did not hold.
enum Ending {
    Ok,
    NoToolkit(String),
    Failed(String),
}

/// Set in the child so a failed Xvfb attempt is a failure and not another retry.
const XVFB_MARKER: &str = "ANANSI_NATIVE_TEST_XVFB";

/// How long `xvfb-run` may take before the parent calls it wedged.
const XVFB_PATIENCE: Duration = Duration::from_secs(60);

/// Re-run this binary on a private Xvfb, so the accessible-tree assertions run on a
/// runner with no display of its own.
fn under_xvfb() -> ExitCode {
    let Ok(current) = env::current_exe() else {
        println!(
            "skipped: no display is available and this binary cannot find itself to re-run \
             under `xvfb-run`, so the native accessible tree (M7-03) was not asserted"
        );
        return ExitCode::SUCCESS;
    };
    // Xvfb is X11, so the child must not be lured back to a Wayland compositor that
    // happened to be named in the parent's environment.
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
                "skipped: no display is available and `xvfb-run` could not be started: {error}"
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
                eprintln!("native backend: xvfb-run did not finish within {XVFB_PATIENCE:?}");
                return ExitCode::FAILURE;
            }
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                eprintln!("native backend: xvfb-run could not be waited for: {error}");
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
