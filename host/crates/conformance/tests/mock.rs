// navigisto-conformance -- the suite, run against the scripted double.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M1-06's first half: *the core suite runs with no engine.*
//!
//! The scripted double is not an engine a user would recognise, and that is why it is
//! the right subject for a conformance suite: it has no browser, no display, no
//! network, no clock and no thread (README.org, Section 9), so a green run here is a
//! claim about the *contract* and nothing else.  Every other engine's test file is the
//! same three lines -- build a [`Driver`], call [`navigisto_conformance::run`], print
//! the report -- which is what makes the Chromium half of M1-06 a driver and not a
//! second suite.
//!
//! Two properties are proved, and the second is the one a conformance suite usually
//! misses: that the double passes every check, *and* that a wrong expectation fails
//! the check it belongs to.  A suite that can only pass is a suite that proves
//! nothing.

use navigisto_conformance::{Driver, Report, Scenario, run};
use navigisto_engine_mock::{MockEngine, Page, Script};
use navigisto_view::{Engine, EngineCapabilities, EngineCapability};

/// The URL the double is scripted to know.
const URL: &str = "https://example.org/";

/// The title the double reports for it.
const TITLE: &str = "Example Domain";

/// The expression the double is scripted to answer.
const SCRIPT: &str = "document.title";

/// What it answers with.
const ANSWER: &str = "Example Domain";

/// A script the double was not told about, which is how its failure path is reached.
const UNANSWERABLE: &str = "document.noSuchThing";

/// The double, as the suite drives it.
struct MockDriver {
    engine: MockEngine,
    scenario: Scenario,
}

impl MockDriver {
    /// The double with its one page and one answer, and the expectations that go with
    /// them.
    fn new() -> Self {
        let script = Script::new()
            .with_page(Page::new(URL, TITLE))
            .with_answer(SCRIPT, ANSWER);
        Self {
            engine: MockEngine::new(script),
            scenario: Scenario::new(URL, SCRIPT)
                .with_title(TITLE)
                .with_answer(ANSWER),
        }
    }

    /// The same double, but with a scenario that says the page's title is something
    /// else: the suite must notice.
    fn with_wrong_title() -> Self {
        let mut driver = Self::new();
        driver.scenario.title = Some("A Title Nobody Rendered".to_owned());
        driver
    }
}

impl Driver for MockDriver {
    fn name(&self) -> &'static str {
        navigisto_engine_mock::NAME
    }

    fn engine(&self) -> Box<dyn Engine> {
        // The double is a handle: a clone reaches the same engine, which is what lets
        // the suite attach a view and the test keep one.
        Box::new(self.engine.clone())
    }

    fn capabilities(&self) -> EngineCapabilities {
        navigisto_engine_mock::capabilities()
    }

    fn scenario(&self) -> Scenario {
        self.scenario.clone()
    }

    fn unloadable(&self) -> Option<String> {
        // A URL the script has no page for: the double answers it with the sentence
        // that says so, which is exactly the failure path.
        Some("https://example.org/nothing-was-scripted-here".to_owned())
    }

    fn without(&self, capability: EngineCapability) -> Option<Box<dyn Engine>> {
        Some(Box::new(MockEngine::with_capabilities(
            self.engine.script(),
            navigisto_engine_mock::without(capability),
        )))
    }

    fn unanswerable(&self) -> Option<String> {
        Some(UNANSWERABLE.to_owned())
    }
}

/// Print the report and assert it is green in the way a run may be green: no failures,
/// and no skips either, because the double can supply every variation the suite asks
/// for.
fn assert_green(report: &Report) {
    println!("{}", report.summary());
    let failures: Vec<_> = report
        .failures()
        .iter()
        .map(|check| format!("{}: {:?}", check.name, check.outcome))
        .collect();
    assert!(
        failures.is_empty(),
        "the mock failed {} check(s):\n{}",
        failures.len(),
        report.summary()
    );
    assert!(
        report.skips().is_empty(),
        "the scripted double can supply every variation, so a skipped check here is a gap in the suite:\n{}",
        report.summary()
    );
    assert_eq!(report.engine(), navigisto_engine_mock::NAME);
}

#[test]
fn the_scripted_double_passes_every_check() {
    let report = run(&MockDriver::new());
    assert_green(&report);
    assert_eq!(
        report.passed(),
        report.checks().len(),
        "every check passed, so the count and the list agree"
    );
}

#[test]
fn a_wrong_expectation_fails_the_check_it_belongs_to() {
    let report = run(&MockDriver::with_wrong_title());
    println!("{}", report.summary());
    assert_eq!(
        report.failures().len(),
        1,
        "one expectation was wrong, so one check fails:\n{}",
        report.summary()
    );
    assert_eq!(
        report.failures()[0].name,
        "a load reports started, URL, title and the final state, in that order",
        "and the check that fails is the one about the load's events"
    );
}

#[test]
fn the_checks_the_suite_runs_are_the_milestones_contract() {
    // A guard against the suite quietly shrinking: M1-06's "done when" is that the
    // contract is checked, and a suite that lost a check would still be green.
    let report = run(&MockDriver::new());
    let names: Vec<&str> = report.checks().iter().map(|check| check.name).collect();
    for expected in [
        "the engine says who it is and what it can do",
        "a view can be attached, driven and destroyed",
        "a load reports started, URL, title and the final state, in that order",
        "evaluating a script answers with the page's value",
        "pointer, key, wheel, scroll, text and IME input reach the engine",
        "a view presented at a rectangle produces a frame of that size",
        "a call about a view the engine does not have is refused, naming it",
        "a capability the engine lacks is refused with the capability's name",
    ] {
        assert!(
            names.contains(&expected),
            "the suite no longer checks {expected:?}; it checks {names:?}"
        );
    }
}
