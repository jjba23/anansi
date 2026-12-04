// navigisto-conformance -- one scenario suite, every engine.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The engine conformance suite (README.org, Section 9; task M1-06).
//!
//! Section 9's table has one row for this: *"engine conformance | navigate, evaluate,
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
//! # Two suites, one file
//!
//! `tests/mock.rs` runs every check against the scripted double
//! ([`navigisto-engine-mock`]), with no engine, no display, no network and no
//! browser: that half is what makes the suite itself provable on any machine, and it
//! is the "core suite runs with no engine" half of M1-06's *done when*.
//! `tests/chromium.rs` is the other half: it looks for `NAVIGISTO_CEF` and either runs
//! the same checks against Chromium or reports the named reason it cannot.  The
//! adapter it would drive is M0-06's (ADR-041: the CEF distribution is a
//! checksum-pinned artefact fetched by packaging, and the adapter is not built
//! without it), so today the Chromium run *names what is missing* instead of passing
//! quietly -- which is what Section 9 asks a suite to do in CI.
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

use navigisto_view::{
    Engine, EngineCapabilities, EngineCapability, EngineError, LoadState, Modifiers, Point,
    PointerButton, PointerEvent, Rect, Scale, ScrollEvent, Size, ViewEvent, ViewId, WheelEvent,
    device_size,
};

/// What one engine is expected to do, written down by the driver.
///
/// The suite uses it for the three questions a contract test cannot answer on its
/// own: which URL to load, what title that page reports, and which script to evaluate
/// with which answer.  A driver that does not know one of them leaves it `None` and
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
}

impl Scenario {
    /// A scenario with no title and no answer: the shape a driver starts from.
    #[must_use]
    pub fn new(url: impl Into<String>, script: impl Into<String>) -> Self {
        Self {
            url: url.into(),
            title: None,
            script: script.into(),
            answer: None,
        }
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
}

/// One engine, as the suite sees it.
///
/// [`Driver::engine`] hands out a *handle*: a suite run attaches its own views and
/// drives them, so two calls may or may not reach the same underlying engine, and
/// nothing here depends on which.  (The scripted double shares state between handles
/// on purpose -- README.org, Section 3.1 has the control plane and the render plane
/// both needing the engine -- and a real adapter would too.)
pub trait Driver {
    /// The engine's name, as [`Engine::name`] and a report spell it: `"mock"`,
    /// `"chromium"`.
    fn name(&self) -> &'static str;

    /// A handle to the engine under test.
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
    /// The check could not run, with the reason.  Never silently passed (Section 9).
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
            name: "a load reports started, URL, title and the final state, in that order",
            outcome: load(driver, &scenario),
        },
        Check {
            name: "a URL the engine has nothing to say about fails, and says why",
            outcome: load_failure(driver),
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

fn load(driver: &dyn Driver, scenario: &Scenario) -> Outcome {
    let mut engine = driver.engine();
    settle((|| {
        let id = attached(engine.as_mut(), 2)?;
        events_of(engine.as_mut());
        engine.navigate(id, &scenario.url).map_err(|error| {
            format!("navigating to {} failed: {}", scenario.url, describe(error))
        })?;
        let events = events_of(engine.as_mut());
        let finished = ViewEvent::LoadChanged {
            view: id,
            state: LoadState::Finished,
            url: scenario.url.clone(),
            error: None,
        };
        let expected: Vec<ViewEvent> = [
            ViewEvent::LoadChanged {
                view: id,
                state: LoadState::Started,
                url: scenario.url.clone(),
                error: None,
            },
            ViewEvent::UrlChanged {
                view: id,
                url: scenario.url.clone(),
            },
        ]
        .into_iter()
        .chain(
            scenario
                .title
                .clone()
                .map(|title| ViewEvent::TitleChanged { view: id, title }),
        )
        .chain([finished])
        .collect();
        let names = |events: &[ViewEvent]| -> Vec<&'static str> {
            events.iter().map(ViewEvent::name).collect()
        };
        let want = names(&expected);
        let got = names(&events);
        if want != got {
            return Err(format!(
                "the load of {} reported {got:?} and the contract's order is {want:?}",
                scenario.url
            ));
        }
        for (index, event) in events.iter().enumerate() {
            if event != &expected[index] {
                return Err(format!(
                    "event {index} of the load of {} is {event:?} and {:?} is what the page reports",
                    scenario.url, expected[index]
                ));
            }
        }
        Ok(())
    })())
}

fn load_failure(driver: &dyn Driver) -> Outcome {
    let Some(url) = driver.unloadable() else {
        return Outcome::Skip(
            "the driver names no URL its engine cannot load, and inventing one for a real browser would be testing DNS (README.org, Section 9)"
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
        let last = events.last().ok_or_else(|| {
            format!("a load of {url} reported no events at all, so nothing says it failed")
        })?;
        match last {
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                error: Some(reason),
                url: reported,
                ..
            } if !reason.is_empty() => {
                if *reported == url {
                    Ok(())
                } else {
                    Err(format!(
                        "the failed load named {reported:?} and it was asked for {url:?}"
                    ))
                }
            }
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                error: None,
                ..
            } => Err(format!(
                "the load of {url} failed with no reason: an engine that fails without saying why still failed, and the report has to say so"
            )),
            other => Err(format!(
                "the load of {url} ended with {} and a failure was asked for",
                other.name()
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
    settle((|| {
        let id = attached(engine.as_mut(), 5)?;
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
                &navigisto_view::KeyEvent::pressed("a").with_modifiers(modifiers),
            ),
        )?;
        deliver("text", engine.text(id, "hello"))?;
        deliver(
            "ime",
            engine.ime(
                id,
                &navigisto_view::ImeEvent::commit("\u{3053}\u{3093}\u{306b}\u{3061}\u{306f}"),
            ),
        )?;
        deliver(
            "scroll",
            engine.scroll(id, &ScrollEvent::changed(0.0, 40.0)),
        )?;
        deliver("wheel", engine.wheel(id, &WheelEvent::new(0, 40)))?;
        let events = events_of(engine.as_mut());
        if events.is_empty() {
            Ok(())
        } else {
            Err(format!(
                "six input events produced {} page event(s); input travels to the page and an engine that reports events for it has invented them",
                events.len()
            ))
        }
    })())
}

fn frames(driver: &dyn Driver) -> Outcome {
    if !driver.capabilities().supports(EngineCapability::Frames) {
        return Outcome::Skip(
            "this engine presents into a live surface and hands no frame over, so there is no frame to measure (README.org, Section 3.3)"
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
            "the driver cannot build this engine without a capability, which only a scripted double can do on purpose (README.org, Section 9)"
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
