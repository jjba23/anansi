// anansi-host -- the faces sheet through the public API.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M3-06 at the host's door: a `faces.changed` event applied by [`Browser`].
//!
//! The chrome's own tests assert what a faces value looks like and that a change
//! of it repaints the backend; this file proves the part a different crate can
//! depend on: the core's JSON event becomes the sheet value the window is handed,
//! with both themes' text intact and the theme the core chose, and a sheet the
//! schema does not name is refused without losing the one already installed.
//!
//! The window's install itself is GTK's: `NativeChrome::install_faces` chooses the
//! sheet for `system` from the platform's dark preference and loads a CSS provider.
//! That path needs a display and is proved only on a host that has GTK; what this
//! file can prove without one is the value and the theme that path reads.

use anansi_chrome::{Interface, StripPosition, Theme};
use anansi_host::browser::Browser;
use anansi_ipc::{ErrorKind, EventName};
use serde_json::{Value, json};

fn sheet(theme: &str, light: &str, dark: &str) -> Value {
    json!({
        "event": "faces.changed",
        "theme": theme,
        "light": light,
        "dark": dark
    })
}

fn layout(interface: &str, strip_position: &str, strip_width: u32) -> Value {
    json!({
        "event": "chrome.layout",
        "interface": interface,
        "strip-position": strip_position,
        "strip-width": strip_width
    })
}

#[test]
fn a_core_layout_becomes_the_arrangement_the_window_draws() {
    let mut browser = Browser::new();
    let default = browser.layout();
    assert_eq!(default.interface(), Interface::Browser);
    assert_eq!(default.strip_position(), StripPosition::Horizontal);
    assert_eq!(default.strip_width(), 20);

    browser
        .apply_event(EventName::ChromeLayout, &layout("emacs", "left", 28))
        .expect("a well-formed chrome.layout is applied");
    let emacs = browser.layout();
    assert_eq!(emacs.interface(), Interface::Emacs);
    assert_eq!(emacs.strip_position(), StripPosition::Left);
    assert_eq!(emacs.strip_width(), 28);
}

#[test]
fn a_malformed_layout_is_refused_by_the_field_it_lost() {
    let mut browser = Browser::new();
    let missing = json!({
        "event": "chrome.layout",
        "interface": "emacs",
        "strip-position": "left"
    });
    let refusal = browser
        .apply_event(EventName::ChromeLayout, &missing)
        .expect_err("a layout without a width is refused");
    assert_eq!(refusal.kind, ErrorKind::Malformed);
    assert!(
        refusal.message.contains("strip-width"),
        "the refusal names the missing field: {}",
        refusal.message
    );
    let unknown = layout("emacs", "sideways", 20);
    let refusal = browser
        .apply_event(EventName::ChromeLayout, &unknown)
        .expect_err("a strip position outside the vocabulary is refused");
    assert_eq!(refusal.kind, ErrorKind::Malformed);
    assert_eq!(
        browser.layout(),
        anansi_chrome::ChromeLayout::default(),
        "a refused layout leaves the one in force alone"
    );
}

#[test]
fn a_core_sheet_becomes_the_value_the_window_installs() {
    let mut browser = Browser::new();
    assert!(
        browser.faces().is_empty(),
        "no sheet before the core states one, so the chrome draws as it did before faces"
    );

    browser
        .apply_event(
            EventName::FacesChanged,
            &sheet(
                "dark",
                ".anansi-url { color: #0b57d0; }",
                ".anansi-url { color: #8ab4f8; }",
            ),
        )
        .expect("a well-formed faces.changed is applied");

    let faces = browser.faces();
    assert!(!faces.is_empty(), "the sheet is installed");
    assert_eq!(faces.theme(), Theme::Dark, "the theme is the core's answer");
    assert_eq!(
        faces.css(false),
        ".anansi-url { color: #0b57d0; }",
        "the light sheet is the core's light sheet"
    );
    assert_eq!(
        faces.css(true),
        ".anansi-url { color: #8ab4f8; }",
        "and the dark sheet is the core's dark sheet, not the light one again"
    );
}

#[test]
fn a_system_theme_keeps_both_sheets_for_the_window_to_choose() {
    // `system` is the one theme the core cannot answer: only the toolkit sees the
    // platform's preference.  The event must therefore hand the window both sheets,
    // and they must differ, or the choice would be a choice of nothing.
    let mut browser = Browser::new();
    browser
        .apply_event(
            EventName::FacesChanged,
            &sheet(
                "system",
                ".anansi-echo { color: black; }",
                ".anansi-echo { color: white; }",
            ),
        )
        .expect("a system sheet is applied");

    let faces = browser.faces();
    assert_eq!(faces.theme(), Theme::System);
    assert_eq!(faces.css(false), ".anansi-echo { color: black; }");
    assert_eq!(faces.css(true), ".anansi-echo { color: white; }");
    assert_ne!(
        faces.css(false),
        faces.css(true),
        "a system theme that sent one sheet twice would have nothing to choose"
    );
}

#[test]
fn a_later_sheet_replaces_the_one_before_it() {
    let mut browser = Browser::new();
    browser
        .apply_event(
            EventName::FacesChanged,
            &sheet("dark", ".a { color: black; }", ".a { color: white; }"),
        )
        .expect("the first sheet is applied");
    browser
        .apply_event(
            EventName::FacesChanged,
            &sheet("light", ".b { color: navy; }", ".b { color: skyblue; }"),
        )
        .expect("a second sheet is applied");

    assert_eq!(
        browser.faces().theme(),
        Theme::Light,
        "the newest sheet's theme is the one the window reads"
    );
    assert_eq!(browser.faces().css(false), ".b { color: navy; }");
    assert_eq!(browser.faces().css(true), ".b { color: skyblue; }");
}

#[test]
fn a_sheet_missing_a_field_is_refused_by_name() {
    let mut browser = Browser::new();
    browser
        .apply_event(
            EventName::FacesChanged,
            &sheet("dark", ".a { color: black; }", ".a { color: white; }"),
        )
        .expect("a whole sheet is installed first");

    for (payload, field) in [
        (
            json!({ "event": "faces.changed", "theme": "light", "light": ".b {}" }),
            "dark",
        ),
        (
            json!({ "event": "faces.changed", "theme": 7, "light": ".b {}", "dark": ".c {}" }),
            "theme",
        ),
        (
            json!({ "event": "faces.changed", "theme": "light", "light": false, "dark": ".c {}" }),
            "light",
        ),
    ] {
        let refusal = browser
            .apply_event(EventName::FacesChanged, &payload)
            .expect_err("a partial sheet is refused");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert_eq!(
            refusal.reason.as_deref(),
            Some(field),
            "the refusal names the field a reader has to fix, got {refusal:?}"
        );
        assert_eq!(
            browser.faces().theme(),
            Theme::Dark,
            "a refused sheet leaves the installed one alone"
        );
    }
}

#[test]
fn a_sheet_the_schema_does_not_name_is_refused_and_keeps_the_previous() {
    let mut browser = Browser::new();
    browser
        .apply_event(
            EventName::FacesChanged,
            &sheet("light", ".a { color: black; }", ".a { color: white; }"),
        )
        .expect("the first sheet is applied");

    let refusal = browser
        .apply_event(
            EventName::FacesChanged,
            &sheet("sepia", ".a { color: brown; }", ".a { color: tan; }"),
        )
        .expect_err("a theme outside light, dark and system is refused");
    assert_eq!(refusal.kind, ErrorKind::Malformed);
    assert!(
        refusal.message.contains("sepia"),
        "the refusal names the value a reader has to fix, got {:?}",
        refusal.message
    );

    assert_eq!(
        browser.faces().theme(),
        Theme::Light,
        "a refused sheet leaves the installed one alone"
    );
    assert_eq!(browser.faces().css(false), ".a { color: black; }");
}
