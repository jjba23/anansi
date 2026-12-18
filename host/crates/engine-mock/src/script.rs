// anansi-engine-mock -- the scripted engine test double.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The script: what the double does, written down before the test runs.
//!
//! A script is the whole of the double's knowledge -- a list of pages keyed by URL and a
//! list of answers keyed by the script it was asked to evaluate -- and nothing else.  It
//! has no HTML in it, no stylesheet, no network and no clock, because README.md, the testing and CI chapter forbids exactly those: *"The fake renderer is a test double with scripted
//! URL/title/events; it never grows an HTML parser."*  A URL the script does not know is
//! therefore not an error in the double, it is a scenario: the load fails with a sentence
//! that says the script had nothing to say, which is what a test of the failure path
//! wants.
//!
//! # The order the events come out in
//!
//! A navigation produces the events a real engine produces, in the order the core has to
//! cope with: `load-changed(started)`, then `url-changed`, then `title-changed`, then
//! `load-changed(finished)` -- or `load-changed(failed)` with the reason instead of the
//! last two steps for a scripted failure.  The order is written down here because it is
//! part of what a test asserts.

use anansi_view::LoadState;

/// What the double does when it is asked to load a URL.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Page {
    url: String,
    title: String,
    load: LoadOutcome,
}

impl Page {
    /// A page at `url` that loads, with `title`.
    #[must_use]
    pub fn new(url: impl Into<String>, title: impl Into<String>) -> Self {
        Self {
            url: url.into(),
            title: title.into(),
            load: LoadOutcome::Finished,
        }
    }

    /// A page at `url` that fails to load, with the engine's `reason`.
    ///
    /// It exists because the failure path is the one a browser has to handle most
    /// carefully (README.md, the failure model): a test that could only script successes would
    /// never exercise a `view.load-changed` with an error in it.
    #[must_use]
    pub fn failing(url: impl Into<String>, reason: impl Into<String>) -> Self {
        Self {
            url: url.into(),
            title: String::new(),
            load: LoadOutcome::Failed {
                reason: reason.into(),
            },
        }
    }

    /// The URL this page answers for, verbatim.
    #[must_use]
    pub fn url(&self) -> &str {
        &self.url
    }

    /// The title the page reports.
    #[must_use]
    pub fn title(&self) -> &str {
        &self.title
    }

    /// How the load ends.
    #[must_use]
    pub fn load(&self) -> &LoadOutcome {
        &self.load
    }
}

/// How a scripted load ends.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LoadOutcome {
    /// The load finished.
    Finished,
    /// The load failed, in the engine's own words.
    Failed {
        /// The engine's sentence, which a test asserts is carried through as
        /// `view.load-changed`'s optional error.
        reason: String,
    },
}

/// The whole of what the double knows.
///
/// Built by chaining, because a script is a literal in a test and a builder that read as
/// one is easier to check than a `Vec` of tuples:
///
/// ```
/// use anansi_engine_mock::{Page, Script};
///
/// let script = Script::new()
///     .with_page(Page::new("https://example.org/", "Example Domain"))
///     .with_page(Page::failing("https://example.org/gone", "the network is down"))
///     .with_answer("document.title", "Example Domain");
///
/// assert_eq!(script.page("https://example.org/").map(|page| page.title().to_owned()), Some("Example Domain".to_owned()));
/// assert!(script.page("https://elsewhere.example/").is_none());
/// assert_eq!(script.answer("document.title"), Some("Example Domain"));
/// ```
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Script {
    pages: Vec<Page>,
    answers: Vec<(String, String)>,
    any_page: bool,
    any_script: bool,
}

impl Script {
    /// A script that answers nothing: every navigation fails and every evaluation is
    /// refused, which is the honest behaviour of a double that was given no scenario.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            pages: Vec::new(),
            answers: Vec::new(),
            any_page: false,
            any_script: false,
        }
    }

    /// The same script with `page` added.
    ///
    /// A page with a URL the script already has replaces it, because a script is a
    /// description of what a URL does and two descriptions of one URL would leave the
    /// double deciding, which is the sort of ambiguity a test double must not have.
    #[must_use]
    pub fn with_page(mut self, page: Page) -> Self {
        self.pages.retain(|known| known.url != page.url);
        self.pages.push(page);
        self
    }

    /// The same script, answering `expression` with `value`.
    #[must_use]
    pub fn with_answer(mut self, expression: &str, value: &str) -> Self {
        self.answers.retain(|(known, _)| known != expression);
        self.answers.push((expression.to_owned(), value.to_owned()));
        self
    }

    /// The same script, answering *any* URL with a page whose title is the URL.
    ///
    /// It is what makes the whole pipeline runnable before an engine adapter exists:
    /// `anansi --demo URL` starts the real launcher, the real host, the real core
    /// and this double, and the transcript is the protocol rather than a stub of it
    /// (`maak demo`).  It is still not a parser and still not a network: a page titled
    /// after its own URL is the least a double can say and still say something, and a
    /// URL the script does know still wins, so a test's scripted page is never
    /// shadowed by this one.
    #[must_use]
    pub const fn answering_any_url(mut self) -> Self {
        self.any_page = true;
        self
    }

    /// What a navigation to `url` does, if the script says.
    ///
    /// The answer is owned rather than borrowed because a script that answers any URL
    /// has to *make* the page it answers with, and handing back a reference to
    /// something made at the moment of asking is not possible in this shape.  Cloning
    /// a page is two strings, and the alternative -- two lookups, one borrowed and one
    /// owned -- would be two call paths for one question.
    #[must_use]
    pub fn page(&self, url: &str) -> Option<Page> {
        self.pages
            .iter()
            .find(|page| page.url == url)
            .cloned()
            .or_else(|| self.any_page.then(|| Page::new(url, url)))
    }

    /// Whether the script answers any URL.
    #[must_use]
    pub const fn answers_any_url(&self) -> bool {
        self.any_page
    }

    /// The same script, answering every evaluation with `ok`.
    ///
    /// A host that injects content builds its JavaScript at the call site, so a test
    /// cannot name the expression in advance.  This is the scripted double's answer to
    /// that: every evaluation succeeds, and the record still names the exact script the
    /// host sent.
    #[must_use]
    pub const fn answering_any_script(mut self) -> Self {
        self.any_script = true;
        self
    }

    /// What evaluating `expression` answers, if the script says.
    #[must_use]
    pub fn answer(&self, expression: &str) -> Option<&str> {
        self.answers
            .iter()
            .find(|(known, _)| known == expression)
            .map(|(_, value)| value.as_str())
            .or_else(|| self.any_script.then_some("ok"))
    }

    /// How many pages the script knows.
    #[must_use]
    pub fn len(&self) -> usize {
        self.pages.len()
    }

    /// Whether the script knows no pages.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.pages.is_empty()
    }
}

/// The load state a failed scripted load reports, which is always
/// [`LoadState::Failed`].
///
/// It is a method and not a constant so that the mapping from a [`LoadOutcome`] to the
/// protocol's name lives in one place: a caller that had to write
/// `if failed { LoadState::Failed } else { LoadState::Finished }` would be re-deciding it
/// in every test.
#[must_use]
pub fn load_state(outcome: &LoadOutcome) -> LoadState {
    match outcome {
        LoadOutcome::Finished => LoadState::Finished,
        LoadOutcome::Failed { .. } => LoadState::Failed,
    }
}
