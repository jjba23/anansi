// navigisto-chrome -- the core's faces sheet in the state the window draws.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M3-06 at the window's door: the sheet the host applies becomes part of
//! [`ChromeState`], and a change of it is a repaint.
//!
//! The native backend reads two things from the value: the theme the core chose,
//! and the sheet for the dark preference the platform reports.  Its install is GTK
//! (`NativeChrome::install_faces`, a CSS provider on the display) and needs a
//! display, so the provider half is proved on a host with GTK.  What is proved
//! here is everything before the provider: the state carries both sheets, the
//! choice of sheet is a function of the theme and the platform's preference, and a
//! state whose sheet changed reaches the backend exactly once -- the repaint rule
//! M0-08 turns on.

use navigisto_chrome::{Chrome, ChromeState, Faces, HeadlessChrome, Theme};
use navigisto_view::LoadState;
use serde_json::json;

/// A faces value as the host decodes it from `faces.changed`.
fn faces(theme: &str, light: &str, dark: &str) -> Faces {
    serde_json::from_value(json!({
        "theme": theme,
        "light": light,
        "dark": dark
    }))
    .expect("the fixture is the shape the event carries")
}

fn page() -> ChromeState {
    ChromeState::mode_line(
        "https://example.org/",
        "Example Domain",
        LoadState::Finished,
    )
}

#[test]
fn the_state_carries_the_sheet_the_backend_installs() {
    let state = page().with_faces(faces(
        "dark",
        ".navigisto-url { color: #0b57d0; }",
        ".navigisto-url { color: #8ab4f8; }",
    ));

    assert_eq!(state.faces().theme(), Theme::Dark);
    assert!(!state.faces().is_empty());
    assert_eq!(
        state.faces().css(false),
        ".navigisto-url { color: #0b57d0; }"
    );
    assert_eq!(
        state.faces().css(true),
        ".navigisto-url { color: #8ab4f8; }"
    );
}

#[test]
fn a_system_theme_keeps_both_sheets_for_the_window_to_answer() {
    let state = page().with_faces(faces(
        "system",
        ".navigisto-echo { color: black; }",
        ".navigisto-echo { color: white; }",
    ));

    assert_eq!(state.faces().theme(), Theme::System);
    assert_ne!(
        state.faces().css(false),
        state.faces().css(true),
        "system is a real question only when the two sheets differ"
    );
}

#[test]
fn the_install_choice_follows_the_theme_the_platform_and_the_cache() {
    // This is the decision `NativeChrome::install_faces` makes before it touches
    // GTK: which sheet to load, and whether it already has that exact answer.
    let light = ".a { color: black; }";
    let dark = ".a { color: white; }";
    let sheet = faces("system", light, dark);

    assert_eq!(
        sheet.to_install(None, false),
        Some((false, light)),
        "a light platform gets the light sheet"
    );
    assert_eq!(
        sheet.to_install(None, true),
        Some((true, dark)),
        "a dark platform gets the dark sheet"
    );
    assert_eq!(
        sheet.to_install(Some((light, false)), false),
        None,
        "the sheet already installed is not loaded again"
    );
    assert_eq!(
        sheet.to_install(Some((light, false)), true),
        Some((true, dark)),
        "a platform that flipped to dark is a new install"
    );

    // The two sheets can be equal text, and a theme flip is still a new answer:
    // the provider is loaded for the flag as much as for the text.
    let same = faces("system", ".a {}", ".a {}");
    assert_eq!(
        same.to_install(Some((".a {}", false)), true),
        Some((true, ".a {}")),
        "the same CSS under the other answer is installed again"
    );

    assert_eq!(
        Faces::default().to_install(None, false),
        None,
        "an empty sheet is the state before faces: nothing to install"
    );
}

#[test]
fn a_state_before_faces_has_no_sheet_and_draws_as_before() {
    assert!(
        page().faces().is_empty(),
        "no sheet until the core sends one"
    );
    assert!(Faces::default().is_empty());
}

#[test]
fn a_changed_sheet_is_one_repaint_and_the_same_sheet_is_none() {
    let mut chrome = Chrome::new(HeadlessChrome::new());
    let base = page();

    assert!(
        chrome
            .update(base.clone())
            .expect("the headless backend never fails"),
        "the first state draws"
    );
    assert_eq!(chrome.render_count(), 1);

    let styled = base.clone().with_faces(faces(
        "light",
        ".navigisto-url { color: #0b57d0; }",
        ".navigisto-url { color: #8ab4f8; }",
    ));
    assert!(
        chrome
            .update(styled.clone())
            .expect("the headless backend never fails"),
        "a sheet the state did not have before is a change to draw"
    );
    assert_eq!(chrome.render_count(), 2);

    assert!(
        !chrome
            .update(styled)
            .expect("the headless backend never fails"),
        "the same sheet again is the same frame"
    );
    assert_eq!(chrome.render_count(), 2);
}

#[test]
fn a_theme_flip_with_a_new_sheet_is_a_repaint() {
    let mut chrome = Chrome::new(HeadlessChrome::new());
    let light = page().with_faces(faces(
        "light",
        ".a { color: black; }",
        ".a { color: white; }",
    ));
    let dark = page().with_faces(faces(
        "dark",
        ".a { color: black; }",
        ".a { color: white; }",
    ));

    assert!(
        chrome
            .update(light)
            .expect("the headless backend never fails")
    );
    assert!(
        chrome
            .update(dark)
            .expect("the headless backend never fails"),
        "the same CSS under another theme is still a state the backend draws again"
    );
    assert_eq!(chrome.render_count(), 2);
}
