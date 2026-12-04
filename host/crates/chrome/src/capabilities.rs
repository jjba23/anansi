// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What a chrome backend can do, and what it cannot (README.org, invariant 6).
//!
//! Every backend of this crate answers the three capabilities a chrome has: it shapes
//! text, it receives input methods, and its content reaches the platform's accessibility
//! tree.  The answers are not flags.  Invariant 6 is *"capabilities, not assumptions.  An
//! engine advertises what it can do; the UI degrades explicitly and tests assert the
//! degradation"*, and a degradation a caller cannot report is a silence: so each answer
//! is a [`Support`] with, for anything that is not a yes, a sentence saying what is
//! missing.
//!
//! # Why this is not `navigisto_view`'s capability set
//!
//! That set answers about *pixels and engines* -- GPU import, overlays, video, HDR,
//! damage rectangles, per-view scale, an input protocol -- because a view backend's job
//! is a page.  A chrome backend's job is a row of text and an echo line, and the things
//! that can be absent are the things a text UI needs.  One enum for both would let a
//! chrome backend answer a question about video, which is exactly the kind of shared
//! vocabulary that ends up meaning nothing.
//!
//! [`Support`] itself *is* shared, and deliberately: `navigisto-view` already writes the
//! three-state answer with a reason, `ChromeBackend::capabilities` hands the same type
//! back, and a report that printed both backends' sets in the same words is what lets a
//! user read one table instead of two.

use std::fmt;

use navigisto_view::Support;

/// One thing a chrome backend may or may not be able to do.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum ChromeCapability {
    /// The backend shapes the text it is given: ligatures, combining marks, bidi and
    /// font fallback come from the platform's text stack rather than from a bitmap of
    /// characters this tree drew itself.
    TextShaping,
    /// The backend receives input methods, so a composition (a CJK candidate window, a
    /// dead key) reaches the chrome's text rather than arriving as loose characters.
    Ime,
    /// The chrome's text is in the platform's accessibility tree, so a screen reader can
    /// read the mode line and the echo area.
    Accessibility,
}

impl ChromeCapability {
    /// Every capability, in the order a report prints them.
    pub const ALL: [Self; 3] = [Self::TextShaping, Self::Ime, Self::Accessibility];

    /// The capability's name in a report and in a sentence: kebab-case.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::TextShaping => "text-shaping",
            Self::Ime => "ime",
            Self::Accessibility => "accessibility",
        }
    }

    /// Where the capability sits in [`ChromeCapability::ALL`], which is how a set stores
    /// its answers.
    const fn index(self) -> usize {
        match self {
            Self::TextShaping => 0,
            Self::Ime => 1,
            Self::Accessibility => 2,
        }
    }
}

impl fmt::Display for ChromeCapability {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// All of one chrome backend's answers, in [`ChromeCapability::ALL`]'s order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChromeCapabilities {
    supports: [Support; ChromeCapability::ALL.len()],
}

impl ChromeCapabilities {
    /// The set, built from a function that answers every capability.
    ///
    /// The function is the only way to build one, and each backend writes it as a `match`
    /// with no wildcard arm: a capability added to [`ChromeCapability`] is a compile
    /// error in every backend until it is answered, which is what keeps a capability
    /// table from being a set of flags somebody forgot to update.
    #[must_use]
    pub fn declare(answers: impl Fn(ChromeCapability) -> Support) -> Self {
        Self {
            supports: ChromeCapability::ALL.map(answers),
        }
    }

    /// This backend's answer about `capability`.
    #[must_use]
    pub fn support(&self, capability: ChromeCapability) -> Support {
        self.supports[capability.index()]
    }

    /// Whether a caller may rely on `capability` now.
    ///
    /// Only [`Support::Yes`] is a yes; a negotiated capability is one the backend cannot
    /// answer on its own, and invariant 6 forbids treating "we will find out" as "it
    /// works".
    #[must_use]
    pub fn supports(&self, capability: ChromeCapability) -> bool {
        self.support(capability).is_yes()
    }

    /// What is missing for `capability`, or `None` when nothing is.
    #[must_use]
    pub fn missing(&self, capability: ChromeCapability) -> Option<&'static str> {
        self.support(capability).reason()
    }

    /// Every capability that is not a yes, with the sentence that says why.
    ///
    /// This is the list `--doctor` and `*Messages*` print: what the backend *cannot* do,
    /// named, rather than a mask of what it can.
    pub fn absent(&self) -> impl Iterator<Item = (ChromeCapability, &'static str)> {
        let supports = self.supports;
        ChromeCapability::ALL
            .into_iter()
            .filter_map(move |capability| {
                let support = supports[capability.index()];
                support.reason().map(|reason| (capability, reason))
            })
    }

    /// The whole set as a table, one capability per line, with its reason.
    #[must_use]
    pub fn report(&self) -> String {
        let mut report = String::new();
        for capability in ChromeCapability::ALL {
            let support = self.support(capability);
            report.push_str(capability.name());
            report.push_str(": ");
            report.push_str(support.state());
            if let Some(reason) = support.reason() {
                report.push_str(" -- ");
                report.push_str(reason);
            }
            report.push('\n');
        }
        report
    }
}

impl fmt::Display for ChromeCapabilities {
    /// One line, `text-shaping=yes ime=yes accessibility=yes`, so two backends can be
    /// compared at a glance; [`ChromeCapabilities::report`] is the same table with the
    /// sentences.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (index, capability) in ChromeCapability::ALL.iter().enumerate() {
            if index > 0 {
                formatter.write_str(" ")?;
            }
            write!(
                formatter,
                "{}={}",
                capability.name(),
                self.support(*capability).state()
            )?;
        }
        Ok(())
    }
}
