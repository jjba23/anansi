// navigisto-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The engine side of a view: what a backend attaches, and what it produces.
//!
//! A backend is the *display* half of a view and an [`Engine`] is the rendering half.
//! They meet exactly once, at [`ViewBackend::attach`](crate::ViewBackend::attach),
//! where the backend takes a boxed engine and never hands it back: everything after
//! that is either a call the backend makes into the engine (input, a rectangle) or an
//! event the engine queued for the host (a URL, a title, a load state).
//!
//! # Why the trait looks like this
//!
//! README.org, invariant 2 says the view backend never calls the core to draw, route a
//! normal keystroke or scroll; invariant 3 says input goes straight to the engine.  The
//! trait is written so that both are properties of the *signatures*, not of the
//! discipline of whoever writes a backend:
//!
//! - there is no method that takes a callback, a closure or a policy object, so a
//!   keystroke has nowhere to go but the engine;
//! - every call returns a [`Result`] and never a "please continue" instruction, so an
//!   engine cannot ask a caller for permission mid-input;
//! - the trait is object-safe and has one required implementation per engine adapter,
//!   so a backend cannot reach a runtime type it was not given.
//!
//! A host that wanted Scheme on the frame path would have to add a method here, which
//! every engine adapter and every test would see.  That is the point.
//!
//! # What this crate's engine is not
//!
//! The engine is a process plus an adapter (README.org, Section 6).  This trait is the
//! seam the *view* layer needs and nothing more: navigating, reloading, stopping,
//! zooming, evaluating script and reporting events are here because a view cannot be
//! driven without them, while find, downloads, permissions, cookies, print and
//! devtools belong to the control
//! plane (Section 3.1) and the engine's own richer trait, which the engine adapters own
//! (M0-06 onwards).

use std::fmt;

use crate::capabilities::Support;
use crate::frame::Frame;
use crate::geometry::{Rect, Scale, Size};
use crate::ids::ViewId;
use crate::input::{ImeEvent, KeyEvent, PointerEvent, ScrollEvent, WheelEvent};

/// One thing an engine may or may not be able to do.
///
/// This is the *engine's* list, not a backend's ([`Capability`](crate::Capability) is
/// the backend's), because the two answer different questions: a backend answers "can
/// this display path show video", an engine answers "can this engine play it".  A view
/// can do a thing only when both say yes, which is why a backend asks the engine before
/// forwarding anything it needs.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum EngineCapability {
    /// The engine can load a URL.
    Navigate,
    /// The engine can reload the page it is showing.
    Reload,
    /// The engine can stop a load that is in progress.
    Stop,
    /// The engine can zoom the page in its view.
    Zoom,
    /// The engine can run a script in the page and answer with a value.
    Evaluate,
    /// The engine accepts forwarded pointer, wheel, key, text, IME and scroll input.
    ForwardedInput,
    /// The engine produces frames to present.
    Frames,
    /// The engine plays the page's video.
    Video,
    /// The engine can export the page's accessibility tree.
    AccessibilityTree,
}

impl EngineCapability {
    /// Every engine capability, in the order a report prints them.
    pub const ALL: [Self; 9] = [
        Self::Navigate,
        Self::Reload,
        Self::Stop,
        Self::Zoom,
        Self::Evaluate,
        Self::ForwardedInput,
        Self::Frames,
        Self::Video,
        Self::AccessibilityTree,
    ];

    /// The capability's name in a report, an error and a JSON field: kebab-case.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Navigate => "navigate",
            Self::Reload => "reload",
            Self::Stop => "stop",
            Self::Zoom => "zoom",
            Self::Evaluate => "evaluate",
            Self::ForwardedInput => "forwarded-input",
            Self::Frames => "frames",
            Self::Video => "video",
            Self::AccessibilityTree => "accessibility-tree",
        }
    }

    /// Where the capability sits in [`EngineCapability::ALL`].
    const fn index(self) -> usize {
        match self {
            Self::Navigate => 0,
            Self::Reload => 1,
            Self::Stop => 2,
            Self::Zoom => 3,
            Self::Evaluate => 4,
            Self::ForwardedInput => 5,
            Self::Frames => 6,
            Self::Video => 7,
            Self::AccessibilityTree => 8,
        }
    }
}

impl fmt::Display for EngineCapability {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// All of one engine's answers, in [`EngineCapability::ALL`]'s order.
///
/// It has the same shape as [`BackendCapabilities`](crate::BackendCapabilities) and for
/// the same reason (invariant 6: what is absent has a name and a sentence), and it is a
/// separate type because an engine advertised by a backend's table would be a backend
/// claim, not an engine one.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EngineCapabilities {
    supports: [Support; EngineCapability::ALL.len()],
}

impl EngineCapabilities {
    /// The set, built from a function that answers every capability.
    ///
    /// As on the backend side, the function is the only way to build one and the
    /// adapters write it as a `match` with no wildcard arm: an engine capability nobody
    /// answers is a compile error instead of a silent "no".
    #[must_use]
    pub fn declare(answers: impl Fn(EngineCapability) -> Support) -> Self {
        Self {
            supports: EngineCapability::ALL.map(answers),
        }
    }

    /// This engine's answer about `capability`.
    #[must_use]
    pub fn support(&self, capability: EngineCapability) -> Support {
        self.supports[capability.index()]
    }

    /// Whether the engine can do `capability` now.
    #[must_use]
    pub fn supports(&self, capability: EngineCapability) -> bool {
        self.support(capability).is_yes()
    }

    /// What is missing for `capability`, or `None` when nothing is.
    #[must_use]
    pub fn missing(&self, capability: EngineCapability) -> Option<&'static str> {
        self.support(capability).reason()
    }

    /// Every capability that is not a yes, with the sentence that says why.
    pub fn absent(&self) -> impl Iterator<Item = (EngineCapability, &'static str)> {
        let supports = self.supports;
        EngineCapability::ALL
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
        for capability in EngineCapability::ALL {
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

impl fmt::Display for EngineCapabilities {
    /// One line, `navigate=yes evaluate=yes ...`, the counterpart of
    /// [`BackendCapabilities`](crate::BackendCapabilities)'s display.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (index, capability) in EngineCapability::ALL.iter().enumerate() {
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

/// Whether a view's load is beginning, over, or over badly.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum LoadState {
    /// A navigation began.
    Started,
    /// The engine says the load is done.
    Finished,
    /// The engine gave up.
    Failed,
}

impl LoadState {
    /// Every load state, in the order a report prints them.
    pub const ALL: [Self; 3] = [Self::Started, Self::Finished, Self::Failed];

    /// The state's name on the wire, which is `protocol/schema.json`'s spelling
    /// (README.org, Section 5.3).
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Started => "started",
            Self::Finished => "finished",
            Self::Failed => "failed",
        }
    }
}

impl fmt::Display for LoadState {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// Whether the engine wanted a new tab in front of the page that asked for it.
///
/// The protocol spells these `foreground` and `background`; the core decides where
/// the tab lands in its tree, and the disposition only decides whether it becomes
/// the active tab (README.org, Section 4.6).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TabDisposition {
    /// The page asked for a tab in front of it, as `target=_blank` does.
    Foreground,
    /// The page asked for a tab behind it, as many popups do.
    Background,
}

impl TabDisposition {
    /// The disposition's name on the wire, which is `protocol/schema.json`'s spelling.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Foreground => "foreground",
            Self::Background => "background",
        }
    }
}

impl fmt::Display for TabDisposition {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// Something that happened in a view, for the host to pass to the core.
///
/// The five variants are the protocol's five view events (README.org, Section 5.3)
/// and their fields are the schema's, spelled the same way, because the host's whole
/// job with one of these is to put it in a `view.*` message.  They are events and not
/// return values: an engine reports them when it learns them, which is not when a
/// backend called it, so the backend hands them out through
/// [`ViewBackend::poll_events`](crate::ViewBackend::poll_events).
///
/// A URL can change without a load starting (a same-document `pushState`) and a load
/// can start without the URL changing (a reload); that is why the URL event and the
/// load event are separate, exactly as the schema says.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ViewEvent {
    /// The view's current URL changed.
    UrlChanged {
        /// The view that reported it.
        view: ViewId,
        /// The new URL, as the engine spells it.
        url: String,
    },
    /// The page reported a new title, which may be empty.
    TitleChanged {
        /// The view that reported it.
        view: ViewId,
        /// The new title, verbatim from the engine.
        title: String,
    },
    /// The view's load state changed.
    LoadChanged {
        /// The view that reported it.
        view: ViewId,
        /// The new state.
        state: LoadState,
        /// The URL the load is about, repeated so that a core applying coalesced
        /// states out of order still knows which load it is looking at.
        url: String,
        /// The engine's own reason when the load failed, for example a network
        /// error string.  Absent when the engine gave none, because inventing one
        /// would be worse than reporting none.
        error: Option<String>,
    },
    /// The renderer behind the view ended, so the page it was showing is gone.
    ///
    /// The view handle stays valid: a renderer is the engine's process, not the
    /// view's identity, and asking the same view for a document is how a browser
    /// recovers (README.org, Section 6.5).  A crash is not a load state: the load
    /// that was in progress may have ended, but the page on screen did not become
    /// an ordinary failed load, and the core shows a crash page rather than the
    /// error page it builds for one.
    Crashed {
        /// The view that reported it.
        view: ViewId,
        /// The engine's own sentence about the end, for example its termination
        /// status, when it has one.
        reason: Option<String>,
    },
    /// The engine asked for a new tab: a `target=_blank` link, a popup or a script's
    /// `window.open`.  The request is not a navigation of the view that made it --
    /// that page stays where it is -- and the core decides the tab's parent and
    /// activation from its policy.
    NewTabRequest {
        /// The view whose page asked for the tab.
        view: ViewId,
        /// The URL to open in the new tab, as the engine spelled it.
        url: String,
        /// Whether the engine wanted the tab in front of the page.
        disposition: TabDisposition,
    },
}

impl ViewEvent {
    /// The event's name on the wire, which is `protocol/schema.json`'s spelling.
    #[must_use]
    pub fn name(&self) -> &'static str {
        match self {
            Self::UrlChanged { .. } => "view.url-changed",
            Self::TitleChanged { .. } => "view.title-changed",
            Self::LoadChanged { .. } => "view.load-changed",
            Self::Crashed { .. } => "view.crashed",
            Self::NewTabRequest { .. } => "view.new-tab-request",
        }
    }

    /// The view the event is about.
    #[must_use]
    pub const fn view(&self) -> ViewId {
        match self {
            Self::UrlChanged { view, .. }
            | Self::TitleChanged { view, .. }
            | Self::LoadChanged { view, .. }
            | Self::Crashed { view, .. }
            | Self::NewTabRequest { view, .. } => *view,
        }
    }
}

/// Every event name this crate can produce, in the protocol's order.
///
/// The host puts these strings in a `view.*` message, so they are part of the contract
/// and not an implementation detail; `tests/protocol.rs` asserts that this list and
/// `protocol/schema.json`'s host-to-core view events are the same strings.
pub const EVENT_NAMES: [&str; 5] = [
    "view.load-changed",
    "view.title-changed",
    "view.url-changed",
    "view.crashed",
    "view.new-tab-request",
];

/// Why an engine refused a call.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EngineError {
    /// The engine does not have this capability, so the caller should not have asked.
    Unsupported {
        /// Which engine capability is missing.
        capability: EngineCapability,
        /// What the engine needs, in one sentence.
        reason: &'static str,
    },
    /// The engine has no view with this id.
    ///
    /// A backend owns the attach bookkeeping, so this is the engine saying that the two
    /// sides disagree about which views exist -- which is worth a distinct error and not
    /// a generic failure.
    NoView {
        /// The view the engine does not know.
        view: ViewId,
    },
    /// The engine already has this view attached.
    AlreadyAttached {
        /// The view that is already attached.
        view: ViewId,
    },
    /// The engine refused in its own words.
    ///
    /// The sentence is the engine's (or its test double's): a network error, a
    /// scripted double's missing page, a real engine's exit reason.  It is a `String`
    /// because the interesting part of it cannot be known when this crate is compiled,
    /// and a caller must treat it as text to show and not as a value to match.
    Refused {
        /// The engine's own sentence.
        reason: String,
    },
}

impl fmt::Display for EngineError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unsupported { capability, reason } => write!(
                formatter,
                "the engine does not support {capability}: {reason}"
            ),
            Self::NoView { view } => write!(formatter, "the engine has no {view} attached"),
            Self::AlreadyAttached { view } => {
                write!(formatter, "the engine already has {view} attached")
            }
            Self::Refused { reason } => write!(formatter, "the engine refused: {reason}"),
        }
    }
}

impl std::error::Error for EngineError {}

/// The rendering half of a view: one engine adapter's side of the seam.
///
/// Every method is a call *into* the engine and returns when the engine has accepted the
/// call; none of them blocks on the engine's own process (README.org, Section 5.2: engine
/// control runs on per-engine tasks in the real adapters, and this trait is what those
/// tasks are driven through).  A test double implements it synchronously, which is what
/// makes a backend testable without a browser.
///
/// `fmt::Debug` is a supertrait so that a backend can be formatted in a test failure
/// message; an adapter that owns a foreign pointer writes its own implementation.
pub trait Engine: fmt::Debug {
    /// The engine's name as the user sees it: `"chromium"`, `"webkit"`, `"mock"`.
    ///
    /// It is what an error message and `--doctor` print, and it is the same vocabulary
    /// the protocol's `engine` field uses (README.org, Section 1.1).
    fn name(&self) -> &'static str;

    /// What this engine can do, for the backend to check before it asks.
    fn capabilities(&self) -> EngineCapabilities;

    /// Attach the engine to `view`, whose rectangle is `rect` at `scale`.
    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError>;

    /// Destroy the engine's side of `view` and release whatever it holds for it.
    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError>;

    /// Tell the engine whether `view` has the keyboard focus.
    ///
    /// It is ungated: an engine that cannot take focus cannot show a page a user can
    /// type into, so a view without it is not a view this browser has.
    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), EngineError>;

    /// Tell the engine that `view` now sits at `rect` at `scale`.
    ///
    /// The frame path calls this on every present, so that an engine which composes
    /// against its own rectangle never composes against a stale one.
    fn set_view_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError>;

    /// Load `url` in `view`.
    fn navigate(&mut self, view: ViewId, url: &str) -> Result<(), EngineError>;

    /// Reload `view`'s current page.
    ///
    /// This is the engine's own reload, not a navigation to a URL the core holds: the
    /// page keeps its history, its form state and its scroll position as the engine
    /// defines them, and the engine reports how the load went.  [`Engine::navigate`] is
    /// how a URL is loaded; this is how the page the view is already on is asked for
    /// again.
    fn reload(&mut self, view: ViewId) -> Result<(), EngineError>;

    /// Stop the load `view` is running, if one is.
    ///
    /// This is a cancellation of the engine's own load, not a navigation back to the
    /// page that was showing before it: the engine keeps whatever it has already
    /// painted, and reports the load as ended.  Stopping a view with nothing loading is
    /// not an error -- there is simply nothing to cancel.
    fn stop(&mut self, view: ViewId) -> Result<(), EngineError>;

    /// Set `view`'s page zoom to `factor`, where `1.0` is the page's own size.
    ///
    /// This is page zoom, not the view's device scale: the page's layout changes as it
    /// does in a browser's zoom control, and the frame the engine paints is still the
    /// view's rectangle at the display's scale.  `factor` must be finite and greater
    /// than zero; the caller owns the policy range (the core accepts 0.25 through 5.0)
    /// and an adapter that cannot zoom refuses with [`EngineError::Unsupported`] rather
    /// than silently doing nothing.
    fn set_zoom(&mut self, view: ViewId, factor: f64) -> Result<(), EngineError>;

    /// Run `script` in `view`'s page and answer with the result, as text.
    fn evaluate(&mut self, view: ViewId, script: &str) -> Result<String, EngineError>;

    /// The next frame the engine produced for `view`, if it produced one.
    ///
    /// `Ok(None)` is not a failure: a child-view engine's surface is always live and it
    /// has nothing to hand over, and an engine between two paints has nothing new.
    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError>;

    /// The pointer did something in `view`.
    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), EngineError>;

    /// The wheel turned in `view`.
    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), EngineError>;

    /// A key went down or up in `view`.
    fn key(&mut self, view: ViewId, event: &KeyEvent) -> Result<(), EngineError>;

    /// `text` was committed in `view`: typed characters, or a composition's result.
    ///
    /// Text is a string and not a type of its own because committed text has no phases:
    /// it is text, or it is nothing.
    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError>;

    /// The input method did something in `view`.
    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), EngineError>;

    /// `view` was scrolled by a gesture.
    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), EngineError>;

    /// Append every event the engine has queued since the last call to `out`, and
    /// answer how many were appended.
    ///
    /// It drains rather than peeks: an event delivered twice would make the core apply a
    /// title change it already has, and the schema's events are coalescible, not
    /// idempotent by accident.
    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize;
}

/// A frame's device size at `scale`, from its logical size.
///
/// It is a free function and not a method on [`Frame`] because a frame's size is already
/// in device pixels: this is for the engines and doubles that have a rectangle and a
/// scale and need to say how big the picture will be, which is one line they would
/// otherwise each write with a different rounding.
#[must_use]
pub fn device_size(rect: Rect, scale: Scale) -> Size {
    Size::new(scale.pixels(rect.width()), scale.pixels(rect.height()))
}
