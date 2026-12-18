// anansi-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What a backend can present, and what it cannot.
//!
//! README.md, invariant 6 is the rule this module exists for: *"Capabilities, not
//! assumptions.  An engine advertises what it can do; the UI degrades explicitly and
//! tests assert the degradation."*  The display backends give a backend five capabilities
//! (GPU import, overlays, video, HDR, accessibility) and this milestone adds the
//! three that make a backend's *frame* path answerable (damage rectangles, per-view
//! scale, an input protocol).
//!
//! # Why this is not a bitmask
//!
//! A set of flags answers one question -- "can I?" -- and says nothing when the
//! answer is no.  The host's job when a backend cannot do something is not to skip it
//! silently but to *report* it (to `--doctor`, to `*Messages*`, and in the error a
//! command returns), and a report needs a reason.  So every capability here has three
//! states and a sentence:
//!
//! - [`Support::Yes`]: this backend does it, now, with any engine it can attach.
//! - [`Support::Negotiated`]: whether it works is settled by the engine attached or
//!   by a surface this build does not have yet; it is *not* a yes and a caller may
//!   not rely on it.
//! - [`Support::No`]: this backend cannot, and the sentence says what is missing.
//!
//! [`BackendCapabilities::supports`] answers only `Yes`, [`BackendCapabilities::missing`]
//! hands back the sentence for anything that is not, and
//! [`BackendCapabilities::absent`] is the list, so a caller can print what is absent
//! instead of discovering it one call at a time.

use std::fmt;

use crate::backend::BackendError;
use crate::frame::Damage;

/// One capability a display backend may or may not have.
///
/// The list is closed and it is the contract's, not a build's: a backend answers every
/// value here (see [`BackendCapabilities::declare`]) and a capability is added when
/// README.md, the display backends or 3.6 names one, not when a backend wants a flag of its
/// own.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Capability {
    /// The backend receives the engine's frames as a GPU texture it can import.
    GpuImport,
    /// The backend can draw above the page, in the same window.
    Overlays,
    /// The backend can present video the engine is playing.
    Video,
    /// The backend can present a high-dynamic-range surface.
    Hdr,
    /// The page reaches the platform's accessibility tree in this backend.
    Accessibility,
    /// The backend repaints only the rectangles a frame reports as damaged.
    DamageRects,
    /// Each view can be scaled on its own, instead of following the window.
    PerViewScale,
    /// The backend speaks an engine input protocol rather than forwarding native
    /// events (README.md, the display backends: the `frame` backend's way in).
    InputProtocol,
}

impl Capability {
    /// Every capability, in the order a report prints them.
    ///
    /// The order is README.md, the display backends' list (GPU import, overlays, video, HDR,
    /// accessibility) followed by this milestone's three, and it is spelled once so
    /// that two reports cannot disagree about which capability came first.
    pub const ALL: [Self; 8] = [
        Self::GpuImport,
        Self::Overlays,
        Self::Video,
        Self::Hdr,
        Self::Accessibility,
        Self::DamageRects,
        Self::PerViewScale,
        Self::InputProtocol,
    ];

    /// The capability's name in a report, an error and a JSON field: kebab-case.
    ///
    /// This is the single source of the spelling: [`fmt::Display`],
    /// [`BackendCapabilities::report`] and every error that names a capability write
    /// it, so a test, `--doctor` and a message cannot disagree about what a
    /// capability is called.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::GpuImport => "gpu-import",
            Self::Overlays => "overlays",
            Self::Video => "video",
            Self::Hdr => "hdr",
            Self::Accessibility => "accessibility",
            Self::DamageRects => "damage-rects",
            Self::PerViewScale => "per-view-scale",
            Self::InputProtocol => "input-protocol",
        }
    }

    /// The index of the capability in [`Capability::ALL`], which is how a set stores
    /// its answers.
    const fn index(self) -> usize {
        match self {
            Self::GpuImport => 0,
            Self::Overlays => 1,
            Self::Video => 2,
            Self::Hdr => 3,
            Self::Accessibility => 4,
            Self::DamageRects => 5,
            Self::PerViewScale => 6,
            Self::InputProtocol => 7,
        }
    }
}

impl fmt::Display for Capability {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// A backend's answer about one capability: yes, not yet, or no and why.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Support {
    /// The backend does this now, with any engine it can attach.
    Yes,
    /// The backend can route it, but whether it works depends on the engine attached
    /// or on a surface this build does not have yet (README.md, the engine capability matrix's
    /// negotiated matrix).  A caller may not rely on it, and the sentence says what it
    /// waits for.
    Negotiated {
        /// What decides the answer.
        reason: &'static str,
    },
    /// The backend cannot do this, and the sentence says what is missing.
    No {
        /// What is missing, in one sentence.
        reason: &'static str,
    },
}

impl Support {
    /// The one word a report or a test compares: `yes`, `negotiated` or `no`.
    ///
    /// The three words are the whole answer; [`Support::reason`] carries the
    /// sentence.  A caller comparing two capability sets wants the words -- two
    /// backends that both say `no` agree, even when their sentences name different
    /// missing pieces -- while a report and a failure message want both.
    #[must_use]
    pub const fn state(self) -> &'static str {
        match self {
            Self::Yes => "yes",
            Self::Negotiated { .. } => "negotiated",
            Self::No { .. } => "no",
        }
    }

    /// What is missing, or `None` when nothing is.
    #[must_use]
    pub const fn reason(self) -> Option<&'static str> {
        match self {
            Self::Yes => None,
            Self::Negotiated { reason } | Self::No { reason } => Some(reason),
        }
    }

    /// Whether a caller may rely on this capability right now.
    ///
    /// Only [`Support::Yes`] is a yes: a negotiated capability is one the backend
    /// cannot answer on its own, and treating "we will find out" as "it works" is the
    /// assumption invariant 6 forbids.
    #[must_use]
    pub const fn is_yes(self) -> bool {
        matches!(self, Self::Yes)
    }
}

/// All of one backend's answers, in [`Capability::ALL`]'s order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BackendCapabilities {
    supports: [Support; Capability::ALL.len()],
}

impl BackendCapabilities {
    /// The set, built from a function that answers every capability.
    ///
    /// The function is the *only* way to build one, and the backends implement it as a
    /// `match` with no wildcard arm, so a capability added to [`Capability`] is a
    /// compile error in every backend until it is answered.  That is what keeps a
    /// capability table from being a set of flags somebody forgot to update, and why
    /// there is no builder whose unset fields would default to something plausible.
    #[must_use]
    pub fn declare(answers: impl Fn(Capability) -> Support) -> Self {
        Self {
            supports: Capability::ALL.map(answers),
        }
    }

    /// This backend's answer about `capability`.
    #[must_use]
    pub fn support(&self, capability: Capability) -> Support {
        self.supports[capability.index()]
    }

    /// Whether a caller may rely on `capability` now.
    #[must_use]
    pub fn supports(&self, capability: Capability) -> bool {
        self.support(capability).is_yes()
    }

    /// What is missing for `capability`, or `None` when nothing is.
    #[must_use]
    pub fn missing(&self, capability: Capability) -> Option<&'static str> {
        self.support(capability).reason()
    }

    /// Every capability that is not a yes, with the sentence that says why.
    ///
    /// This is the report the host prints and the list `--doctor` shows: what the
    /// backend *cannot* do, named, rather than a mask of what it can.
    pub fn absent(&self) -> impl Iterator<Item = (Capability, &'static str)> {
        let supports = self.supports;
        Capability::ALL.into_iter().filter_map(move |capability| {
            let support = supports[capability.index()];
            support.reason().map(|reason| (capability, reason))
        })
    }

    /// The whole set as a table, one capability per line, with its reason.
    ///
    /// It is a `String` and not a multi-line [`fmt::Display`] for the reason the
    /// display is a single line: a display is written into the middle of a sentence
    /// (`{} cannot present {capability}`), and a report is printed on its own.
    #[must_use]
    pub fn report(&self) -> String {
        let mut report = String::new();
        for capability in Capability::ALL {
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

    /// Refuse a damage report this backend cannot honour.
    ///
    /// A backend that has no damage contract repaints the whole rectangle, so it
    /// accepts [`Damage::Full`] and refuses rectangles *by name*: silently painting
    /// everything when the caller asked for a corner is the kind of degradation that
    /// looks like success, and README.md, the testing and CI chapter asks for a clear error instead.
    pub fn check_damage(&self, damage: &Damage) -> Result<(), BackendError> {
        if damage.is_full() {
            return Ok(());
        }
        match self.support(Capability::DamageRects) {
            Support::Yes => Ok(()),
            Support::Negotiated { reason } | Support::No { reason } => {
                Err(BackendError::Unsupported {
                    capability: Capability::DamageRects,
                    reason,
                })
            }
        }
    }
}

impl fmt::Display for BackendCapabilities {
    /// One line, `gpu-import=no overlays=no video=yes ...`, so two backends can be
    /// compared at a glance; [`BackendCapabilities::report`] is the same table with the
    /// sentences.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (index, capability) in Capability::ALL.iter().enumerate() {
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
