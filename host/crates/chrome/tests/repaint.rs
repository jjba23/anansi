// navigisto-chrome -- the repaint tests: only on change, and the headless backend.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M0-08's two acceptance criteria, in one binary: *"it repaints only on state change
//! (counter in the test)"* and *"a headless chrome backend replaces it in tests"*.
//!
//! The counter is the assertion, not a printout: `update` with an unchanged state must
//! leave `render_count` where it was, and a changed title or a changed load state must
//! move it by exactly one.  Probe (a) of the task (make `update` always render) fails
//! these tests and nothing else, which is what makes them the milestone's evidence rather
//! than a demonstration.
//!
//! The first test also *prints* the sequence of updates and the counts, because the
//! milestone asks for that evidence in the task's report; run with `--nocapture` to see
//! it.

use navigisto_chrome::{
    BoxedChrome, Chrome, ChromeBackend, ChromeCapabilities, ChromeCapability, ChromeError,
    ChromeState, EchoKind, HeadlessChrome, headless,
};
use navigisto_view::{LoadState, Support};

/// The facts the sequence in this file starts from.
const URL: &str = "https://example.org/";

/// The state for `title` in `load`.
fn state(title: &str, load: LoadState) -> ChromeState {
    ChromeState::mode_line(URL, title, load)
}

#[test]
fn the_repaint_counter_for_equal_equal_changed_changed_equal() {
    let mut chrome = Chrome::new(HeadlessChrome::new());

    // The milestone's evidence: equal, equal, changed, changed, equal.
    let sequence = [
        state("Example Domain", LoadState::Finished),
        state("Example Domain", LoadState::Finished),
        state("Example Domain II", LoadState::Finished),
        state("Example Domain II", LoadState::Started),
        state("Example Domain II", LoadState::Started),
    ];

    let mut counts = Vec::new();
    let mut repainted = Vec::new();
    for (index, next) in sequence.iter().enumerate() {
        let drew = chrome
            .update(next.clone())
            .expect("the headless backend never fails");
        counts.push(chrome.render_count());
        repainted.push(drew);
        println!(
            "update {}: {} -> render_count = {}, repainted = {}",
            index + 1,
            describe(next),
            chrome.render_count(),
            drew
        );
    }

    assert_eq!(
        repainted,
        vec![true, false, true, true, false],
        "the first state draws, an equal one does not, and each changed one does"
    );
    assert_eq!(
        counts,
        vec![1, 1, 2, 3, 3],
        "equal, equal, changed, changed, equal must render three times in five updates"
    );
    println!(
        "the headless backend rendered {} of 5 updates",
        chrome.render_count()
    );
}

#[test]
fn updating_with_the_same_state_twice_renders_once() {
    let mut chrome = Chrome::new(HeadlessChrome::new());
    let same = state("Example Domain", LoadState::Finished);

    assert!(
        chrome.update(same.clone()).expect("the first update draws"),
        "the first update has nothing to compare against, so it draws"
    );
    assert!(
        !chrome
            .update(same.clone())
            .expect("the second update does not draw"),
        "the same state must not reach the backend"
    );
    assert!(!chrome.repainted(), "the last update repainted nothing");
    assert_eq!(chrome.render_count(), 1);
    assert_eq!(
        chrome.backend().render_count(),
        1,
        "the chrome's counter and the backend's must be the same number"
    );
    assert_eq!(
        chrome.backend().present_count(),
        1,
        "one repaint is one render and one present, never a render left dangling"
    );
    assert_eq!(
        chrome.rendered_state(),
        Some(&same),
        "the chrome remembers the state it drew, which is what the next comparison uses"
    );
}

#[test]
fn a_changed_title_renders_again() {
    let mut chrome = Chrome::new(HeadlessChrome::new());
    chrome
        .update(state("Example Domain", LoadState::Finished))
        .expect("the first update draws");

    assert!(
        chrome
            .update(state("Example Domain II", LoadState::Finished))
            .expect("a changed title draws"),
        "a new title is a new frame"
    );
    assert_eq!(chrome.render_count(), 2);
    assert_eq!(chrome.backend().render_count(), 2);
    assert_eq!(
        chrome.backend().last(),
        Some(&state("Example Domain II", LoadState::Finished)),
        "the backend was handed the new state, not the old one"
    );
}

#[test]
fn a_changed_load_state_renders_again() {
    let mut chrome = Chrome::new(HeadlessChrome::new());
    for load in LoadState::ALL {
        chrome
            .update(state("Example Domain", load))
            .expect("the headless backend never fails");
    }

    assert_eq!(
        chrome.render_count(),
        3,
        "started, finished and failed are three different mode lines"
    );
    assert_eq!(
        chrome
            .backend()
            .rendered()
            .iter()
            .map(|state| state.mode_line_spans()[0].text().to_owned())
            .collect::<Vec<String>>(),
        vec!["started", "finished", "failed"],
        "each load state was drawn once, in the order it happened"
    );
}

#[test]
fn an_echo_line_renders_only_when_it_says_something() {
    let mut chrome = Chrome::new(HeadlessChrome::new());
    let base = state("Example Domain", LoadState::Finished);
    chrome.update(base.clone()).expect("the first update draws");

    // An empty echo is not a change, so it costs no frame; a message is a change.
    assert!(
        !chrome
            .update(base.clone().with_message(""))
            .expect("an empty echo does not draw"),
        "an empty echo line must not repaint the chrome"
    );
    assert!(
        chrome
            .update(base.clone().with_error("the connection was refused"))
            .expect("an error draws"),
        "an echoed error is a new frame"
    );
    assert_eq!(chrome.render_count(), 2);
    assert_eq!(
        chrome.rendered_state().map(ChromeState::echo_kind),
        Some(EchoKind::Error)
    );
}

#[test]
fn the_headless_backend_records_the_exact_states_rendered_in_order() {
    let mut chrome = Chrome::new(HeadlessChrome::new());
    let first = state("Example Domain", LoadState::Started);
    let second = state("Example Domain", LoadState::Finished);
    let third = second.clone().with_message("loaded");

    for next in [first.clone(), second.clone(), third.clone()] {
        chrome
            .update(next)
            .expect("the headless backend never fails");
    }

    assert_eq!(
        chrome.backend().rendered(),
        [first, second, third],
        "the double records the states themselves, in the order they were drawn, and \
         records nothing that was not drawn"
    );
    assert_eq!(chrome.backend().render_count(), 3);
    assert_eq!(chrome.backend().present_count(), 3);
}

#[test]
fn a_headless_backend_replaces_the_native_one_behind_the_boxed_type() {
    // The host names `BoxedChrome` and nothing else; this test hands it a headless
    // backend where the host hands it a GTK one, and every other line is the host's code.
    let mut chrome: BoxedChrome = Chrome::erased(HeadlessChrome::new());

    assert_eq!(chrome.backend().name(), headless::NAME);
    assert_eq!(chrome.backend().name(), "headless");
    assert!(
        !chrome
            .backend()
            .capabilities()
            .supports(ChromeCapability::Ime),
        "a headless backend says so rather than pretending it has an input method"
    );

    assert!(
        chrome
            .update(state("Example Domain", LoadState::Finished))
            .expect("the boxed backend draws")
    );
    assert!(
        !chrome
            .update(state("Example Domain", LoadState::Finished))
            .expect("the boxed backend is not called again"),
        "repaint-on-change is the same code through a trait object"
    );
    assert_eq!(chrome.render_count(), 1);
    assert_eq!(chrome.backend().capabilities().absent().count(), 3);
}

#[test]
fn a_render_that_fails_is_not_recorded_as_a_repaint() {
    // The contract has a failure path, so the diff must not claim a picture that was
    // never shown: a refused render leaves the last state alone and can be retried.
    let mut chrome = Chrome::new(Unavailable::default());
    let failing = state("Example Domain", LoadState::Finished);

    let error = chrome
        .update(failing.clone())
        .expect_err("this backend refuses everything");
    assert_eq!(error, ChromeError::WindowClosed);
    assert!(!chrome.repainted());
    assert_eq!(chrome.render_count(), 0);
    assert_eq!(chrome.rendered_state(), None);

    chrome.backend_mut().open = true;
    assert!(
        chrome.update(failing).expect("an available backend draws"),
        "the retry draws once the backend can"
    );
    assert_eq!(chrome.render_count(), 1);
}

/// A backend whose window is gone until a test says otherwise, so that the failure path of
/// [`Chrome::update`] can be exercised without a display.
#[derive(Debug, Default)]
struct Unavailable {
    open: bool,
}

impl ChromeBackend for Unavailable {
    fn name(&self) -> &'static str {
        "unavailable"
    }

    fn capabilities(&self) -> ChromeCapabilities {
        ChromeCapabilities::declare(|_| Support::No {
            reason: "this backend exists only to fail, so it claims nothing",
        })
    }

    fn render(&mut self, _state: &ChromeState) -> Result<(), ChromeError> {
        if self.open {
            Ok(())
        } else {
            Err(ChromeError::WindowClosed)
        }
    }

    fn present(&mut self) -> Result<(), ChromeError> {
        Ok(())
    }
}

/// A state in one line, so that the printed evidence can be read.
fn describe(state: &ChromeState) -> String {
    state
        .mode_line_spans()
        .iter()
        .map(|span| format!("{}={:?}", span.role(), span.text()))
        .collect::<Vec<String>>()
        .join(" ")
}
