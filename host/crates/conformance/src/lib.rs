// anansi-conformance -- one scenario suite, every engine.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The engine conformance suite (README.md, the testing and CI chapter; task M1-06).
//!
//! The testing and CI chapter's table has one row for this: *"engine conformance | navigate, evaluate,
//! events, input, find, download per engine | scripted scenarios"*, and two principles
//! that decide its shape:
//!
//! - *"Never test a reader against pages: test the browser contract against
//!   engines."*  So this crate contains no HTML, no fixture page and no pixels: it
//!   drives the [`Engine`] contract and asserts what the contract promises.
//! - *"A test that cannot run on a runner is skipped with a named reason, never
//!   silently passed."*  So a check that needs something the driver cannot supply is
//!   [`Outcome::Skip`] with a sentence, and the report prints it.  A skipped check is
//!   visible in the output; a passed one is the suite's claim.
//!
//! # One suite, two drivers
//!
//! `tests/mock.rs` runs every check against the scripted double
//! ([`anansi-engine-mock`]), with no engine, no display, no network and no
//! browser: that half is what makes the suite itself provable on any machine, and it
//! is the "core suite runs with no engine" half of M1-06's *done when*.
//!
//! The Chromium half is the adapter's own `tests/conformance.rs`
//! (`host/crates/engine-chromium-cef`), a `harness = false` binary because CEF must
//! own the thread that initialised it and libtest runs tests on threads it spawns.
//! That file hands this module a [`Driver`] for `ChromiumEngine` and nothing else
//! changes: an adapter adds a driver and no case.  `maak conformance-chromium` runs
//! it, the CI workflow runs that task beside `maak ci`, and a machine without a CEF
//! distribution fails the task with the named sentence (ADR-041) instead of skipping:
//! a green job that never started a browser would prove nothing, so only a direct run
//! of the test binary skips.
//!
//! # What v0 checks
//!
//! The load path (`load`, `load_failure`, `reload`), evaluation and its refusal,
//! input, a frame at the presented size, a find's count and its survival across a
//! scroll, the two refusals every engine owes, and a site-data clear that answers
//! counts for the origin the driver serves.  Not yet here: `stop` needs a driver
//! that can hold a page open, so the CEF probe covers it today (M1-04), and a download
//! is not a method of *this* contract -- it is the control plane's own report
//! (`anansi_view::DownloadUpdate`, M4-09), so its path is proved by the host's download
//! table and the serving loop rather than by this suite.
//!
//! # Waiting belongs to the driver
//!
//! The suite calls an engine synchronously, because the contract's calls return when
//! the engine accepted them.  A real engine answers on its own message loop, so its
//! driver settles the engine *where the suite asks for the answer* -- inside
//! `drain_events` and `take_frame` -- and hands over what the engine reported.  That
//! is the driver's business: a suite that slept would be testing a sleep, and a driver
//! that reordered events would be inventing the report it is supposed to deliver.
//!
//! # Why a driver and not a fixture per engine
//!
//! An engine is not testable through one static scenario: a scripted double knows the
//! title of a URL because it was told, and a real browser knows it because it rendered
//! a page -- so the *expectation* has to come from the same place as the engine.  A
//! [`Driver`] is that place: it hands out the engine, says what it can do, names the
//! URL, title, script and answer the scenario uses, and may offer the two variations
//! (an engine with a capability taken away, a URL it cannot load) when it can build
//! them.  Everything the suite asserts is derived from that, so an adapter crate adds
//! a driver and no case.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

use anansi_view::{
    Engine, EngineCapabilities, EngineCapability, EngineError, FindRequest, LoadState, Modifiers,
    Point, PointerButton, PointerEvent, ProxyConfig, Rect, Scale, ScrollEvent, Size, ViewEvent,
    ViewId, WheelEvent, device_size,
};

/// What one find should report on the scenario's page.
///
/// The count is the *driver's*, never the suite's: a conformance suite has no HTML and no
/// parser (README.md, the testing and CI chapter forbids giving it one), so it cannot count a page it has
/// never seen.  The driver that knows the page says how many matches its text has, and the
/// check compares the engine's own count against that.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Find {
    /// The text the suite searches for.
    pub query: String,
    /// How many matches the page has for [`Find::query`], as the driver counted them.
    pub matches: u32,
}

/// What one engine is expected to do, written down by the driver.
///
/// The suite uses it for the four questions a contract test cannot answer on its
/// own: which URL to load, what title that page reports, which script to evaluate
/// with which answer, and which page a site-data clear can reach.  A driver that
/// does not know one of them leaves it `None` and
/// the check that needs it is skipped with a reason -- which is honest, because a
/// suite that invented a title would be asserting its own invention.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Scenario {
    /// The URL the suite navigates to.
    pub url: String,
    /// The title a load of [`Scenario::url`] reports, when the driver knows it.
    pub title: Option<String>,
    /// The script the suite evaluates.
    pub script: String,
    /// The answer [`Scenario::script`] produces, when the driver knows it.
    pub answer: Option<String>,
    /// The find the suite makes, and the count it should report, when the driver knows
    /// what the page contains.
    pub find: Option<Find>,
    /// A page the driver can serve on a real origin, for the site-data clear.
    ///
    /// A clear is per origin, and an engine that claims `storage` can only reach the
    /// origin its view is showing.  A driver with a page of its own names it here; one
    /// without leaves it `None`, and the suite clears the double's canonical example
    /// origin, which the double accepts without a page.
    pub storage_url: Option<String>,
}

impl Scenario {
    /// A scenario with no title, no answer and no find: the shape a driver starts from.
    #[must_use]
    pub fn new(url: impl Into<String>, script: impl Into<String>) -> Self {
        Self {
            url: url.into(),
            title: None,
            script: script.into(),
            answer: None,
            find: None,
            storage_url: None,
        }
    }

    /// The same scenario, with a page the driver can serve for the storage check.
    #[must_use]
    pub fn with_storage_url(mut self, url: impl Into<String>) -> Self {
        self.storage_url = Some(url.into());
        self
    }

    /// The same scenario, whose page reports `title`.
    #[must_use]
    pub fn with_title(mut self, title: impl Into<String>) -> Self {
        self.title = Some(title.into());
        self
    }

    /// The same scenario, whose script answers `answer`.
    #[must_use]
    pub fn with_answer(mut self, answer: impl Into<String>) -> Self {
        self.answer = Some(answer.into());
        self
    }

    /// The same scenario, whose page has `matches` matches for `query`.
    ///
    /// The query has to be text the page the driver named actually contains, and the
    /// count is the driver's own: a driver that guesses would make the suite check its
    /// guess against the engine instead of checking the engine against the page.
    #[must_use]
    pub fn with_find(mut self, query: impl Into<String>, matches: u32) -> Self {
        self.find = Some(Find {
            query: query.into(),
            matches,
        });
        self
    }
}

/// One engine, as the suite sees it.
///
/// [`Driver::engine`] hands out a *handle*: a suite run attaches its own views and
/// drives them, so two calls may or may not reach the same underlying engine, and
/// nothing here depends on which.  (The scripted double shares state between handles
/// on purpose -- README.md, the three planes have the control plane and the render plane
/// both needing the engine -- and a real adapter would too.)
pub trait Driver {
    /// The engine's name, as [`Engine::name`] and a report spell it: `"mock"`,
    /// `"chromium"`.
    fn name(&self) -> &'static str;

    /// A handle to the engine under test.
    ///
    /// A driver for an engine that answers on its own clock may settle it inside
    /// `drain_events` and `take_frame`: those are the two calls in which the suite
    /// asks for what the engine reported, so they are where waiting is honest.  The
    /// driver must hand over the engine's events unchanged -- in the order and with
    /// the fields the engine produced -- or the suite would be checking the driver.
    fn engine(&self) -> Box<dyn Engine>;

    /// What the engine claims it can do.
    ///
    /// It is the driver's answer and not queried from `engine()` so that a check can
    /// state it before it attaches anything: a capability set is a claim about the
    /// engine, not about a view.
    fn capabilities(&self) -> EngineCapabilities;

    /// What a load of the scenario's URL reports.
    fn scenario(&self) -> Scenario;

    /// An URL this engine cannot load, when the driver can name one.
    ///
    /// The default is `None`: a real browser can load or fail to load almost anything,
    /// and a suite that invented an unloadable URL for it would be testing DNS.
    fn unloadable(&self) -> Option<String> {
        None
    }

    /// An engine of the same kind with one capability taken away, when the driver can
    /// build one.
    ///
    /// The default is `None`, and the check that needs it is then skipped with the
    /// reason: only a scripted double can be built without a capability on purpose, and
    /// a suite that pretended a real browser could would be proving its own stub.
    fn without(&self, _capability: EngineCapability) -> Option<Box<dyn Engine>> {
        None
    }

    /// A script this engine refuses to evaluate, when the driver can name one.
    ///
    /// It exists so that the *failure* of an evaluation is a check and not a gap: a
    /// real engine refuses a script that throws, and a scripted double refuses one it
    /// was not told about.
    fn unanswerable(&self) -> Option<String> {
        None
    }
}

/// How one check ended.
///
/// It is data and not an assertion because the suite reports every check it ran: a
/// caller that failed on the first one would never see that the fifth was skipped for
/// a reason worth reading.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Outcome {
    /// The engine did what the contract says.
    Pass,
    /// It did not, with the sentence a reviewer acts on.
    Fail(String),
    /// The check could not run, with the reason.  Never silently passed (the testing and CI chapter).
    Skip(String),
}

impl Outcome {
    /// Whether this outcome is a pass.
    #[must_use]
    pub fn is_pass(&self) -> bool {
        matches!(self, Self::Pass)
    }

    /// Whether this outcome is a failure.
    #[must_use]
    pub fn is_fail(&self) -> bool {
        matches!(self, Self::Fail(_))
    }

    /// Whether this outcome is a skip.
    #[must_use]
    pub fn is_skip(&self) -> bool {
        matches!(self, Self::Skip(_))
    }

    /// The outcome's name, as a report prints it.
    #[must_use]
    pub const fn name(&self) -> &'static str {
        match self {
            Self::Pass => "pass",
            Self::Fail(_) => "FAIL",
            Self::Skip(_) => "skip",
        }
    }
}

/// One named check and what it found.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Check {
    /// The check's name, in the words the report prints.
    pub name: &'static str,
    /// What the engine did.
    pub outcome: Outcome,
}

/// Every check one run made, in the order the suite runs them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Report {
    engine: &'static str,
    checks: Vec<Check>,
}

impl Report {
    /// The engine the run drove.
    #[must_use]
    pub fn engine(&self) -> &'static str {
        self.engine
    }

    /// Every check, in order.
    #[must_use]
    pub fn checks(&self) -> &[Check] {
        &self.checks
    }

    /// The checks that failed.
    #[must_use]
    pub fn failures(&self) -> Vec<&Check> {
        self.checks
            .iter()
            .filter(|check| check.outcome.is_fail())
            .collect()
    }

    /// The checks that were skipped, with their reasons.
    #[must_use]
    pub fn skips(&self) -> Vec<&Check> {
        self.checks
            .iter()
            .filter(|check| check.outcome.is_skip())
            .collect()
    }

    /// How many checks passed.
    #[must_use]
    pub fn passed(&self) -> usize {
        self.checks
            .iter()
            .filter(|check| check.outcome.is_pass())
            .count()
    }

    /// The whole run as text: one line per check, then the counts.
    ///
    /// It is what a failing test's message carries, so that the person reading it sees
    /// every check rather than the first failure.
    #[must_use]
    pub fn summary(&self) -> String {
        let mut summary = format!("conformance of the {} engine\n", self.engine);
        for check in &self.checks {
            summary.push_str("  ");
            summary.push_str(check.outcome.name());
            summary.push_str(": ");
            summary.push_str(check.name);
            match &check.outcome {
                Outcome::Pass => {}
                Outcome::Fail(reason) | Outcome::Skip(reason) => {
                    summary.push_str(" -- ");
                    summary.push_str(reason);
                }
            }
            summary.push('\n');
        }
        summary.push_str(&format!(
            "{} passed, {} failed, {} skipped\n",
            self.passed(),
            self.failures().len(),
            self.skips().len()
        ));
        summary
    }
}

/// Run every check against `driver` and answer what happened.
///
/// The checks are ordered from the cheapest to the most expensive claim: the engine
/// says who it is, it accepts a view, it loads a page, it answers a script, it takes
/// input, it produces a frame, and finally it refuses what it cannot do.  A failure
/// early does not stop the run -- a report that listed one failure would hide the
/// four checks after it.
#[must_use]
pub fn run(driver: &dyn Driver) -> Report {
    let scenario = driver.scenario();
    let checks = vec![
        Check {
            name: "the engine says who it is and what it can do",
            outcome: identity(driver),
        },
        Check {
            name: "a view can be attached, driven and destroyed",
            outcome: lifecycle(driver),
        },
        Check {
            name: "a load reports started, its URL and title, and a final state",
            outcome: load(driver, &scenario),
        },
        Check {
            name: "a URL the engine has nothing to say about fails, and says why",
            outcome: load_failure(driver),
        },
        Check {
            name: "a reload loads the page the view is on again",
            outcome: reload(driver, &scenario),
        },
        Check {
            name: "evaluating a script answers with the page's value",
            outcome: evaluate(driver, &scenario),
        },
        Check {
            name: "evaluating a script the engine cannot answer is refused, by name",
            outcome: evaluate_failure(driver),
        },
        Check {
            name: "pointer, key, wheel, scroll, text and IME input reach the engine",
            outcome: input(driver),
        },
        Check {
            name: "a view presented at a rectangle produces a frame of that size",
            outcome: frames(driver),
        },
        Check {
            name: "a find reports the page's match count, and a scroll keeps it",
            outcome: find(driver, &scenario),
        },
        Check {
            name: "a view's proxy context is applied, or refused with the capability's name",
            outcome: proxy(driver),
        },
        Check {
            name: "a site-data clear answers what it removed, or is refused with the capability's name",
            outcome: storage(driver),
        },
        Check {
            name: "a call about a view the engine does not have is refused, naming it",
            outcome: unknown_view(driver),
        },
        Check {
            name: "a capability the engine lacks is refused with the capability's name",
            outcome: missing_capability(driver),
        },
    ];
    Report {
        engine: driver.name(),
        checks,
    }
}

/// `Ok` for a pass, `Err` for a failure with its sentence.
type Attempt = Result<(), String>;

/// The outcome of one attempt.
///
/// A check that cannot run does not come through here: it returns [`Outcome::Skip`]
/// with its reason before it touches the engine, which is what makes "skipped" mean
/// "this runner cannot ask the question" rather than "the answer was inconvenient".
fn settle(result: Attempt) -> Outcome {
    match result {
        Ok(()) => Outcome::Pass,
        Err(reason) => Outcome::Fail(reason),
    }
}

/// The first refusal an engine gave, as the sentence a report carries.
fn describe(error: EngineError) -> String {
    error.to_string()
}

/// The view a check drives: one per view, numbered from the run's own counter so that
/// two checks never share one, which would make the second attach fail for a reason
/// that is not the engine's.
fn view(number: u64) -> ViewId {
    ViewId::new(number)
}

/// The rectangle every check presents at, at scale 1.
fn rect() -> Rect {
    Rect::from_size(Size::new(800, 600))
}

/// The scale every check presents at.
fn scale() -> Scale {
    Scale::new(1.0).expect("1.0 is a scale")
}

/// Attach a view to `engine` at the suite's rectangle.
fn attached(engine: &mut dyn Engine, number: u64) -> Result<ViewId, String> {
    let id = view(number);
    engine
        .attach(id, rect(), scale())
        .map_err(|error| format!("attaching {id} failed: {}", describe(error)))?;
    Ok(id)
}

/// Drain every event the engine has queued for one check.
fn events_of(engine: &mut dyn Engine) -> Vec<ViewEvent> {
    let mut events = Vec::new();
    engine.drain_events(&mut events);
    events
}

fn identity(driver: &dyn Driver) -> Outcome {
    let name = driver.name();
    if name.is_empty() {
        return Outcome::Fail("the engine's name is empty; a report cannot name it".to_owned());
    }
    let capabilities = driver.capabilities();
    let mut missing = Vec::new();
    for capability in [EngineCapability::Navigate, EngineCapability::Frames] {
        if !capabilities.supports(capability) {
            missing.push(capability.name());
        }
    }
    if missing.is_empty() {
        Outcome::Pass
    } else {
        Outcome::Fail(format!(
            "the {name} engine cannot {}: a view of it could not be loaded or shown, so it is not an engine this browser has",
            missing.join(" or ")
        ))
    }
}

fn lifecycle(driver: &dyn Driver) -> Outcome {
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 1)?;
        if !engine
            .capabilities()
            .supports(EngineCapability::ForwardedInput)
        {
            // Focus is ungated: an engine that cannot take focus cannot show a page a
            // user can type into, so it is checked whatever else is negotiated.
        }
        engine
            .focus(id, true)
            .map_err(|error| format!("focusing {id} failed: {}", describe(error)))?;
        engine
            .destroy(id)
            .map_err(|error| format!("destroying {id} failed: {}", describe(error)))?;
        Ok(())
    })())
}

/// The events one view reported, in the order the engine reported them.
///
/// A run drives several views -- one per check, so a check never depends on what an
/// earlier one left attached -- and a real engine's queue can still hold an event for
/// a view a previous check attached.  Filtering by view keeps "what this load
/// reported" about the load the check made; it does not forgive a wrong event for the
/// view, which is exactly what the checks compare.
fn events_of_view(events: &[ViewEvent], view: ViewId) -> Vec<ViewEvent> {
    events
        .iter()
        .filter(|event| event.view() == view)
        .cloned()
        .collect()
}

/// A load's reports, in the contract's shape.
///
/// Two orders are asserted because the contract promises them: the navigation's first
/// report is `started`, and the URL's last *load state* is terminal (`finished` when
/// the page loaded).  The URL and title are reports of their own -- separate events
/// because a URL can change without a load starting and a load can start without the
/// URL changing -- so they are required somewhere in the view's events and are not
/// pinned after the terminal: a real engine reports the page's title when it has one,
/// which can be after it says the load is done.
fn load(driver: &dyn Driver, scenario: &Scenario) -> Outcome {
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 2)?;
        // The engine attached at the page it creates (a real browser starts at
        // `about:blank`); drain that page's reports before the load this check is
        // about, so a late event for it cannot be read as part of the navigation.  A
        // driver for an asynchronous engine settles the engine inside `drain_events`.
        events_of(engine.as_mut());
        engine.navigate(id, &scenario.url).map_err(|error| {
            format!("navigating to {} failed: {}", scenario.url, describe(error))
        })?;
        let events = events_of(engine.as_mut());
        let events = events_of_view(&events, id);
        let Some(first) = events.first() else {
            return Err(format!(
                "the load of {} reported no events at all",
                scenario.url
            ));
        };
        match first {
            ViewEvent::LoadChanged {
                state: LoadState::Started,
                url,
                error: None,
                ..
            } if *url == scenario.url => {}
            other => {
                return Err(format!(
                    "the load of {} began with {other:?}; the contract's first report is started for that URL",
                    scenario.url
                ));
            }
        }
        let Some(last_load) = events.iter().rev().find(
            |event| matches!(event, ViewEvent::LoadChanged { url, .. } if *url == scenario.url),
        ) else {
            return Err(format!(
                "the load of {} reported no load state at all",
                scenario.url
            ));
        };
        match last_load {
            ViewEvent::LoadChanged {
                state: LoadState::Finished,
                error: None,
                ..
            } => {}
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                error: Some(reason),
                ..
            } => {
                return Err(format!(
                    "the load of {} failed ({reason}) and this driver said the page loads",
                    scenario.url
                ));
            }
            other => {
                return Err(format!(
                    "the last load state of {} is {other:?}; a finished state for that URL is what the contract promises",
                    scenario.url
                ));
            }
        }
        if !events
            .iter()
            .any(|event| matches!(event, ViewEvent::UrlChanged { url, .. } if *url == scenario.url))
        {
            return Err(format!(
                "the load of {} never reported its URL, and the page's address is part of the contract",
                scenario.url
            ));
        }
        if let Some(title) = &scenario.title
            && !events.iter().any(
                |event| matches!(event, ViewEvent::TitleChanged { title: reported, .. } if reported == title),
            )
        {
            return Err(format!(
                "the page's title is {title:?} and the engine never reported it: {events:?}"
            ));
        }
        Ok(())
    })())
}

fn load_failure(driver: &dyn Driver) -> Outcome {
    let Some(url) = driver.unloadable() else {
        return Outcome::Skip(
            "the driver names no URL its engine cannot load, and inventing one for a real browser would be testing DNS (README.md, the testing and CI chapter)"
                .to_owned(),
        );
    };
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 3)?;
        events_of(engine.as_mut());
        engine
            .navigate(id, &url)
            .map_err(|error| format!("navigating to {url} failed: {}", describe(error)))?;
        let events = events_of(engine.as_mut());
        let events = events_of_view(&events, id);
        let Some(last_load) = events.iter().rev().find(
            |event| matches!(event, ViewEvent::LoadChanged { url: reported, .. } if *reported == url),
        ) else {
            return Err(format!(
                "a load of {url} reported no load state at all, so nothing says it failed"
            ));
        };
        match last_load {
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                error: Some(reason),
                ..
            } if !reason.is_empty() => Ok(()),
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                error: None,
                ..
            } => Err(format!(
                "the load of {url} failed with no reason: an engine that fails without saying why still failed, and the report has to say so"
            )),
            other => Err(format!(
                "the last load state of {url} is {other:?} and a failure was asked for; the engine's own reason is part of the report"
            )),
        }
    })())
}

/// A reload loads the page the view is already on again.
///
/// It is a load like any other on the wire, so it begins with `started` and ends in a
/// terminal state for that URL; it changes no address, so a URL or title report is not
/// required of it.  The page is loaded first, because a reload of a page that never
/// loaded is not the contract's reload.
fn reload(driver: &dyn Driver, scenario: &Scenario) -> Outcome {
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 8)?;
        events_of(engine.as_mut());
        engine.navigate(id, &scenario.url).map_err(|error| {
            format!("navigating to {} failed: {}", scenario.url, describe(error))
        })?;
        let first = events_of(engine.as_mut());
        let first = events_of_view(&first, id);
        if !first.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished,
                    url,
                    ..
                } if *url == scenario.url
            )
        }) {
            return Err(format!(
                "{} never finished loading, so there was no page to reload: {first:?}",
                scenario.url
            ));
        }
        engine
            .reload(id)
            .map_err(|error| format!("reloading {} failed: {}", scenario.url, describe(error)))?;
        let events = events_of(engine.as_mut());
        let events = events_of_view(&events, id);
        let states: Vec<&ViewEvent> = events
            .iter()
            .filter(
                |event| matches!(event, ViewEvent::LoadChanged { url, .. } if *url == scenario.url),
            )
            .collect();
        let Some(first_state) = states.first() else {
            return Err(format!(
                "a reload of {} reported no load state at all",
                scenario.url
            ));
        };
        match first_state {
            ViewEvent::LoadChanged {
                state: LoadState::Started,
                ..
            } => {}
            other => {
                return Err(format!(
                    "the reload of {} began with {other:?}; a reload begins with started, like every load",
                    scenario.url
                ));
            }
        }
        match states.last() {
            Some(ViewEvent::LoadChanged {
                state: LoadState::Finished,
                error: None,
                ..
            }) => Ok(()),
            Some(ViewEvent::LoadChanged {
                state: LoadState::Failed,
                error: Some(reason),
                ..
            }) => Err(format!(
                "the reload of {} failed ({reason}) and this driver said the page loads",
                scenario.url
            )),
            other => Err(format!(
                "the reload of {} ended in {other:?}; a finished state is what a reload of a page that loads promises",
                scenario.url
            )),
        }
    })())
}

fn evaluate(driver: &dyn Driver, scenario: &Scenario) -> Outcome {
    let Some(answer) = &scenario.answer else {
        return Outcome::Skip(format!(
            "the driver knows no answer for {:?}, so there is nothing to compare the engine's against",
            scenario.script
        ));
    };
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 4)?;
        engine.navigate(id, &scenario.url).map_err(|error| {
            format!("navigating to {} failed: {}", scenario.url, describe(error))
        })?;
        // A page's script is evaluated in the page, so the page has to be there.  The
        // drain is what waits for the navigation's load to end (a driver for an
        // asynchronous engine waits inside it), so the script runs on the page the
        // scenario named rather than on the blank one before it.
        let events = events_of(engine.as_mut());
        let loaded = events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished,
                    url,
                    ..
                } if *url == scenario.url
            )
        });
        if !loaded {
            return Err(format!(
                "{} never finished loading, so there was no page for {:?} to answer in: {events:?}",
                scenario.url, scenario.script
            ));
        }
        let got = engine.evaluate(id, &scenario.script).map_err(|error| {
            format!(
                "evaluating {:?} failed: {}",
                scenario.script,
                describe(error)
            )
        })?;
        if &got == answer {
            Ok(())
        } else {
            Err(format!(
                "{:?} answered {got:?} and the page's value is {answer:?}",
                scenario.script
            ))
        }
    })())
}

fn evaluate_failure(driver: &dyn Driver) -> Outcome {
    let Some(script) = driver.unanswerable() else {
        return Outcome::Skip(
            "the driver names no script its engine refuses, so the failure path of evaluate is not on this engine's runner"
                .to_owned(),
        );
    };
    let mut engine = driver.engine();
    let scenario = driver.scenario();
    settle((|| {
        let id = attached(engine.as_mut(), 5)?;
        // A refusal is already reachable on the blank page, but navigating first
        // keeps this check about a page that loaded: the same page the answering
        // check uses, with a script that throws in it.
        engine.navigate(id, &scenario.url).map_err(|error| {
            format!("navigating to {} failed: {}", scenario.url, describe(error))
        })?;
        events_of(engine.as_mut());
        match engine.evaluate(id, &script) {
            Ok(answer) => Err(format!(
                "{script:?} is not a script this engine can answer and it answered {answer:?}"
            )),
            Err(EngineError::Refused { reason }) if !reason.is_empty() => Ok(()),
            Err(other) => Err(format!(
                "{script:?} was refused as {other:?} and a refusal that says why was expected"
            )),
        }
    })())
}

fn input(driver: &dyn Driver) -> Outcome {
    if !driver
        .capabilities()
        .supports(EngineCapability::ForwardedInput)
    {
        return Outcome::Skip(
            "this engine does not accept forwarded input, so the page is driven by the platform's own path and the check belongs to the backend that owns it"
                .to_owned(),
        );
    }
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 6)?;
        // What the view reported while it was being attached (a real browser creates
        // its first page) is not input's doing: drain it before the six events so the
        // check is about what input produced.
        events_of(engine.as_mut());
        let modifiers = Modifiers::new().with_shift();
        let deliver = |name: &'static str, result: Result<(), EngineError>| -> Attempt {
            result.map_err(|error| format!("{name} input was refused: {}", describe(error)))
        };
        deliver(
            "pointer",
            engine.pointer(
                id,
                &PointerEvent::pressed(Point::new(20, 30), PointerButton::Primary),
            ),
        )?;
        deliver(
            "key",
            engine.key(
                id,
                &anansi_view::KeyEvent::pressed("a").with_modifiers(modifiers),
            ),
        )?;
        deliver("text", engine.text(id, "hello"))?;
        deliver(
            "ime",
            engine.ime(
                id,
                &anansi_view::ImeEvent::commit("\u{3053}\u{3093}\u{306b}\u{3061}\u{306f}"),
            ),
        )?;
        deliver(
            "scroll",
            engine.scroll(id, &ScrollEvent::changed(0.0, 40.0)),
        )?;
        deliver("wheel", engine.wheel(id, &WheelEvent::new(0, 40)))?;
        let events = events_of(engine.as_mut());
        let events = events_of_view(&events, id);
        if events.is_empty() {
            Ok(())
        } else {
            Err(format!(
                "six input events produced {} page event(s); input travels to the page and an engine that reports events for it has invented them: {events:?}",
                events.len()
            ))
        }
    })())
}

fn frames(driver: &dyn Driver) -> Outcome {
    if !driver.capabilities().supports(EngineCapability::Frames) {
        return Outcome::Skip(
            "this engine presents into a live surface and hands no frame over, so there is no frame to measure (README.md, the display backends)"
                .to_owned(),
        );
    }
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 7)?;
        while engine
            .take_frame(id)
            .map_err(|error| format!("taking a frame failed: {}", describe(error)))?
            .is_some()
        {}
        let resized = Rect::from_size(Size::new(1024, 768));
        let doubled = Scale::new(2.0).expect("2.0 is a scale");
        engine
            .set_view_rect(id, resized, doubled)
            .map_err(|error| format!("setting the rectangle failed: {}", describe(error)))?;
        engine
            .navigate(id, &driver.scenario().url)
            .map_err(|error| format!("navigating failed: {}", describe(error)))?;
        match engine
            .take_frame(id)
            .map_err(|error| format!("taking a frame failed: {}", describe(error)))?
        {
            Some(frame) => {
                let want = device_size(resized, doubled);
                if frame.size() == want {
                    Ok(())
                } else {
                    Err(format!(
                        "the frame is {:?} and a view of {:?} at {}x is {:?}",
                        frame.size(),
                        resized,
                        doubled.get(),
                        want
                    ))
                }
            }
            None => Err(format!(
                "the engine claims it produces frames and produced none after a navigation in {id}"
            )),
        }
    })())
}

/// One find, and the report the engine made for it.
///
/// A driver settles its engine inside `drain_events` (a real engine counts as it
/// searches), so the loop below is what waits for the count: the call returns when the
/// engine accepted the search, and the numbers arrive as the engine's own event.
fn find_report(
    engine: &mut dyn Engine,
    id: ViewId,
    request: &FindRequest,
) -> Result<(u32, u32, bool), String> {
    engine.find(id, request).map_err(|error| {
        format!(
            "a find for {:?} was refused: {}",
            request.query(),
            describe(error)
        )
    })?;
    for _ in 0..64 {
        let events = events_of(engine);
        let events = events_of_view(&events, id);
        if let Some(report) = events.iter().rev().find_map(|event| match event {
            ViewEvent::FindChanged {
                query,
                matches,
                active,
                final_update,
                ..
            } if query == request.query() => Some((*matches, *active, *final_update)),
            _ => None,
        }) {
            return Ok(report);
        }
    }
    Err(format!(
        "a find for {:?} reported no count: the engine accepted the search and never said what the page has",
        request.query()
    ))
}

fn find(driver: &dyn Driver, scenario: &Scenario) -> Outcome {
    let Some(want) = &scenario.find else {
        return Outcome::Skip(
            "the driver names no find scenario, and a suite that counted a page it has never seen would be checking its own invention (README.md, the testing and CI chapter)"
                .to_owned(),
        );
    };
    if !driver.capabilities().supports(EngineCapability::Find) {
        return Outcome::Skip(format!(
            "this engine does not claim the {} capability, so it has no count of its own to compare the page's against",
            EngineCapability::Find.name()
        ));
    }
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 11)?;
        // What the engine reported while it was being attached is not the find's doing: a
        // real browser creates its first page, and this check is about the page it
        // navigates to.
        events_of(engine.as_mut());
        engine.navigate(id, &scenario.url).map_err(|error| {
            format!("navigating to {} failed: {}", scenario.url, describe(error))
        })?;
        // The drain is what waits for that page: a find counts the document the view is
        // showing, and a driver for an asynchronous engine settles the load inside it.
        events_of(engine.as_mut());
        let request = FindRequest::new(&want.query);
        let (matches, active, final_update) = find_report(engine.as_mut(), id, &request)?;
        if matches != want.matches {
            return Err(format!(
                "the page has {} match(es) for {:?} and the engine reported {matches}",
                want.matches, want.query
            ));
        }
        if !final_update {
            return Err(format!(
                "the count of {matches} for {:?} is not final, and this driver settles its engine before the suite reads it",
                want.query
            ));
        }
        // The active ordinal is the engine's answer too, and a settled count may arrive
        // before the engine has moved to a match: Chromium reports a fresh search's count
        // with none active and the ordinal on the next pass.  So the rule is that an
        // ordinal names a match the page has, never a match it does not.
        if active > matches {
            return Err(format!(
                "a search of {:?} in a page with {matches} match(es) reported match {active}, which names a match the page does not have",
                want.query
            ));
        }
        // A scroll is not a new page: the engine keeps its match state per view, so the
        // count a person sees after scrolling is the count they saw before (M2-04).
        engine
            .scroll(id, &ScrollEvent::changed(0.0, 40.0))
            .map_err(|error| format!("a scroll was refused: {}", describe(error)))?;
        events_of(engine.as_mut());
        let (matches, active, _) = find_report(engine.as_mut(), id, &request)?;
        if matches != want.matches {
            return Err(format!(
                "a scroll lost the find: the page still has {} match(es) for {:?} and the engine reported {matches}",
                want.matches, want.query
            ));
        }
        // The same query again is the contract's *next*: the engine moves its match state
        // rather than starting over, so a page with matches is on one of them.
        if matches > 0 && active == 0 {
            return Err(format!(
                "a repeated search of {:?} after a scroll left the engine on no match, with {matches} on the page",
                want.query
            ));
        }
        engine
            .destroy(id)
            .map_err(|error| format!("destroying {id} failed: {}", describe(error)))?;
        Ok(())
    })())
}

/// A proxy context either reaches the engine or is refused as the capability it needs.
///
/// The check does not make a network request and does not look for a Tor exit: what a
/// conformance run can prove without a network is that an engine claiming `proxy` accepts
/// an endpoint for one view and a direct route to clear it, and that an engine which does
/// not claim it refuses with `proxy` named.  A run against a real exit is a release
/// check, not a suite check (M5-04).
fn proxy(driver: &dyn Driver) -> Outcome {
    let mut engine = driver.engine();
    let claimed = driver.capabilities().supports(EngineCapability::Proxy);
    settle((|| {
        let id = attached(engine.as_mut(), 12)?;
        let route = ProxyConfig::Socks5 {
            host: "127.0.0.1".to_owned(),
            port: 9050,
        };
        match engine.set_proxy(id, &route) {
            Ok(()) if claimed => {}
            Ok(()) => {
                return Err(
                    "the engine accepted a proxy context while its capability table says it has no proxy capability"
                        .to_owned(),
                );
            }
            Err(EngineError::Unsupported { capability, reason })
                if !claimed && capability == EngineCapability::Proxy && !reason.is_empty() => {}
            Err(other) => {
                return Err(format!(
                    "an engine that {} proxy refused a context as {other:?}; the contract names the capability and says why",
                    if claimed { "claims" } else { "does not claim" }
                ));
            }
        }
        if claimed {
            engine
                .set_proxy(id, &ProxyConfig::direct())
                .map_err(|error| format!("clearing a proxy context failed: {}", describe(error)))?;
        }
        engine
            .destroy(id)
            .map_err(|error| format!("destroying {id} failed: {}", describe(error)))?;
        Ok(())
    })())
}

/// A site-data clear is either answered with counts or refused as the capability it needs.
///
/// The check does not read a cookie jar: what a conformance run can prove without a
/// profile is that an engine claiming `storage` accepts a canonical origin and tells the
/// caller what it removed, that a second clear of the same origin removed nothing, and
/// that an engine without the capability refuses with `storage` named.  A run against a
/// real profile is M6-01's (M5-05).
fn storage(driver: &dyn Driver) -> Outcome {
    let mut engine = driver.engine();
    let claimed = driver.capabilities().supports(EngineCapability::Storage);
    let scenario = driver.scenario();
    // A real engine clears the origin its view is showing; the double accepts any
    // origin.  The driver that serves a page names it, and the suite navigates there
    // before asking for the clear.
    let origin = scenario
        .storage_url
        .as_deref()
        .map_or_else(|| "https://example.org".to_owned(), origin_of);
    settle((|| {
        let id = attached(engine.as_mut(), 13)?;
        if let Some(url) = scenario.storage_url.as_deref() {
            engine.navigate(id, url).map_err(|error| {
                format!(
                    "navigating to the storage page {url} failed: {}",
                    describe(error)
                )
            })?;
            // The driver settles the engine inside `drain_events`; the clear runs only
            // after the page's origin is the one the check names.
            events_of(engine.as_mut());
        }
        match engine.clear_storage(id, &origin) {
            Ok(_) if claimed => {}
            Ok(_) => {
                return Err(
                    "the engine accepted a site-data clear while its capability table says it has no storage capability"
                        .to_owned(),
                );
            }
            Err(EngineError::Unsupported { capability, reason })
                if !claimed && capability == EngineCapability::Storage && !reason.is_empty() => {}
            Err(other) => {
                return Err(format!(
                    "an engine that {} a site-data clear refused it as {other:?}; the contract names the capability and says why",
                    if claimed { "claims" } else { "does not claim" }
                ));
            }
        }
        if claimed {
            let again = engine
                .clear_storage(id, &origin)
                .map_err(|error| format!("a second site-data clear failed: {}", describe(error)))?;
            if !again.is_empty() {
                return Err(format!(
                    "a second clear of the same origin reported {} entries, but the first clear left nothing",
                    again.total()
                ));
            }
        }
        engine
            .destroy(id)
            .map_err(|error| format!("destroying {id} failed: {}", describe(error)))?;
        Ok(())
    })())
}

/// The origin of a URL: scheme, host and optional port, with no path or query.
fn origin_of(url: &str) -> String {
    let Some((scheme, rest)) = url.split_once("://") else {
        return url.to_owned();
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    format!("{scheme}://{}", &rest[..end])
}

fn unknown_view(driver: &dyn Driver) -> Outcome {
    let mut engine = driver.engine();
    let absent = view(999);
    match engine.navigate(absent, "https://example.org/") {
        Err(EngineError::NoView { view: named }) if named == absent => Outcome::Pass,
        Err(other) => Outcome::Fail(format!(
            "a call about {absent} was refused as {other:?}; the contract names the view it does not have"
        )),
        Ok(()) => Outcome::Fail(format!(
            "{absent} was never attached and the engine accepted a navigation for it"
        )),
    }
}

fn missing_capability(driver: &dyn Driver) -> Outcome {
    let Some(mut engine) = driver.without(EngineCapability::ForwardedInput) else {
        return Outcome::Skip(
            "the driver cannot build this engine without a capability, which only a scripted double can do on purpose (README.md, the testing and CI chapter)"
                .to_owned(),
        );
    };
    match engine.pointer(view(998), &PointerEvent::moved(Point::new(1, 1))) {
        Err(EngineError::Unsupported { capability, reason })
            if capability == EngineCapability::ForwardedInput && !reason.is_empty() =>
        {
            Outcome::Pass
        }
        Err(other) => Outcome::Fail(format!(
            "an engine built without forwarded input refused a pointer as {other:?}; the contract names the capability and says why"
        )),
        Ok(()) => {
            Outcome::Fail("an engine built without forwarded input accepted a pointer".to_owned())
        }
    }
}
