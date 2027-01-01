// anansi-host -- the views this host has open, and the engine that renders them.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host's half of the three view methods, against the one engine this build can
//! really drive (README.md, the display backends, the IPC and Chromium; tasks M0-05 and M1-06).
//!
//! `view.create`, `view.command` and `view.destroy` are the core's whole vocabulary
//! for a page, and until this module existed the host answered all three with
//! `capability-missing` because there was no engine to attach.  There still is no
//! *Chromium*: the adapter is M0-06's and ADR-041 pins where the distribution comes
//! from.  What there is, and what this module drives, is the scripted double
//! ([`anansi_engine_mock`]) -- the same engine the conformance suite of M1-06 is
//! proved against -- behind an explicit `ANANSI_ENGINE=mock`.
//!
//! That is what makes `maak demo` possible: the real launcher starts the real host
//! and the real core, the core opens a URL by name through the real command registry,
//! the host attaches a real view to a real display backend, the engine reports
//! `view.load-changed` and `view.title-changed`, and the core applies them.  Nothing
//! in that sentence is a stub except the pixels, which is exactly what a walking
//! skeleton is for.
//!
//! # Why the double is opt-in
//!
//! A browser that opened a page nothing renders because no engine was installed would
//! be the silent approximation README.md, the engine capability matrix refuses.  So the default
//! engine stays `chromium`, an absent one still answers `capability-missing` with the
//! reason that names M0-06, and the double is reached only by asking for it by name.
//!
//! # The find, and the two ways of answering it (M2-04)
//!
//! `view.command find` is the one command with two implementations.  An engine that
//! claims [`anansi_view::EngineCapability::Find`] searches its own page -- Chromium's
//! own find, or the double's title -- and reports its count as `view.find-changed` on the
//! frame clock, because a real engine counts as it searches and can revise the number.
//! The two searches no engine's native find takes are the host's: a regular expression
//! (README.md, the engine capability matrix says nobody's native find takes one) and any search at all on
//! an engine that can only evaluate a script.  Those are counted by the content script in
//! [`crate::find`], which is engine-neutral host code that runs inside the page, counts
//! text and highlights it without mutating the document.  An engine with neither
//! capability is refused with the capability's own name -- `find` -- because a missing
//! capability is a named error and never a silent no-op (invariant 6).
//!
//! # The events the core sends (M1-01, M1-09)
//!
//! The other direction of the same conversation is the core's to start: frames,
//! windows and splits are core state (the object model, invariant 4), so the core lays a
//! frame out and *tells* this host where each view sits (`view.show`), which view is
//! visible (`view.hide`), which view the keyboard belongs to (`view.focus`), what
//! the horizontal tab strip is (`tab.strip`), and what prompt is open (`prompt`,
//! and `prompt.close` when it closes).
//! [`Browser::apply_event`] applies the
//! view events to the display backend and the control handle, which are the same
//! engine reached two ways, so that the surface and the plane that commands it cannot
//! disagree about where a view is or who has focus; the strip is state the chrome
//! draws, and this host never decides which row is current.
//!
//! None is a request: they arrive as events, they carry no id, and nothing answers
//! them (the transport's half is `serve_with_notifications`, the request loop's half is
//! [`crate::serve`]).  A view is attached hidden and at the whole window when the core
//! first asks for it, because the core has not placed it at that moment; the first
//! `view.show` is both its placement and the moment it becomes visible, and nothing
//! here invents a rectangle for a view the core has already placed.
//!
//! # The control handle
//!
//! A view's engine is *moved into* the display backend and never handed back
//! ([`anansi_view::ViewBackend::attach`]), while navigating and evaluating travel
//! on the control plane (the three planes).  The double is a handle -- a clone reaches the
//! same engine -- so this module keeps one clone for the control plane and gives
//! another to the backend.  A real adapter will bring its own control handle, and
//! this struct is where that lands (M0-06); nothing else in the host assumes the
//! double's shape.

use std::collections::{BTreeSet, VecDeque};
use std::fs;
use std::io::{self, Write as _};
use std::path::Path;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use anansi_chrome::{
    ChromeLayout, ChromeState, ChromeWindow, DisplayInfo, Echo, Faces, KeyClaims, ModeLine,
    PageEvent, PageFrame, PageInput, PageSurface, Pane, Prompt, TabAction, TabPlacement, TabStrip,
    WhichKey, WhichKeyRow, WindowState,
};
use anansi_engine_mock::{MockEngine, Script};
use anansi_input::{Chord, Focus, Key, Route, Router, Snapshot};
use anansi_ipc::{ErrorBody, ErrorKind, EventName, Outgoing};
use anansi_view::{
    Bitmap, Damage, Engine as _, EngineCapability, FindRequest, Frame, FrameSerial, ImeEvent,
    KeyEvent, KeyState, LoadState, Point, PointerAction, PointerButton, RecordingSurface, Rect,
    RequestAction, RequestRule, Scale, ScrollEvent, Size, ViewBackend as _, ViewEvent, ViewId,
};
use anansi_view_native::NativeBackend;

use crate::NAME;
use crate::downloads::Downloads;
use crate::policy::{Action as PolicyAction, Bundle, ContentKind, ContentRule, When};

/// How many engine events a view holds before the frame clock sends them to the core.
///
/// The clock drains them every frame, and the serving loop coalesces the ones it took
/// into its bounded outbox; sixty-four is more than a page's title and load changes
/// between two ticks, and a bound is what keeps a page that renames itself every frame
/// from growing the host without limit (ADR-045).
const PENDING_EVENTS: usize = 64;

/// Logical points one wheel notch scrolls, before the host eases it over frames.
///
/// A notch is not a page step: eighty points is about two lines at a common text
/// size, and the easing turns the single jump into a glide that starts at once and
/// settles within a quarter of a second.  Trackpad gestures keep their own
/// fractional points and are forwarded as they arrive.
const WHEEL_NOTCH_POINTS: f64 = 80.0;

/// The share of the pending scroll distance a frame consumes, and the most points
/// a single frame moves.
///
/// The 16 ms frame clock runs at about sixty frames a second, so taking 28% of what
/// is left gives a short decelerating tail instead of a jump, while the cap keeps a
/// page key from moving more than a comfortable glance in one frame.
const SCROLL_EASE: f64 = 0.28;
const SCROLL_MAX_STEP: f64 = 72.0;

/// The largest pending scroll distance, in logical points, one axis may carry.
///
/// The schema bounds a `scroll` request's axes by the same number; the host keeps
/// its own pending value within the bound so a fast wheel burst cannot queue an
/// unbounded distance.
const SCROLL_LIMIT: f64 = 100_000.0;

/// A page's pending eased scroll, in logical points, one value per view.
///
/// Wheel notches and `view.command scroll` add to it; [`Browser::tick`] moves the
/// engine by one eased step per frame.  Positive deltas are down and right, the
/// contract's direction.  The steps are whole points once a distance is larger than
/// one point, so an engine that rounds a wheel delta to whole pixels -- CEF's
/// `send_mouse_wheel_event` -- does not lose a fraction every frame; the final
/// remainder under one point is sent as itself.
#[derive(Debug, Default)]
struct SmoothScroll {
    delta_x: f64,
    delta_y: f64,
}

impl SmoothScroll {
    /// Add a distance to the pending scroll, clamped to the protocol's bound.
    fn add(&mut self, delta_x: f64, delta_y: f64) {
        if delta_x.is_finite() {
            self.delta_x = (self.delta_x + delta_x).clamp(-SCROLL_LIMIT, SCROLL_LIMIT);
        }
        if delta_y.is_finite() {
            self.delta_y = (self.delta_y + delta_y).clamp(-SCROLL_LIMIT, SCROLL_LIMIT);
        }
    }

    /// Drop any scroll in flight, because the page is changing or going away.
    fn clear(&mut self) {
        self.delta_x = 0.0;
        self.delta_y = 0.0;
    }

    /// Return the next frame's move, or `None` when nothing is pending.
    fn step(&mut self) -> Option<(f64, f64)> {
        if self.delta_x == 0.0 && self.delta_y == 0.0 {
            return None;
        }
        let delta_x = Self::axis(&mut self.delta_x);
        let delta_y = Self::axis(&mut self.delta_y);
        Some((delta_x, delta_y))
    }

    /// Take one axis's eased step from its pending distance.
    fn axis(pending: &mut f64) -> f64 {
        let remaining = *pending;
        if remaining == 0.0 {
            return 0.0;
        }
        let sent = if remaining.abs() <= 1.0 {
            remaining
        } else {
            let desired = (remaining * SCROLL_EASE).clamp(-SCROLL_MAX_STEP, SCROLL_MAX_STEP);
            let rounded = desired.round();
            if rounded == 0.0 {
                remaining.signum()
            } else {
                rounded
            }
        };
        *pending = remaining - sent;
        if pending.abs() < 0.05 {
            *pending = 0.0;
        }
        sent
    }
}

/// The most rows a `chrome.rows` event may carry, as the schema says.
///
/// The core already sends at most this many (its own bound is the same number), so
/// this is the host's half of one rule: a peer that sent more would be one the
/// schema and the code agree to refuse, by name, rather than draw an echo bar no
/// window has room for.
const ECHO_ROWS_MAX: usize = 20;

/// The longest window title `chrome.mode-line` may carry, as the schema says.
const MODE_LINE_TITLE_MAX: usize = 4000;

/// The most spans a `chrome.mode-line` event may carry, as the schema says.
///
/// A mode line is a handful of facts -- the buffer's name, the modes on it, the
/// load state, the title and the address -- so a peer that sent more would be one
/// the schema and the code agree to refuse, by name, rather than draw a row no
/// window has room for (ADR-051).
const MODE_LINE_SPANS_MAX: usize = 16;

/// The variable that names the engine this host drives.
///
/// `chromium` (the default) is what a user asked for and what this build cannot yet
/// attach, so its views answer `capability-missing`; `mock` is the scripted double,
/// which renders nothing and reports everything, and exists so that the pipeline can
/// be run and read end to end before an adapter lands.
pub const ENGINE_VARIABLE: &str = "ANANSI_ENGINE";

/// The engine a host with nothing configured drives.  It is the one the user's
/// request means, not the one this build can reach.
pub const DEFAULT_ENGINE: &str = "chromium";

/// The rectangle a view is attached at before the core has placed it.
///
/// A view's rectangle is the core's to decide (`view.show`, applied by
/// [`Browser::apply_event`]), because a split is core state.  The core asks for a view
/// *before* it lays the frame out, though, and a backend has to be told where a view is
/// when its engine is attached: this is the whole window, which is the one rectangle
/// the host knows and the one the core divides.  One place, so that the first split has
/// a number to divide instead of a literal to find.
fn window_rect() -> Rect {
    Rect::from_size(Size::new(1280, 800))
}

/// The scale a host presents at before a window has reported its display.
///
/// It is one device pixel per logical point: a session with no window, or one whose
/// window has not said what display it is on yet, draws at the unscaled size the frames
/// have always been.  Once the window reports its display, [`Browser::scale`] carries the
/// surface's real scale (M7-04, ADR-083).
fn default_scale() -> Scale {
    Scale::new(1.0).expect("1.0 is a scale")
}

/// The engine names `protocol/schema.json` `$defs.engine` declares, in its order.
/// The host may announce only one of these in `hello-ack`; a name outside the
/// protocol belongs in `from_name`'s absent reason, never on the wire.  A test
/// reads the schema and compares it with this list, so the two cannot drift.
const ENGINE_NAMES: &[&str] = &["chromium", "webkit", "servo", "mock"];

/// The permission kinds the core records and the engine asks about.
///
/// This is the schema's `kind` enum and the core's vocabulary in one list: a
/// decision naming anything else is malformed, not a permission to store.
const PERMISSION_KINDS: [&str; 8] = [
    "camera",
    "microphone",
    "geolocation",
    "notifications",
    "clipboard-read",
    "fullscreen",
    "pointer-lock",
    "downloads",
];

/// Which engine this host was asked to drive.
#[derive(Clone, Debug)]
pub enum Engines {
    /// The scripted double, by explicit request: `ANANSI_ENGINE=mock`.
    ///
    /// It carries the double's handle for the same reason the Chromium arm does: a view's
    /// engine is a handle to the one engine this host drives, so two views share the
    /// double's script, views and record, and a test can read what the pages were told
    /// (ADR-045).
    Mock(MockEngine),
    /// Chromium through CEF, when this build carries the adapter (ADR-041) and a
    /// distribution is configured.  It owns CEF's thread, so a host that drives it
    /// runs a current-thread runtime on the thread that initialised it (ADR-042).
    #[cfg(feature = "cef-runtime")]
    Chromium(anansi_engine_chromium_cef::ChromiumEngine),
    /// WebKit through WebKitGTK 6.0, when this build carries the adapter (ADR-064).
    /// GTK owns its thread the way CEF owns Chromium's, so a host that drives it
    /// runs a current-thread runtime on the thread that initialised GTK.
    ///
    /// This is the off-screen adapter: each view is a widget in a minimised window of
    /// its own and its pixels reach the window through the page surface (ADR-064,
    /// ADR-044).  A session with a window hosts WebKit *in* the window instead
    /// (`Engines::Hosted`), and this arm is what a windowless session -- `maak webkit`,
    /// the conformance suite, the probe, the budget bench and the `frame` backend --
    /// drives.
    #[cfg(feature = "webkit-runtime")]
    WebKit(anansi_engine_webkit::WebKitEngine),
    /// WebKit hosted in the chrome window's own process (ADR-080).
    ///
    /// The window owns GTK 4 and its main thread, so a native `WebKitWebView` can be
    /// the pane a person looks at only there.  Every call the host makes into this
    /// engine crosses the window's pipe ([`anansi_chrome::WindowEngine`]): page
    /// control stays on the control plane, and frames never cross at all because the
    /// widget paints itself.
    #[cfg(feature = "webkit-runtime")]
    Hosted(Box<anansi_chrome::WindowEngine>),
    /// Servo through `libservo`, when this build carries the experimental adapter
    /// (M12, ADR-082).  `libservo` is `Rc`-based and driven on the thread that
    /// bootstrapped it, so a host that drives it runs a current-thread runtime.
    #[cfg(feature = "servo-runtime")]
    Servo(anansi_engine_servo::ServoEngine),
    /// An engine this build cannot attach, with the reason a user reads.
    Absent {
        /// The engine that was asked for, as the variable spelled it.
        name: String,
        /// Why this build cannot drive it.
        reason: String,
    },
}

/// Two answers name the same engine when they name the same engine.
///
/// The comparison is by name and not by value because an engine is a process: two
/// handles to one Chromium are one engine, and a `PartialEq` derived over a handle
/// would compare pointers and call them unequal.
impl PartialEq for Engines {
    fn eq(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Mock(_), Self::Mock(_)) => true,
            #[cfg(feature = "cef-runtime")]
            (Self::Chromium(_), Self::Chromium(_)) => true,
            #[cfg(feature = "webkit-runtime")]
            (Self::WebKit(_), Self::WebKit(_)) => true,
            #[cfg(feature = "webkit-runtime")]
            (Self::Hosted(_), Self::Hosted(_)) => true,
            #[cfg(feature = "servo-runtime")]
            (Self::Servo(_), Self::Servo(_)) => true,
            (Self::Absent { name: one, .. }, Self::Absent { name: other, .. }) => one == other,
            _ => false,
        }
    }
}

impl Eq for Engines {}

/// Why a save-page call did not write a file.
///
/// The two answers are different facts: this host has no engine that can save a
/// page, or the engine it drives refused the write it was asked for.  The command
/// arm maps the first to the protocol's named capability refusal and the second to
/// the engine's own sentence, so a missing engine is not reported as a bad request.
#[derive(Debug)]
pub(crate) enum SavePageError {
    /// This host has no engine that can write a page.
    Unavailable(String),
    /// The engine answered with its own refusal.
    #[cfg_attr(not(feature = "cef-runtime"), allow(dead_code))]
    Engine(anansi_view::EngineError),
}

impl Engines {
    /// What the engine this host drives can do, without reaching a view.
    ///
    /// The host asks before it accepts a policy naming a document-start preload, so
    /// the refusal is the engine's own capability answer and not a failed call.
    fn capabilities(&self) -> anansi_view::EngineCapabilities {
        match self {
            Self::Mock(engine) => engine.capabilities(),
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(engine) => engine.capabilities(),
            #[cfg(feature = "webkit-runtime")]
            Self::WebKit(engine) => anansi_view::Engine::capabilities(engine),
            #[cfg(feature = "webkit-runtime")]
            Self::Hosted(engine) => anansi_view::Engine::capabilities(engine.as_ref()),
            #[cfg(feature = "servo-runtime")]
            Self::Servo(engine) => anansi_view::Engine::capabilities(engine),
            Self::Absent { .. } => anansi_view::Engine::capabilities(&NoEngine),
        }
    }

    /// Install the bundle's request rules in the engine this host drives.
    ///
    /// One call is enough because the host holds one engine: every view's handle
    /// is a clone of it, and both adapters keep their rule table in the engine
    /// rather than in the handle.  An absent engine accepts the call and stores
    /// nothing, because there is no browser to apply it to; the rules still travel
    /// to `Browser::intercept`, so a later view (which cannot exist without an
    /// engine) would receive them.
    fn set_intercept_rules(
        &mut self,
        rules: &[RequestRule],
    ) -> Result<(), anansi_view::EngineError> {
        match self {
            Self::Mock(engine) => engine.set_intercept_rules(rules),
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(engine) => engine.set_intercept_rules(rules),
            #[cfg(feature = "webkit-runtime")]
            Self::WebKit(engine) => engine.set_intercept_rules(rules),
            #[cfg(feature = "webkit-runtime")]
            Self::Hosted(engine) => {
                anansi_view::Engine::set_intercept_rules(engine.as_mut(), rules)
            }
            #[cfg(feature = "servo-runtime")]
            Self::Servo(engine) => engine.set_intercept_rules(rules),
            Self::Absent { .. } => Ok(()),
        }
    }

    /// The engine the environment asks for.
    ///
    /// An unset variable means `chromium`, because that is what anansi is: an
    /// engine it cannot attach yet is an honest absence, and a build that quietly
    /// picked a different one would be answering a question nobody asked.
    #[must_use]
    pub fn from_environment() -> Self {
        Self::from_name(&Self::requested_name())
    }

    /// The engine name the environment asks for, without building it.
    ///
    /// The handshake has to tell the core which engine the host drives *before*
    /// the engine is built, because the ack is the transport's and the browser is
    /// constructed after the connection is accepted.  This is the same decision
    /// [`Engines::from_environment`] makes, read one step earlier: the variable,
    /// or `chromium` when it is unset or empty.
    #[must_use]
    pub fn requested_name() -> String {
        std::env::var(ENGINE_VARIABLE)
            .ok()
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| DEFAULT_ENGINE.to_owned())
    }

    /// The name to put in `hello-ack`: the requested engine when the schema names
    /// it, and nothing when the variable held something else.
    ///
    /// The ack's `engine` field is the schema's engine enum, so announcing an
    /// unknown word would be a host writing a message its own contract refuses.  A
    /// host configured with an unknown name still reports the reason later, from
    /// `view.create`'s `capability-missing`; the core keeps its default in the
    /// meantime, which is the same answer an older host gets.
    #[must_use]
    pub fn announced_name() -> Option<String> {
        let name = Self::requested_name();
        ENGINE_NAMES.contains(&name.as_str()).then_some(name)
    }

    /// The same decision, from a name: the table the environment is read through.
    #[must_use]
    pub fn from_name(name: &str) -> Self {
        match name {
            "mock" => Self::Mock(MockEngine::new(Script::new().answering_any_url())),
            "chromium" => Self::chromium(name),
            "webkit" => Self::webkit(name),
            "servo" => Self::servo(name),
            other => Self::Absent {
                name: other.to_owned(),
                reason: format!(
                    "{other} is not an engine this host knows; the ones it does are chromium, webkit, servo and mock"
                ),
            },
        }
    }

    /// Chromium, or the reason this build cannot drive it.
    ///
    /// Two reasons and not one: a build without the adapter says so, and a build
    /// with it says what CEF itself said -- a distribution that is not there, or an
    /// initialisation that refused to start (the sandbox is never disabled to make
    /// it start).
    #[cfg(feature = "cef-runtime")]
    fn chromium(name: &str) -> Self {
        match anansi_engine_chromium_cef::ChromiumEngine::new() {
            Ok(engine) => Self::Chromium(engine),
            Err(reason) => Self::Absent {
                name: name.to_owned(),
                reason: reason.to_owned(),
            },
        }
    }

    #[cfg(not(feature = "cef-runtime"))]
    fn chromium(name: &str) -> Self {
        Self::Absent {
            name: name.to_owned(),
            reason: anansi_engine_chromium_cef::UNAVAILABLE_REASON.to_owned(),
        }
    }

    /// WebKit, or the reason this build cannot drive it.
    ///
    /// Two reasons and not one: a build without `webkit-runtime` says so, and a build
    /// with it says what GTK said -- no display it could open, because the adapter
    /// renders through a GTK surface (ADR-064).
    #[cfg(feature = "webkit-runtime")]
    fn webkit(name: &str) -> Self {
        match anansi_engine_webkit::WebKitEngine::new() {
            Ok(engine) => Self::WebKit(engine),
            Err(reason) => Self::Absent {
                name: name.to_owned(),
                reason: reason.to_owned(),
            },
        }
    }

    #[cfg(not(feature = "webkit-runtime"))]
    fn webkit(name: &str) -> Self {
        Self::Absent {
            name: name.to_owned(),
            reason: anansi_engine_webkit::UNAVAILABLE_REASON.to_owned(),
        }
    }

    /// Servo, or the reason this build cannot drive it.
    ///
    /// The experimental engine (M12, ADR-082): a build without `servo-runtime` says
    /// so, and a build with it says what `libservo` said -- the bootstrap refuses
    /// when it did not run on this thread.
    #[cfg(feature = "servo-runtime")]
    fn servo(name: &str) -> Self {
        match anansi_engine_servo::ServoEngine::new() {
            Ok(engine) => Self::Servo(engine),
            Err(reason) => Self::Absent {
                name: name.to_owned(),
                reason: reason.to_owned(),
            },
        }
    }

    #[cfg(not(feature = "servo-runtime"))]
    fn servo(name: &str) -> Self {
        Self::Absent {
            name: name.to_owned(),
            reason: anansi_engine_servo::UNAVAILABLE_REASON.to_owned(),
        }
    }

    /// The engine's name, for a log line or an error sentence.
    #[must_use]
    pub fn name(&self) -> &str {
        match self {
            Self::Mock(_) => "mock",
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(_) => "chromium",
            #[cfg(feature = "webkit-runtime")]
            Self::WebKit(_) | Self::Hosted(_) => "webkit",
            #[cfg(feature = "servo-runtime")]
            Self::Servo(_) => "servo",
            Self::Absent { name, .. } => name,
        }
    }

    /// Why this build cannot drive it, when it cannot.
    #[must_use]
    pub fn reason(&self) -> Option<&str> {
        match self {
            Self::Mock(_) => None,
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(_) => None,
            #[cfg(feature = "webkit-runtime")]
            Self::WebKit(_) | Self::Hosted(_) => None,
            #[cfg(feature = "servo-runtime")]
            Self::Servo(_) => None,
            Self::Absent { reason, .. } => Some(reason),
        }
    }

    /// Every download report the engine has queued since the last call, oldest first.
    ///
    /// It is the adapter's own interface and not [`anansi_view::Engine`]'s: a download
    /// is a control-plane report, not a view event, so the renderer seam is unchanged
    /// and each adapter states whether it can write one (M4-09).  An absent engine has
    /// nothing to report and says so by answering nothing, which is the truth and not
    /// a silent failure: there is no engine process to have a download.
    pub fn take_downloads(&mut self) -> Vec<anansi_view::DownloadUpdate> {
        match self {
            Self::Mock(engine) => engine.take_downloads(),
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(engine) => engine.take_downloads(),
            #[cfg(feature = "webkit-runtime")]
            Self::WebKit(engine) => engine.take_downloads(),
            #[cfg(feature = "webkit-runtime")]
            Self::Hosted(engine) => engine.take_downloads(),
            #[cfg(feature = "servo-runtime")]
            Self::Servo(_) => Vec::new(),
            Self::Absent { .. } => Vec::new(),
        }
    }

    /// Ask the engine to cancel download `id`.
    ///
    /// # Errors
    ///
    /// The engine's own refusal, which the host turns into a sentence naming the
    /// download.  An absent engine refuses with the reason this build cannot drive one,
    /// because "no download called d1" would be a misleading way to say "there is no
    /// engine".
    pub fn cancel_download(&mut self, id: &str) -> Result<(), anansi_view::EngineError> {
        match self {
            Self::Mock(engine) => engine.cancel_download(id),
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(engine) => engine.cancel_download(id),
            #[cfg(feature = "webkit-runtime")]
            Self::WebKit(engine) => engine.cancel_download(id),
            #[cfg(feature = "webkit-runtime")]
            Self::Hosted(engine) => engine.cancel_download(id),
            #[cfg(feature = "servo-runtime")]
            Self::Servo(_) => Err(anansi_view::EngineError::Refused {
                reason: format!(
                    "the experimental Servo adapter installs no download delegate, so download {id} \
                     was never started"
                ),
            }),
            Self::Absent { name, reason } => Err(anansi_view::EngineError::Refused {
                reason: format!("{name} has no engine process to cancel a download: {reason}"),
            }),
        }
    }

    /// Save one view as a PDF or a BMP screenshot.
    ///
    /// The two formats are one control-plane action with one destination: the core
    /// chooses the kind from the path's suffix and this host passes both to the
    /// adapter, so there is no second place where a `.pdf` path can become a BMP.
    /// The scripted double has no page to save and refuses by name rather than
    /// writing a placeholder that would look like a capture.
    ///
    /// # Errors
    ///
    /// [`SavePageError::Unavailable`] when this host has no engine that can save,
    /// or [`SavePageError::Engine`] when the adapter refuses the write it was asked
    /// for.
    pub(crate) fn save_page(
        &mut self,
        view: ViewId,
        kind: &str,
        path: &Path,
    ) -> Result<(), SavePageError> {
        // The arguments are unused without the CEF feature: the double refuses and
        // an absent engine is refused before this method is called.
        let _ = (view, kind, path);
        match self {
            Self::Mock(_) => Err(SavePageError::Unavailable(
                "the scripted double has no page to save; run the Chromium engine to write a PDF or a screenshot"
                    .to_owned(),
            )),
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(engine) => match kind {
                "pdf" => engine.print_pdf(view, path).map_err(SavePageError::Engine),
                "screenshot" => engine.save_screenshot(view, path).map_err(SavePageError::Engine),
                other => Err(SavePageError::Engine(anansi_view::EngineError::Refused {
                    reason: format!(
                        "the Chromium adapter has no save format called {other}; use pdf or screenshot"
                    ),
                })),
            },
            #[cfg(feature = "webkit-runtime")]
            Self::WebKit(engine) => match kind {
                "pdf" => engine.print_pdf(view, path).map_err(SavePageError::Engine),
                "screenshot" => engine.save_screenshot(view, path).map_err(SavePageError::Engine),
                other => Err(SavePageError::Engine(anansi_view::EngineError::Refused {
                    reason: format!(
                        "the WebKit adapter has no save format called {other}; use pdf or screenshot"
                    ),
                })),
            },
            // The window-hosted engine answers the same two formats and refuses the
            // rest by the same sentence: one host, one vocabulary (ADR-080).
            #[cfg(feature = "webkit-runtime")]
            Self::Hosted(engine) => match kind {
                "pdf" | "screenshot" => engine
                    .save_page(view, kind, path)
                    .map_err(SavePageError::Engine),
                other => Err(SavePageError::Engine(anansi_view::EngineError::Refused {
                    reason: format!(
                        "the WebKit adapter has no save format called {other}; use pdf or screenshot"
                    ),
                })),
            },
            #[cfg(feature = "servo-runtime")]
            Self::Servo(engine) => match kind {
                "screenshot" => engine
                    .save_screenshot(view, path)
                    .map_err(SavePageError::Engine),
                "pdf" => Err(SavePageError::Engine(anansi_view::EngineError::Refused {
                    reason: "the experimental Servo adapter has no print-to-PDF path; \
                             save-page kind screenshot writes a BMP"
                        .to_owned(),
                })),
                other => Err(SavePageError::Engine(anansi_view::EngineError::Refused {
                    reason: format!(
                        "the experimental Servo adapter has no save format called {other}; \
                         use screenshot"
                    ),
                })),
            },
            Self::Absent { name, reason } => Err(SavePageError::Unavailable(format!(
                "{name} has no engine process to save a page: {reason}"
            ))),
        }
    }
}

/// The engine of a view the host refused to create.
///
/// It cannot be reached -- `Browser::create_for` answers `capability-missing` before
/// it builds one -- and it exists so that the engine table's absent case has a value
/// that refuses rather than a panic in a library that a test could trip.
#[derive(Debug)]
struct NoEngine;

impl anansi_view::Engine for NoEngine {
    fn name(&self) -> &'static str {
        "none"
    }

    fn capabilities(&self) -> anansi_view::EngineCapabilities {
        anansi_view::EngineCapabilities::declare(|capability| anansi_view::Support::No {
            reason: match capability {
                anansi_view::EngineCapability::Navigate
                | anansi_view::EngineCapability::Reload
                | anansi_view::EngineCapability::Stop
                | anansi_view::EngineCapability::Zoom
                | anansi_view::EngineCapability::Evaluate
                | anansi_view::EngineCapability::Preload
                | anansi_view::EngineCapability::Find
                | anansi_view::EngineCapability::ForwardedInput
                | anansi_view::EngineCapability::Frames
                | anansi_view::EngineCapability::Video
                | anansi_view::EngineCapability::AccessibilityTree
                | anansi_view::EngineCapability::Permissions
                | anansi_view::EngineCapability::Devtools
                | anansi_view::EngineCapability::Proxy
                | anansi_view::EngineCapability::Storage => {
                    "this host has no engine process to attach"
                }
            },
        })
    }

    fn attach(
        &mut self,
        _view: ViewId,
        _rect: Rect,
        _scale: Scale,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::Refused {
            reason: "this host has no engine process to attach".to_owned(),
        })
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn focus(&mut self, view: ViewId, _focused: bool) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn set_view_rect(
        &mut self,
        view: ViewId,
        _rect: Rect,
        _scale: Scale,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn navigate(&mut self, view: ViewId, _url: &str) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn reload(&mut self, view: ViewId) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn stop(&mut self, view: ViewId) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn set_zoom(&mut self, view: ViewId, _factor: f64) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn evaluate(
        &mut self,
        view: ViewId,
        _script: &str,
    ) -> Result<String, anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn find(
        &mut self,
        view: ViewId,
        _request: &anansi_view::FindRequest,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn set_proxy(
        &mut self,
        view: ViewId,
        _proxy: &anansi_view::ProxyConfig,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn clear_storage(
        &mut self,
        view: ViewId,
        _origin: &str,
    ) -> Result<anansi_view::StorageReport, anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn take_frame(
        &mut self,
        _view: ViewId,
    ) -> Result<Option<anansi_view::Frame>, anansi_view::EngineError> {
        Ok(None)
    }

    fn pointer(
        &mut self,
        view: ViewId,
        _event: &anansi_view::PointerEvent,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn wheel(
        &mut self,
        view: ViewId,
        _event: &anansi_view::WheelEvent,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn key(
        &mut self,
        view: ViewId,
        _event: &anansi_view::KeyEvent,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn text(&mut self, view: ViewId, _text: &str) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn ime(
        &mut self,
        view: ViewId,
        _event: &anansi_view::ImeEvent,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn scroll(
        &mut self,
        view: ViewId,
        _event: &anansi_view::ScrollEvent,
    ) -> Result<(), anansi_view::EngineError> {
        Err(anansi_view::EngineError::NoView { view })
    }

    fn drain_events(&mut self, _out: &mut Vec<ViewEvent>) -> usize {
        0
    }
}

/// One view this host has open.
///
/// The handle is the string the protocol carries (`"v1"`), the id is the display
/// layer's own newtype, and the engine is the control-plane handle.  They are three
/// because they answer three questions: which view the core means, which view the
/// backend knows, and which engine to command.
#[derive(Debug)]
struct OpenView {
    handle: String,
    id: ViewId,
    /// The control-plane handle: `view.command` drives this, and `collect` drains
    /// its events.  It is boxed because the engine is the environment's choice and
    /// not this struct's.
    engine: Box<dyn anansi_view::Engine>,
    /// Where the core has placed this view, kept here as well as in the backend so
    /// that a test and a diagnostic can read it without reaching into a surface.  It
    /// is [`window_rect`] until the first `view.show` arrives.
    rect: Rect,
    /// Whether the core has told this host that this view has the keyboard focus.
    focused: bool,
    /// The id of the core buffer this view shows, once the core has named one in
    /// `view.show`.  It is how the window tells a split whose panes share one page
    /// from one whose panes show different pages: two panes with different ids are
    /// drawn as an independent split.  `None` before the first `view.show`.
    buffer: Option<String>,
    /// Whether this view is currently in the window.  A view stays open and keeps its
    /// engine, page and scroll position when the core hides it for a tab switch; only
    /// the drawing (and the mode line's choice of a view) skips it.
    visible: bool,
    /// Whether the core suspended this view: its engine surface and control handle are
    /// gone, and only the record -- the handle, rectangle and last page facts -- remains
    /// for `view.resume` to rebuild from (M1-10).  Suspension always clears focus.
    suspended: bool,
    /// The URL the engine last reported, or the one the last navigation named: what
    /// the engine is showing, and `None` before the view has been anywhere.
    url: Option<String>,
    /// The readable address for the URL the engine is showing, when a navigation
    /// carried one.  Internal pages are `data:` documents whose URL is not meant for
    /// a person, so the core names the address the mode line should say instead.  It
    /// lasts until the engine reports a different URL.
    display: Option<String>,
    /// The load state to show with `display`, when the core sent one.  An error
    /// page's document finishes loading while the address it explains is still
    /// failed; without this the chrome would say `finished` over a failed address.
    display_state: Option<LoadState>,
    /// The title the page last reported.  Empty is a title of length zero, not an
    /// absent one: the window draws what the page said (README.md, the IPC).
    title: String,
    /// The load state the engine last reported, `None` before any navigation.
    load: Option<LoadState>,
    /// The engine's frame this view is showing, or `None` before its first paint: the
    /// window draws the page that frame's serial names (ADR-044).
    frame: Option<PageFrame>,
    /// Events the ticker drained before the serving loop sent them, oldest first.  The
    /// window reads the facts they set at once; the serving loop sends the events
    /// themselves with its next tick.  The list is bounded: a page that renames itself
    /// every frame must not grow the host without limit, and the oldest events are the
    /// ones a later tick has least use for (ADR-045).
    pending: VecDeque<Outgoing>,
    /// The eased page scroll waiting for the frame clock (ADR-087).
    scroll: SmoothScroll,
    /// The pointer shape the page last asked for, as the engine reported it.
    cursor: Option<anansi_view::Cursor>,
}

/// Take a URL the engine reported, when the chrome should show it as the address.
///
/// `display` is a readable name the core set for the document the view is loading:
/// the start page's `anansi:start`, or the address that failed.  While it is
/// set, the engine's own reports are about the *document* (a data URL) and not
/// about the place, and a late report from the document that was replaced is not
/// a navigation either.  So the chrome keeps the core's address and state until
/// the core navigates somewhere else, which clears `display` by sending a
/// `navigate` with no readable address.
fn set_engine_url(view: &mut OpenView, url: &str) {
    // The protocol's URLs are non-empty.  An engine that reports a blank one has
    // not told us where it is yet.
    if url.is_empty() {
        return;
    }
    if view.display.is_some() {
        return;
    }
    view.url = Some(url.to_owned());
}

/// The views of one window, on one display backend, with the one engine this build
/// can attach.
pub struct Browser {
    backend: NativeBackend<RecordingSurface>,
    engine: Engines,
    views: Vec<OpenView>,
    next: u64,
    /// Where every change of what a window would draw is sent, when this host has a
    /// window.  It is a function and not the window itself so that this module knows no
    /// toolkit: the host hands it [`ChromeWindow::show`], and a test hands it a channel
    /// and reads what the window would have drawn.
    sink: Option<Box<dyn Fn(WindowState)>>,
    /// Where the engine's frames go so the window can draw them, when this host has a
    /// window.  `None` is a session with nobody looking: a frame is presented into the
    /// recording surface and its pixels are dropped, because the engine's copy exists to
    /// be drawn (ADR-044).
    pages: Option<PageSurface>,
    /// The core's compiled grammar, once it has pushed one.  `None` is a session whose
    /// core has not sent `keymap.changed` yet, and every key goes to the page until it
    /// does: a host that invented a grammar would be routing keys it was never given.
    router: Option<Router>,
    /// Where a host event goes when no request is in flight: a routed command, or
    /// prompt text and keys while the core has a prompt open.  The window's frame
    /// clock calls [`Browser::input`] between requests, so the event travels on this
    /// channel to the serving loop rather than waiting for the core to ask something.
    commands: Option<tokio::sync::mpsc::UnboundedSender<Outgoing>>,
    /// Keys whose press this host consumed, so their release does not reach a page that
    /// never saw the press.  The identity is the view plus the hardware code when there
    /// is one, and the key's name otherwise -- the same rule the window uses.
    consumed: Vec<ConsumedKey>,
    /// The view whose secondary release belongs to a context menu the host opened.  A
    /// right click is the host's now, so both halves are consumed and the page never
    /// sees a native menu it did not draw.
    context_release: Option<ViewId>,
    /// The view whose mouse back/forward release belongs to a visit-tree navigation the
    /// host started.  The side buttons are the core's `back`/`forward`, so both halves
    /// are consumed and the page never sees a button no page asks for.
    mouse_navigation: Option<ViewId>,
    /// Whether the next text event belongs to a key a command swallowed.  A character
    /// key sends a key event and then its text; the page must get neither when the
    /// character selected a command, and `g` is exactly that kind of key.
    swallow_text: bool,
    /// The request rules the last `policy.set` installed.
    ///
    /// The bundle is the core's, and an engine's rules are per process: the host
    /// keeps the decoded rules so a view created after the bundle still gets them.
    /// Empty is a policy with no intercept rules, which clears an engine the same
    /// way a bundle with an empty `intercept` section does.
    intercept: Vec<RequestRule>,
    /// The page sheets and scripts the last `policy.set` carried (M6-05).  The host
    /// injects them after a document finishes and again when the bundle changes, so
    /// a mode can be toggled on a page that is already open.
    content: Vec<ContentRule>,
    /// The core's horizontal strip.  The host draws it in the chrome bar and never
    /// chooses a row: `active`, `pinned` and `depth` are the core's answers, and a
    /// newer `tab.strip` replaces the whole value.
    strip: TabStrip,
    /// The core's open prompt, when one is showing.  The whole value is replaced
    /// by a newer `prompt` event; this host never filters, selects or runs a row,
    /// because all four are the core's (M2-01).
    prompt: Option<Prompt>,
    /// The keys under the prefix the person is half-way through, once the pause
    /// the core's snapshot names has passed.  The host builds this from the
    /// compiled bindings it already has; no key of the prefix asks the core.
    which_key: Option<WhichKey>,
    /// When the pending prefix's hint is due, or `None` when no pause is running.
    which_key_due: Option<Instant>,
    /// The core's faces sheet, when it has published one (M3-06).  The core owns
    /// the palette; this host just hands the sheet to the window, which installs
    /// it for the theme the sheet names.
    faces: Faces,
    /// The core's chrome layout: the interface and the tab strip's placement
    /// (`chrome.layout`).  The window draws the arrangement the core names.
    layout: ChromeLayout,
    /// The rows the core's echo area holds, oldest first (M3-06).  Empty is the
    /// state before `chrome.rows` arrives and after a core that has said nothing;
    /// the window draws them below the page, and this host never writes a row of
    /// its own into the echo while the core has one.
    echo_rows: Vec<String>,
    /// The mode line the core sent (ADR-051), or `None` before it has said what its
    /// mode line says.  The row is the core's -- which facts it carries, in which
    /// order, and what the buffer is called -- so this host draws the spans it was
    /// sent and composes nothing; `None` is the window that exists before a core has
    /// connected, and `window_state` falls back to the engine facts it has.
    mode_line: Option<ModeLine>,
    /// The window's title the core last named in `chrome.mode-line`, or `None`
    /// before it has named one (ADR-095).  The title is the core's: it is the
    /// focused page's title and the browser's own name, and the host carries the
    /// string to the window without composing one itself.
    window_title: Option<String>,
    /// The downloads this host is writing (M4-09).  It is the browser's for the same
    /// reason the views are: the engine's reports arrive on the frame tick, the
    /// events leave on the same tick, and one owner is what keeps a download out of
    /// two queues.  It is a table of rows and not a view's state because a download
    /// outlives the page that started it.
    downloads: Downloads,
    /// The scale pages are attached and presented at, from the window's own surface.
    ///
    /// One until the window reports its display on the `display` line, then the
    /// surface's scale ([`DisplayInfo::effective_scale`]).  Every attach, rectangle
    /// change and presentation uses this value, so a 1.5x or 2x display gets an engine
    /// rendered at that resolution rather than a stretched bitmap (M7-04, ADR-083).
    scale: Scale,
    /// The monitors the window's display reported, and the scale it is on.
    ///
    /// The layout is the window's answer and the host keeps it whole: a split that
    /// spans two monitors asks [`DisplayInfo::scale_for`] for each pane's rectangle.
    display: DisplayInfo,
}

/// One key press this host consumed instead of forwarding.
#[derive(Clone, Debug, PartialEq, Eq)]
struct ConsumedKey {
    /// The view the press was addressed to.
    view: ViewId,
    /// The platform's hardware code, when the event carried one.
    native_code: Option<u32>,
    /// The key's name, the fallback identity when there is no code.
    key: String,
}

impl Browser {
    /// A host with no view open and the engine the environment asks for.
    #[must_use]
    pub fn new() -> Self {
        Self::with_sink(Engines::from_environment(), None, None)
    }

    /// A host with no view open, driving the environment's engine and drawing into
    /// `window`.
    ///
    /// Every change the window would show -- a view created, placed, focused, navigated,
    /// titled, loaded -- reaches it as one [`WindowState`], so the window never has to
    /// ask this host anything and this host never has to know which toolkit is drawing.
    #[must_use]
    pub fn windowed(window: ChromeWindow) -> Self {
        let pages = window.pages();
        // A window that hosts the engine is the engine: the session asked for WebKit and
        // the window is the process that can put a native widget in the pane, so the host
        // drives the window's adapter rather than a second one of its own (ADR-080).  A
        // window that hosts nothing leaves the engine where it has always been -- in the
        // host's own process, off-screen, with its frames crossing the page surface.
        #[cfg(feature = "webkit-runtime")]
        let engine = match window.engine() {
            Some(hosted) => Engines::Hosted(Box::new(hosted)),
            None => Engines::from_environment(),
        };
        #[cfg(not(feature = "webkit-runtime"))]
        let engine = Engines::from_environment();
        Self::with_sink(
            engine,
            Some(Box::new(move |state| window.show(state))),
            Some(pages),
        )
    }

    /// A host driving `engine`, with no window, for a harness that must read the engine's
    /// own record.
    ///
    /// [`Browser::new`] reads the engine from the environment, which is what a session
    /// wants and what a test that asserts on the engine cannot use: it would drive
    /// whichever engine the machine names and hold no handle to ask what the engine was
    /// told.  This constructor takes the engine the caller built, and `view.create` still
    /// checks the name it is asked for against this engine's, so a host built this way
    /// refuses a view of another engine exactly as one built from the environment does.
    #[must_use]
    pub fn with_engine(engine: Engines) -> Self {
        Self::with_sink(engine, None, None)
    }

    /// The body of the constructors: the engine, the window's sink and page surface, and
    /// the first state the window is shown before anything has happened.
    pub(crate) fn with_sink(
        engine: Engines,
        sink: Option<Box<dyn Fn(WindowState)>>,
        pages: Option<PageSurface>,
    ) -> Self {
        match engine.reason() {
            None => announce(&format!("engine {} attached", engine.name())),
            Some(reason) => announce(&format!("no engine to attach: {reason}")),
        }
        let browser = Self {
            backend: NativeBackend::new(RecordingSurface::new()),
            engine,
            views: Vec::new(),
            next: 0,
            sink,
            pages,
            router: None,
            commands: None,
            consumed: Vec::new(),
            context_release: None,
            mouse_navigation: None,
            swallow_text: false,
            intercept: Vec::new(),
            content: Vec::new(),
            strip: TabStrip::empty(),
            prompt: None,
            which_key: None,
            which_key_due: None,
            faces: Faces::default(),
            layout: ChromeLayout::default(),
            echo_rows: Vec::new(),
            mode_line: None,
            window_title: None,
            downloads: Downloads::new(),
            scale: default_scale(),
            display: DisplayInfo::default(),
        };
        browser.refresh_window();
        browser
    }

    /// Send the window what it should draw now, when there is a window.
    ///
    /// It is called after every change a window can show; a host with no window pays one
    /// `Option` check per change and nothing else.
    fn refresh_window(&self) {
        let Some(sink) = self.sink.as_ref() else {
            return;
        };
        sink(self.window_state());
    }

    /// What the window would draw, from what this host knows.
    ///
    /// The mode line is the focused view's, or the first view's before the core has
    /// focused one; the echo area is the core's rows when it has sent any, else the
    /// engine's refusal when it could not attach, else says there is no page yet when
    /// nothing loaded, and is empty otherwise.  The panes are
    /// every view at the rectangle the core stated and
    /// showing the frame its engine last painted (ADR-044); a pane with no frame is an
    /// empty page, which is what a page still loading looks like.
    fn window_state(&self) -> WindowState {
        let panes = self
            .views
            .iter()
            .filter(|open| open.visible)
            .map(|open| {
                Pane::new(open.id, open.rect, open.focused)
                    .with_buffer(open.buffer.clone())
                    .with_cursor(open.cursor)
                    .showing(open.frame)
            })
            .collect();
        // The core's own message comes first: an engine error explains why there is
        // no page, but a person who asked for `list-faces` is owed the answer they
        // asked for, and the kind still says the engine is missing (the error is
        // announced at construction).  With no rows, the engine's sentence stands.
        let echo = if !self.echo_rows.is_empty() {
            // The rows are the core's; joining them keeps every one a person was
            // meant to read, and the label wraps them below the page.  A row is
            // never empty (the event's schema says so), so a newline is the only
            // separator that cannot be mistaken for the message's own text.
            Echo::message(self.echo_rows.join("\n"))
        } else if let Some(reason) = self.engine.reason() {
            Echo::error(format!("no engine to attach: {reason}"))
        } else if self
            .views
            .iter()
            .filter(|open| open.visible)
            .all(|open| open.load.is_none())
        {
            Echo::message("no page yet")
        } else {
            Echo::nothing()
        };
        let shown = self
            .views
            .iter()
            .filter(|open| open.visible)
            .find(|open| open.focused)
            .or_else(|| self.views.iter().find(|open| open.visible));
        // The core's row when it has sent one, and the engine's facts only when it
        // has not: a window exists before a core connects, and until then the host's
        // own picture is the only one there is.  Once `chrome.mode-line` arrives, the
        // core's row is what draws -- which facts a mode line carries and what the
        // buffer is called are its decisions (ADR-051).
        let mode_line = match (&self.mode_line, shown) {
            (Some(sent), _) => sent.clone(),
            (None, Some(open)) => match open.load {
                Some(load) => ModeLine::from_facts(
                    open.display
                        .as_deref()
                        .or(open.url.as_deref())
                        .unwrap_or(""),
                    &open.title,
                    open.display_state.unwrap_or(load),
                ),
                None => ModeLine::empty(),
            },
            (None, None) => ModeLine::empty(),
        };
        WindowState::new(
            ChromeState::from_parts(mode_line, echo)
                .with_tabs(self.strip.clone())
                .with_prompt(self.prompt.clone())
                .with_faces(self.faces.clone())
                .with_layout(self.layout.clone())
                .with_which_key(self.which_key.clone())
                .with_window_title(self.window_title.clone()),
            panes,
        )
        .with_claims(self.key_claims())
    }

    /// The chords the core's compiled grammar claims right now.
    ///
    /// This is the first pass of the window's two-pass input method (ADR-083): the
    /// router answers which single chords it would claim at the prefix state it is in,
    /// and the window only asks the set before its toolkit input method sees a key.  An
    /// open prompt owns every key (`KeyClaims::all`) because the prompt is the chrome's
    /// and a composition must not type into a page behind it.  A session whose core has
    /// pushed no keymap claims nothing: every key is the page's.
    fn key_claims(&self) -> KeyClaims {
        if self.prompt.is_some() {
            return KeyClaims::all();
        }
        match self.router.as_ref() {
            Some(router) => KeyClaims::from_chords(router.claimed_next()),
            None => KeyClaims::none(),
        }
    }

    /// Apply the display a window reported: its monitors and its surface's scale.
    ///
    /// The window is the only process that knows the scale it draws at (M7-04,
    /// ADR-083).  The monitors replace the model whole.  A changed scale is given to
    /// every view's engine as a new rectangle scale, which is what makes the engine
    /// render at device pixels for that display instead of the host stretching a
    /// bitmap rendered for another; the window is shown the state again so the
    /// snapshot path re-checks the frames that arrive at the new size.  The scale is one
    /// when the value is not a usable factor, because a display that draws nothing is
    /// not a display.
    pub fn display_changed(&mut self, display: DisplayInfo) {
        let scale = Scale::new(display.effective_scale()).unwrap_or_else(|_| default_scale());
        let rescaled = scale != self.scale;
        self.display = display;
        if !rescaled {
            return;
        }
        self.scale = scale;
        let views: Vec<(String, ViewId, Rect)> = self
            .views
            .iter()
            .map(|open| (open.handle.clone(), open.id, open.rect))
            .collect();
        for (handle, id, rect) in views {
            if let Some(open) = self.views.iter_mut().find(|open| open.id == id)
                && let Err(error) = open.engine.set_view_rect(id, rect, self.scale)
                && !matches!(error, anansi_view::EngineError::NoView { .. })
            {
                announce(&format!("{handle} could not be rescaled: {error}"));
            }
        }
        self.refresh_window();
    }

    /// The display the window last reported, or the default before it has.
    ///
    /// A session with no window, or a host whose window has not sent its `display`
    /// line yet, answers the default: no monitors and a scale of one.
    #[must_use]
    pub fn display(&self) -> &DisplayInfo {
        &self.display
    }

    /// The engine this host drives.
    #[must_use]
    pub fn engine(&self) -> &Engines {
        &self.engine
    }

    /// Where a host event goes when it is not the answer to a request: a command the
    /// window routed, or prompt text and keys.
    ///
    /// The serving loop drains this beside the socket, so a key can run a command while
    /// the core is waiting for an event.  A host with no window has no sender and no
    /// keys to route; a test attaches a channel and reads what the window would have
    /// sent.
    pub fn set_command_sink(&mut self, commands: tokio::sync::mpsc::UnboundedSender<Outgoing>) {
        self.commands = Some(commands);
    }

    /// Forward one event the window's page area produced to the view it names, or route
    /// a key through the core's compiled grammar.
    ///
    /// Invariant 3's fast path is the default: an unbound key names its view, that
    /// view's engine takes it, and the core never sees it.  A key the compiled keymap
    /// binds is the other case (README.md, the key routing): the router names the command,
    /// this method sends it to the core, and neither the key nor the text it would have
    /// typed reaches the page.  A prefix is consumed the same way and kept by the router
    /// until the next chord completes or abandons it.
    ///
    /// A view that is gone is not an error a user should meet -- a click can be in flight
    /// when a view closes -- so it is dropped in silence; an engine that refuses for
    /// another reason is one sentence on stderr and the session carries on, because a
    /// page that cannot take a key is a page, not a broken session.
    pub fn input(&mut self, input: &PageInput) {
        let view = input.view();
        // A consumed key's text is dropped whenever it arrives, including after the
        // view went away: clearing the flag first means a destroyed view cannot leave
        // it set to swallow an unrelated later text event.
        if matches!(input.event(), PageEvent::Text(_)) && self.swallow_text {
            self.swallow_text = false;
            return;
        }
        // An event for a view this host no longer has lost the race with a destroy.
        // It is dropped before routing, so a stale `g` cannot run a command for a
        // page that is not there (the same silence the engine path promises).
        if !self.views.iter().any(|open| open.id == view) {
            return;
        }
        // A pointer button, wheel or scroll belongs to the page, so it ends a
        // keyboard prefix there.  Without this, a click after C-x would leave C-x
        // pending and the next key would complete a sequence the person abandoned.
        // A bare motion is not a gesture: GTK sends one when the which-key panel
        // changes the window's allocation, and cancelling on it ended the very
        // prefix the panel describes before the next chord could continue it.
        if matches!(input.event(), PageEvent::Wheel(_) | PageEvent::Scroll(_))
            || matches!(input.event(), PageEvent::Pointer(event) if event.button.is_some())
        {
            self.cancel_key_prefix();
        }
        // An open prompt owns the keyboard.  Text reaches it as text, the named
        // editing keys as prompt.input, and every other key is swallowed here so
        // a keystroke meant for the prompt cannot also reach the page.
        if self.prompt.is_some() {
            match input.event() {
                PageEvent::Text(text) => {
                    self.send_prompt_input("text", text);
                    return;
                }
                PageEvent::Key(event) if event.state == KeyState::Pressed => {
                    self.consume(view, event);
                    if let Some(key) = prompt_key(event) {
                        self.send_prompt_input("key", key);
                    } else {
                        // A character's text arrives as its own event; the press
                        // itself is consumed, but the text is not swallowed.
                        self.swallow_text = false;
                    }
                    return;
                }
                PageEvent::Key(event) => {
                    // A release whose press belonged to the page before the
                    // prompt opened still belongs to the page; only a release
                    // this host consumed is the prompt's to swallow.
                    if self.release_consumed(view, event) {
                        return;
                    }
                }
                PageEvent::Pointer(event) => {
                    // The prompt is drawn in the chrome above the page, so a
                    // pointer event here is a click outside it.  A press dismisses
                    // the prompt and both halves are swallowed, so the page does
                    // not receive a click that was meant to close a menu.
                    if event.action == PointerAction::Pressed {
                        self.send_prompt_input("key", "ESC");
                    }
                    return;
                }
                // A composition's committed text is text the person typed, so the
                // prompt takes it the way it takes a keystroke's text; the pre-edit
                // and its cancellation belong to a composition the prompt cannot
                // draw, so they are dropped rather than handed to the page behind it.
                PageEvent::Ime(ImeEvent::Commit { text }) => {
                    self.send_prompt_input("text", text);
                    return;
                }
                _ => return,
            }
        }
        // A right click is a menu, not a page gesture (M6-05's UI slice).  The host
        // consumes both halves so Chromium never opens its own menu, and reports the
        // point to the core, which owns the rows and their actions.
        if let PageEvent::Pointer(event) = input.event()
            && event.button == Some(PointerButton::Secondary)
        {
            match event.action {
                PointerAction::Pressed => {
                    self.context_release = Some(view);
                    let target = self.context_target(view, event.position);
                    self.send_context_menu(view, event.position, &target);
                    return;
                }
                PointerAction::Released if self.context_release == Some(view) => {
                    self.context_release = None;
                    return;
                }
                _ => {}
            }
        }
        // A mouse's back and forward buttons are the visit tree's `back` and `forward`,
        // not a page gesture: no page asks for a back or forward pointer button, and a
        // browser mouse's side buttons are expected to walk history.  The host consumes
        // both halves and sends the same commands `H`, `L` and `M-LEFT`/`M-RIGHT` run,
        // so the visit tree stays the core's and the page never sees a button it has no
        // use for.
        if let PageEvent::Pointer(event) = input.event()
            && matches!(
                event.button,
                Some(PointerButton::Back | PointerButton::Forward)
            )
        {
            match event.action {
                PointerAction::Pressed => {
                    let (sequence, command) = if event.button == Some(PointerButton::Back) {
                        ("mouse-back", "back")
                    } else {
                        ("mouse-forward", "forward")
                    };
                    self.mouse_navigation = Some(view);
                    self.send_command(sequence, command);
                    return;
                }
                PointerAction::Released if self.mouse_navigation == Some(view) => {
                    self.mouse_navigation = None;
                    return;
                }
                _ => {}
            }
        }
        if let PageEvent::Key(event) = input.event() {
            match event.state {
                KeyState::Pressed => {
                    self.swallow_text = false;
                    if self.route_key(view, event) {
                        return;
                    }
                }
                KeyState::Released => {
                    if self.release_consumed(view, event) {
                        return;
                    }
                }
            }
        }
        let Some(open) = self.views.iter_mut().find(|open| open.id == view) else {
            return;
        };
        let result = match input.event() {
            PageEvent::Pointer(event) => open.engine.pointer(view, event),
            // An unmodified wheel notch is eased over the frame clock (ADR-087).
            // A held modifier keeps the engine's own wheel path: Ctrl-wheel zooms
            // and Shift-wheel scrolls sideways on Chromium and WebKit, and those
            // meanings belong to the engine, not to a smoothed delta.
            PageEvent::Wheel(event) if event.modifiers.is_empty() => {
                open.scroll.add(
                    f64::from(event.delta_x) * WHEEL_NOTCH_POINTS,
                    f64::from(event.delta_y) * WHEEL_NOTCH_POINTS,
                );
                Ok(())
            }
            PageEvent::Wheel(event) => open.engine.wheel(view, event),
            PageEvent::Key(event) => open.engine.key(view, event),
            PageEvent::Text(text) => open.engine.text(view, text),
            PageEvent::Ime(event) => open.engine.ime(view, event),
            PageEvent::Scroll(event) => open.engine.scroll(view, event),
        };
        if let Err(error) = result {
            // A view the engine no longer has is the view this host is about to be told
            // to destroy: the event lost that race, and there is nothing to report.
            if !matches!(error, anansi_view::EngineError::NoView { .. }) {
                announce(&format!(
                    "{}'s page could not take input: {error}",
                    open.handle
                ));
            }
        }
    }

    /// Attach a view of the host's own engine, for this crate's tests.
    ///
    /// It takes no engine name and is compiled only for tests, so no production
    /// caller can create a view without the check in [`Browser::create_for`].  A
    /// request from the core always goes through `create_from`, which reads the
    /// name the core asked for.
    ///
    /// # Errors
    ///
    /// The same as [`Browser::create_for`], without the engine-name check.
    #[cfg(test)]
    pub(crate) fn create(&mut self) -> Result<Value, ErrorBody> {
        self.create_for(None)
    }

    /// Answer `policy.set`: decode the core's bundle and install its request rules
    /// in every engine this host drives (M6-01).
    ///
    /// The bundle is decoded by the same strict reader `--dump-policy` uses, so a
    /// core and a host that disagree about a section get a sentence instead of a
    /// half-applied policy.  The rules are kept here as well as installed, because
    /// every view owns its engine handle and a view created after this call still
    /// has to receive the blocklist it was opened under.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] when the bundle is not one this host reads, and
    /// [`ErrorKind::CapabilityMissing`] when an engine refuses the rules; in both
    /// cases nothing is installed, so the previous policy stays in force.
    pub fn set_policy(&mut self, params: &Value) -> Result<Value, ErrorBody> {
        let text = serde_json::to_string(params).map_err(|error| {
            ErrorBody::new(
                ErrorKind::Malformed,
                format!("the policy bundle cannot be read as JSON: {error}"),
            )
            .with_reason("policy")
        })?;
        let bundle = Bundle::decode(&text).map_err(|error| {
            ErrorBody::new(
                ErrorKind::Malformed,
                format!("the policy bundle cannot be executed: {error}"),
            )
            .with_reason("policy")
        })?;
        let engine = self.engine.name().to_owned();
        if let Some(rule) = bundle
            .content()
            .iter()
            .find(|rule| rule.when() == Some(When::DocumentStart))
            && !self
                .engine
                .capabilities()
                .supports(EngineCapability::Preload)
        {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "the {engine} engine cannot inject content before the document starts; \
                     the {} mode must use document-end",
                    rule.mode()
                ),
            )
            .with_reason("content"));
        }
        let rules: Vec<RequestRule> = bundle
            .intercept()
            .iter()
            .map(|rule| {
                let mut request = match rule.action() {
                    PolicyAction::Block => {
                        RequestRule::new(RequestAction::Block, rule.pattern(), None)
                    }
                    PolicyAction::Allow => {
                        RequestRule::new(RequestAction::Allow, rule.pattern(), None)
                    }
                    PolicyAction::Upgrade => {
                        RequestRule::new(RequestAction::Upgrade, rule.pattern(), None)
                    }
                    PolicyAction::Redirect => RequestRule::new(
                        RequestAction::Redirect,
                        rule.pattern(),
                        rule.to().map(str::to_owned),
                    ),
                    PolicyAction::Headers => RequestRule::rewriting_headers(
                        rule.pattern(),
                        rule.headers().iter().cloned(),
                    ),
                };
                if let Some(path) = rule.path() {
                    request = request.with_path(path);
                }
                if !rule.domains().is_empty() {
                    request = request.with_domains(rule.domains().iter().cloned());
                }
                if !rule.exclude_domains().is_empty() {
                    request = request.with_exclude_domains(rule.exclude_domains().iter().cloned());
                }
                if let Some(party) = rule.party() {
                    request = request.with_party(party);
                }
                if !rule.types().is_empty() {
                    request = request.with_types(rule.types().iter().copied());
                }
                request
            })
            .collect();
        self.engine.set_intercept_rules(&rules).map_err(|error| {
            ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!("the {engine} engine refused the policy's request rules: {error}"),
            )
            .with_reason("intercept")
        })?;
        self.intercept = rules;
        // The download rule is the core's: the extension list `(anansi download)`
        // never opens reaches the table here, so the host judges a finished
        // download by the list the core compiled and keeps no copy of its own
        // (ADR-095).
        self.downloads
            .set_unsafe_extensions(bundle.unsafe_extensions().to_vec());
        let content = bundle.content().to_vec();
        let content_changed = self.content != content;
        self.content = content;
        if content_changed {
            let scripts = self.preload_scripts();
            for index in 0..self.views.len() {
                if self.views[index].suspended {
                    continue;
                }
                let id = self.views[index].id;
                if let Err(error) = self.views[index].engine.set_preload_scripts(id, &scripts) {
                    return Err(ErrorBody::new(
                        ErrorKind::CapabilityMissing,
                        format!(
                            "the {engine} engine refused the policy's document-start scripts: {error}"
                        ),
                    )
                    .with_reason("content"));
                }
                self.apply_content(index, true);
            }
        }
        Ok(json!({}))
    }

    /// The JavaScript of every `document-start` rule, in the order the bundle states.
    ///
    /// A rule's file is read when the policy is installed, the same moment its
    /// document-end sibling is applied, so a person editing a script between two
    /// navigations gets the file they saved.  A rule with no usable text is skipped,
    /// because one unreadable file is not a failed policy.
    fn preload_scripts(&self) -> Vec<String> {
        self.content
            .iter()
            .enumerate()
            .filter(|(_, rule)| rule.when() == Some(When::DocumentStart))
            .filter_map(|(position, rule)| {
                content_text(rule).map(|text| content_script(rule, position, &text))
            })
            .collect()
    }

    /// Put the policy's content rules into one open view (M6-05).
    ///
    /// A sheet becomes a `<style>` element with the mode's name on it, so a later
    /// bundle can remove the sheets it no longer carries; a script is evaluated in
    /// the page, after the document has finished.  A file a `url` rule names is read
    /// now and not when the policy arrived, because the person may edit it between
    /// two navigations.  A page-level failure is not a policy failure: one bad
    /// script must not leave the browser without the rules it did apply.
    fn apply_content(&mut self, index: usize, cleanup: bool) {
        let Some(view) = self.views.get(index) else {
            return;
        };
        if view.suspended {
            return;
        }
        let id = view.id;
        if cleanup && let Err(error) = self.views[index].engine.evaluate(id, CONTENT_CLEANUP) {
            eprintln!("anansi-host: the old content sheets could not be removed: {error}");
        }
        let rules = self.content.clone();
        for (position, rule) in rules.iter().enumerate() {
            // A document-start rule is the preload set installed before each document,
            // not an `evaluate` after this one finished.
            if rule.when() == Some(When::DocumentStart) {
                continue;
            }
            let Some(text) = content_text(rule) else {
                continue;
            };
            let script = content_script(rule, position, &text);
            if let Err(error) = self.views[index].engine.evaluate(id, &script) {
                eprintln!(
                    "anansi-host: the {} mode's content did not apply: {error}",
                    rule.mode()
                );
            }
        }
    }

    /// Answer `view.create` from its parameters: read the engine the core asked
    /// for and hand it to [`Browser::create_for`].
    ///
    /// The method's shape belongs to the browser, which owns views, rather than to
    /// the serving loop, so a second caller of the same method cannot forget to
    /// check the engine.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] when the parameters name no engine, and the same
    /// refusals as [`Browser::create_for`] otherwise.
    pub fn create_from(&mut self, params: &Value) -> Result<Value, ErrorBody> {
        let engine = text(params, "engine", "view.create")?;
        // `$defs.engine` is a closed enum, so a word outside it is not an engine
        // this host lacks: it is not an engine at all, and the request is malformed
        // before any adapter is considered.  `create_for` answers a real name this
        // host does not drive with `capability-missing`, which is a different fact.
        if !ENGINE_NAMES.contains(&engine.as_str()) {
            return Err(ErrorBody::new(
                ErrorKind::Malformed,
                format!(
                    "{engine} is not an engine name in the protocol; view.create needs one of {}",
                    ENGINE_NAMES.join(", ")
                ),
            )
            .with_reason("engine"));
        }
        self.create_for(Some(&engine))
    }

    /// Answer `view.create`, refusing an engine this host does not drive.
    ///
    /// The host chooses the rendering backend and the engine adapter, but it does
    /// not silently substitute one for another: the core records the engine in the
    /// buffer, and a buffer that says `chromium` while a mock renders it is the
    /// silent approximation the engine capability matrix refuses.  A request naming another engine
    /// is a capability this host does not have, so it is answered with
    /// `capability-missing` naming both engines and the requested one in the
    /// reason, and the core can leave the buffer and its views exactly as they were.
    ///
    /// A host that gains a second adapter answers this method by switching engines
    /// instead; the check is here so that day is a change to one function and not a
    /// change to the core.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::CapabilityMissing`] when this build has no engine to attach, with
    /// the reason the environment gave, or when `engine` names another engine than
    /// the one this host drives.
    pub fn create_for(&mut self, engine: Option<&str>) -> Result<Value, ErrorBody> {
        // Absence first: a host with nothing attached should say what is missing,
        // not describe a mismatch with an engine it never had.
        if let Some(reason) = self.engine.reason() {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "there is no engine process to attach a view to, so the host cannot create a view: {reason}"
                ),
            )
            .with_reason("create-view"));
        }
        if let Some(requested) = engine
            && requested != self.engine.name()
        {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "this host drives the {} engine and cannot attach a {requested} view; switching engines across adapters is not a capability it has",
                    self.engine.name()
                ),
            )
            .with_reason(requested));
        }
        self.next += 1;
        let handle = format!("v{}", self.next);
        let id = ViewId::new(self.next);
        let (mut control, presented) = self.handles();
        if !self.intercept.is_empty() {
            control.set_intercept_rules(&self.intercept).map_err(|error| {
                ErrorBody::new(
                    ErrorKind::CapabilityMissing,
                    format!(
                        "the {} engine refused the policy's request rules for the new view: {error}",
                        self.engine.name()
                    ),
                )
                .with_reason("intercept")
            })?;
        }
        self.backend
            .attach(id, presented, window_rect(), self.scale)
            .map_err(|error| {
                ErrorBody::new(
                    ErrorKind::CapabilityMissing,
                    format!("the host could not attach {handle}: {error}"),
                )
                .with_reason("attach")
            })?;
        let scripts = self.preload_scripts();
        if let Err(error) = control.set_preload_scripts(id, &scripts) {
            let _ = self.backend.destroy(id);
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "the {} engine refused the policy's document-start scripts for {handle}: {error}",
                    self.engine.name()
                ),
            )
            .with_reason("content"));
        }
        self.views.push(OpenView {
            handle: handle.clone(),
            id,
            engine: control,
            rect: window_rect(),
            focused: false,
            buffer: None,
            // A view starts out of the window: the core states where it goes with
            // `view.show` and which tab is current by showing only that tab's views.
            // Starting visible would paint a just-created background tab over the
            // page a person is reading for as long as the create takes to reach
            // this host.
            visible: false,
            suspended: false,
            url: None,
            display: None,
            display_state: None,
            title: String::new(),
            load: None,
            frame: None,
            pending: VecDeque::new(),
            scroll: SmoothScroll::default(),
            cursor: None,
        });
        announce(&format!("view.create {handle} attached"));
        self.refresh_window();
        Ok(json!({ "view": handle }))
    }

    /// Two handles to the engine this host drives: one for the backend that
    /// presents it, one for the control plane that commands it.
    ///
    /// Two, because a view's engine is moved into its backend and never handed back
    /// (README.md, the display backends) while `view.command` still has to navigate,
    /// reload, stop and evaluate.  Both are handles to the same engine: the double
    /// shares its state, and the CEF adapter shares its process.
    fn handles(&self) -> (Box<dyn anansi_view::Engine>, Box<dyn anansi_view::Engine>) {
        match &self.engine {
            Engines::Mock(engine) => (Box::new(engine.clone()), Box::new(engine.clone())),
            #[cfg(feature = "cef-runtime")]
            Engines::Chromium(engine) => (Box::new(engine.clone()), Box::new(engine.clone())),
            #[cfg(feature = "webkit-runtime")]
            Engines::WebKit(engine) => (Box::new(engine.clone()), Box::new(engine.clone())),
            #[cfg(feature = "webkit-runtime")]
            Engines::Hosted(engine) => {
                let engine = engine.as_ref().clone();
                (Box::new(engine.clone()), Box::new(engine))
            }
            #[cfg(feature = "servo-runtime")]
            Engines::Servo(engine) => (Box::new(engine.clone()), Box::new(engine.clone())),
            // `create` refuses before it gets here when there is no engine; this arm
            // exists so that the match stays exhaustively checked.
            Engines::Absent { .. } => (Box::new(NoEngine), Box::new(NoEngine)),
        }
    }

    /// Route one key through the core's compiled grammar, and answer whether this host
    /// consumed it instead of forwarding it.
    ///
    /// The router is asked with [`Focus::Engine`] because the chrome's prompt is not
    /// live yet: every key in the window reaches the page area.  A chord the toolkit
    /// spells in a way the grammar does not know is forwarded, which is invariant 3's
    /// answer for an unbound key and the only safe answer for a key this crate cannot
    /// name.
    fn route_key(&mut self, view: ViewId, event: &KeyEvent) -> bool {
        let Some(chord) = chord_of(event) else {
            return false;
        };
        let (route, pending_changed) = {
            let Some(router) = self.router.as_mut() else {
                return false;
            };
            let before = router.pending().map(str::to_owned);
            let route = router.route(Focus::Engine, &chord);
            let changed = before.as_deref() != router.pending();
            (route, changed)
        };
        if pending_changed {
            // The window's claim set is the prefix state's answer: a prefix half-typed
            // or abandoned changes which keys the input method must leave alone
            // (ADR-083).
            self.refresh_window();
        }
        if !matches!(route, Route::Prefix { .. }) {
            self.clear_which_key();
        }
        match route {
            Route::Command { sequence, command } => {
                self.consume(view, event);
                if !event.repeat {
                    self.send_command(&sequence, &command);
                }
                if key_produces_text(event) {
                    self.swallow_text = true;
                }
                true
            }
            Route::Prefix { sequence } => {
                self.arm_which_key(&sequence);
                self.consume(view, event);
                if key_produces_text(event) {
                    self.swallow_text = true;
                }
                true
            }
            // The leader is how a page in insert or passthrough mode becomes
            // escapable (M3-03): it is not in the snapshot's bindings, but the key routing sends it to the core in every engine mode.  `escape' is the
            // command that leaves the mode; the core decides whether it changes
            // anything, because a leader pressed in normal mode is a no-op.
            Route::Leader => {
                self.consume(view, event);
                if !event.repeat {
                    self.send_command(&chord.canonical(), "escape");
                }
                true
            }
            // `C-g` cancelled a pending prefix: consume the key so it neither runs the
            // bound normal-mode command nor reaches the page behind the prefix.
            Route::Cancelled => {
                self.consume(view, event);
                true
            }
            // The chrome's own grammar has no command path here yet; forwarding it
            // keeps a key from disappearing until it does.
            Route::Chrome | Route::Engine => false,
        }
    }

    /// Arm the which-key display for `prefix`, or show it at once when the
    /// compiled delay is zero.
    ///
    /// The delay is the core's setting; the pause itself is the host's, because
    /// the host is what holds the prefix between two keystrokes.  A disabled
    /// setting clears any panel a previous grammar left up, so a reload cannot
    /// leave a hint behind.
    fn arm_which_key(&mut self, prefix: &str) {
        let Some(settings) = self
            .router
            .as_ref()
            .map(|router| router.snapshot().which_key)
        else {
            return;
        };
        if !settings.enabled {
            self.clear_which_key();
            return;
        }
        if settings.delay().is_zero() {
            self.which_key = self.which_key_panel(prefix);
            self.which_key_due = None;
        } else {
            self.which_key = None;
            self.which_key_due = Some(Instant::now() + settings.delay());
        }
        self.refresh_window();
    }

    /// The panel for `prefix`, or `None` when the compiled map has nothing under
    /// it.
    ///
    /// The three drawing caps ride with the compiled map's `which-key` object
    /// (ADR-098): the panel carries them to the window, which draws within them.
    fn which_key_panel(&self, prefix: &str) -> Option<WhichKey> {
        let snapshot = self.router.as_ref()?.snapshot();
        let choices = snapshot.prefix_choices(prefix);
        if choices.is_empty() {
            return None;
        }
        let settings = snapshot.which_key;
        Some(
            WhichKey::new(
                prefix,
                choices
                    .into_iter()
                    .map(|choice| WhichKeyRow::new(choice.key, choice.command, choice.group))
                    .collect(),
            )
            .with_limits(settings.max_chars, settings.max_rows, settings.max_lines),
        )
    }

    /// End a half-typed key sequence because something other than the grammar
    /// took the keyboard.  The router's pending prefix and the panel are one
    /// state, so they are cleared together.
    fn cancel_key_prefix(&mut self) {
        let had_pending = self.router.as_mut().is_some_and(|router| {
            let had = router.pending().is_some();
            router.cancel();
            had
        });
        self.clear_which_key();
        if had_pending {
            // A cancelled prefix changes the claim set the window's input method
            // consults, even when there was no which-key panel to clear (ADR-083).
            self.refresh_window();
        }
    }

    /// Hide the which-key panel and cancel the pause that would show one.
    fn clear_which_key(&mut self) {
        if self.which_key.is_none() && self.which_key_due.is_none() {
            return;
        }
        self.which_key = None;
        self.which_key_due = None;
        self.refresh_window();
    }

    /// Remember that `event` was consumed, so its release is dropped too.
    fn consume(&mut self, view: ViewId, event: &KeyEvent) {
        let key = ConsumedKey {
            view,
            native_code: event.native_code,
            key: event.key.clone(),
        };
        if !self.consumed.contains(&key) {
            self.consumed.push(key);
        }
    }

    /// Drop a release for a press this host consumed, and answer whether it did.
    fn release_consumed(&mut self, view: ViewId, event: &KeyEvent) -> bool {
        let key = ConsumedKey {
            view,
            native_code: event.native_code,
            key: event.key.clone(),
        };
        match self.consumed.iter().position(|held| *held == key) {
            Some(index) => {
                self.consumed.remove(index);
                true
            }
            None => false,
        }
    }

    /// Ask the page what is under the point a secondary click named.
    ///
    /// The answer is a hint, not a new state: a page with no stack, a frame that is
    /// not ready, a busy main thread, or an engine that cannot evaluate answers
    /// nothing, and the menu opens its ordinary rows.  The wait is short because the
    /// menu is on the input path; the script reads the page without changing it.
    fn context_target(&mut self, view: ViewId, position: Point) -> ContextTarget {
        let Some(open) = self.views.iter_mut().find(|open| open.id == view) else {
            return ContextTarget::default();
        };
        let script = context_target_script(position);
        match open
            .engine
            .evaluate_within(view, &script, CONTEXT_TARGET_PATIENCE)
        {
            Ok(answer) => parse_context_target(&answer).unwrap_or_default(),
            Err(_) => ContextTarget::default(),
        }
    }

    /// Send the point a secondary click asked about, when a serving loop is there.
    fn send_context_menu(&self, view: ViewId, position: Point, target: &ContextTarget) {
        let Some(commands) = self.commands.as_ref() else {
            return;
        };
        let mut payload = json!({ "view": view_handle(view), "x": position.x, "y": position.y });
        if let Some(link) = target.link.as_ref() {
            payload["link"] = json!(link);
        }
        if let Some(selection) = target.selection.as_ref() {
            payload["selection"] = json!(selection);
        }
        let _ = commands.send(Outgoing::new(EventName::ViewContextMenu, payload));
    }

    /// Send one prompt edit to the core, when there is a serving loop to send it to.
    fn send_prompt_input(&self, kind: &str, value: &str) {
        let Some(commands) = self.commands.as_ref() else {
            return;
        };
        let _ = commands.send(Outgoing::new(
            EventName::PromptInput,
            json!({ "kind": kind, "value": value }),
        ));
    }

    /// Send the command a routed key named, when there is a serving loop to send it to.
    /// Answers whether a serving loop accepted the event.
    fn send_command(&self, sequence: &str, command: &str) -> bool {
        self.commands.as_ref().is_some_and(|commands| {
            commands
                .send(Outgoing::new(
                    EventName::Command,
                    json!({ "command": command, "sequence": sequence }),
                ))
                .is_ok()
        })
    }

    /// Answer `view.command`: `navigate`, `reload`, `stop`, `zoom`, `scroll`,
    /// `evaluate`, `find`, `proxy` and `clear-storage`, and the events a command
    /// drains immediately.
    ///
    /// The events this call gathers are returned rather than sent, because sending is
    /// the IPC server's job; a load's own events are not gathered here at all -- the
    /// frame clock queues them and [`Browser::take_events`] hands them to the serving
    /// loop, so a command's answer never has to wait for a page to finish loading.
    ///
    /// `find` is the one command with two paths: an engine that can search its own page
    /// takes the search itself, and an engine that cannot -- or a regular expression,
    /// which no engine's native find accepts -- is searched with the content script in
    /// [`crate::find`], whose count is queued as `view.find-changed`.  Either way the
    /// answer is an empty object: a find is accepted, never awaited (M2-04).
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] for a command the schema does not declare, a missing
    /// argument, or a view this host does not have; [`ErrorKind::CapabilityMissing`]
    /// when there is no engine at all, or when the engine can neither find nor evaluate
    /// (whose reason is `find`).  A refusal an engine gives is reported as
    /// `malformed` when the request named something the page cannot do and preserved in
    /// the reason: the schema's error kinds are a closed list (the IPC), and a new
    /// one is a protocol change, not a convenience.
    pub fn command(
        &mut self,
        params: &Value,
        events: &mut Vec<Outgoing>,
    ) -> Result<Value, ErrorBody> {
        if let Some(reason) = self.engine.reason() {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!("there is no engine process to command: {reason}"),
            )
            .with_reason("view-command"));
        }
        let handle = text(params, "view", "view.command")?;
        let command = text(params, "command", "view.command")?;
        let arguments = params.get("arguments").cloned().unwrap_or(Value::Null);
        let view = self
            .views
            .iter_mut()
            .find(|open| open.handle == handle)
            .ok_or_else(|| {
                ErrorBody::new(
                    ErrorKind::Malformed,
                    format!(
                        "the host has no view called {handle}; view.create answers with the handle to use"
                    ),
                )
                .with_reason("view")
            })?;
        if view.suspended {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "{handle} is suspended and has no engine surface; send view.resume before view.command"
                ),
            )
            .with_reason("suspended"));
        }
        match command.as_str() {
            "navigate" => {
                let url = text(&arguments, "url", "navigate")?;
                let display = optional_text(&arguments, "display", "navigate")?;
                let display_state = optional_load_state(&arguments, "displayState", "navigate")?;
                announce(&format!("view.command {handle} navigate {url}"));
                // The window shows the navigation as it starts: this is the URL the
                // engine was just told to load, and `started` is the state every engine
                // reports first.  The old page's title is cleared -- a title belongs to
                // the page that reported it, and keeping it would put another page's
                // name over this URL until the new one arrives.  `display`, when the
                // core sent one, is the address a person should read instead.
                view.url = Some(url.clone());
                view.display = display;
                view.display_state = display_state;
                view.load = Some(LoadState::Started);
                view.title.clear();
                // A scroll in flight belonged to the page being replaced.
                view.scroll.clear();
                let (id, engine) = (view.id, &mut view.engine);
                engine
                    .navigate(id, &url)
                    .map_err(|error| refused(&handle, &error))?;
                // The command is accepted, not awaited: the load's events travel to
                // the core on the serving loop's own clock, so a key the user presses
                // while the page loads -- `stop`, above all -- can still reach it.
                // The window still shows the new URL and started state now, not on the
                // first tick, which is what makes the command feel immediate.
                self.refresh_window();
                Ok(json!({}))
            }
            "reload" => {
                no_arguments(
                    "reload",
                    "the engine reloads the page the view is showing",
                    &arguments,
                )?;
                announce(&format!("view.command {handle} reload"));
                // A scroll in flight belonged to the document being replaced.
                view.scroll.clear();
                // The engine reloads the page it is showing, so the URL and the title
                // stay the page's until it reports otherwise.
                let (id, engine) = (view.id, &mut view.engine);
                engine.reload(id).map_err(|error| refused(&handle, &error))?;
                // Only now that the engine accepted is the page ours to mark loading:
                // a refusal leaves the old state in the mode line.  As with navigate,
                // the load's events follow on the serving loop's clock rather than in
                // this answer; the window shows the new state at once.
                view.load = Some(LoadState::Started);
                self.refresh_window();
                Ok(json!({}))
            }
            "stop" => {
                no_arguments(
                    "stop",
                    "the engine stops the load it is already running",
                    &arguments,
                )?;
                announce(&format!("view.command {handle} stop"));
                // Stopping is a cancellation, not a new load: the engine reports the
                // load's end in its own event, and this answer is not made to wait for
                // a page that the caller just asked not to wait for.  The event is not
                // drained into the answer either; every load event travels the same
                // way, on the frame clock.
                let (id, engine) = (view.id, &mut view.engine);
                engine.stop(id).map_err(|error| refused(&handle, &error))?;
                Ok(json!({}))
            }
            "zoom" => {
                let factor = number(&arguments, "factor", "zoom")?;
                if !factor.is_finite() || factor <= 0.0 {
                    return Err(ErrorBody::new(
                        ErrorKind::Malformed,
                        format!(
                            "zoom needs a finite factor greater than zero, and this request has {factor}"
                        ),
                    )
                    .with_reason("factor"));
                }
                announce(&format!("view.command {handle} zoom {factor}"));
                let (id, engine) = (view.id, &mut view.engine);
                engine
                    .set_zoom(id, factor)
                    .map_err(|error| refused(&handle, &error))?;
                Ok(json!({}))
            }
            "scroll" => {
                let delta_x = number(&arguments, "deltaX", "scroll")?;
                let delta_y = number(&arguments, "deltaY", "scroll")?;
                for (field, value) in [("deltaX", delta_x), ("deltaY", delta_y)] {
                    if !value.is_finite() || value.abs() > SCROLL_LIMIT {
                        return Err(ErrorBody::new(
                            ErrorKind::Malformed,
                            format!(
                                "scroll needs a finite {field} between -100000 and 100000 logical points, and this request has {value}"
                            ),
                        )
                        .with_reason(field));
                    }
                }
                announce(&format!(
                    "view.command {handle} scroll {delta_x} {delta_y}"
                ));
                view.scroll.add(delta_x, delta_y);
                Ok(json!({}))
            }
            "evaluate" => {
                let script = text(&arguments, "script", "evaluate")?;
                announce(&evaluate_announcement(&handle, &script));
                let value = view
                    .engine
                    .evaluate(view.id, &script)
                    .map_err(|error| refused(&handle, &error))?;
                self.collect(&handle, events)?;
                Ok(json!({ "value": value }))
            }
            "find" => {
                // The query is required and may be empty: an empty one is how a
                // cancelled search is told from one that found nothing, so it is a
                // value and not an absent field (M2-04).
                let query = find_query(&arguments, "find")?;
                let forward = optional_boolean(&arguments, "forward", "find", true)?;
                let match_case = optional_boolean(&arguments, "matchCase", "find", false)?;
                let regex = optional_boolean(&arguments, "regex", "find", false)?;
                announce(&format!(
                    "view.command {handle} find {query:?} forward={forward} matchCase={match_case} regex={regex}"
                ));
                let index = self
                    .views
                    .iter()
                    .position(|open| open.handle == handle)
                    .expect("the view was found before its command was read");
                let (id, capabilities) = (
                    self.views[index].id,
                    self.views[index].engine.capabilities(),
                );
                if !regex && capabilities.supports(EngineCapability::Find) {
                    // The engine's own find is the search.  It knows the page it is
                    // rendering, so its count is the engine's answer and arrives as
                    // `view.find-changed` on the frame clock, like a page's other
                    // reports (README.md, the engine capability matrix).  The call is accepted, never
                    // awaited: a real engine counts as it searches and can revise the
                    // number, which is why the count is an event and not this answer.
                    self.views[index]
                        .engine
                        .find(
                            id,
                            &FindRequest::new(&query)
                                .forward(forward)
                                .with_match_case(match_case),
                        )
                        .map_err(|error| refused(&handle, &error))?;
                    Ok(json!({}))
                } else if capabilities.supports(EngineCapability::Evaluate) {
                    // The two searches no engine's native find can take: a regular
                    // expression (nobody's native find is one) and any search at all on
                    // an engine that cannot find.  The page searches itself with the one
                    // script the host owns ([`crate::find`]), and answers two integers.
                    let script = crate::find::content_script(&query, forward, match_case, regex);
                    let answer = self.views[index]
                        .engine
                        .evaluate(id, &script)
                        .map_err(|error| refused(&handle, &error))?;
                    let (matches, active) =
                        crate::find::parse_answer(&answer).map_err(|sentence| {
                            ErrorBody::new(ErrorKind::Malformed, sentence)
                                .with_reason("find-script")
                        })?;
                    self.queue_find(index, &query, matches, active);
                    // The report travels on the queue every engine event travels on, and
                    // this answer carries it as well, the way the `evaluate` arm carries
                    // what the engine produced: a core that asked for a count gets it.
                    self.collect(&handle, events)?;
                    Ok(json!({}))
                } else {
                    // A missing capability is a named error and never a silent no-op
                    // (invariant 6): the sentence says the engine cannot search the page
                    // and which capability it lacks, and the *reason* is the capability a
                    // person acts on.  It is `find` on both paths -- a core asks for a
                    // find and is told the engine cannot do it, whatever the host would
                    // have needed to fake it -- so the two sentences differ and the
                    // reason does not.
                    let missing = if regex {
                        EngineCapability::Evaluate
                    } else {
                        EngineCapability::Find
                    };
                    Err(ErrorBody::new(
                        ErrorKind::CapabilityMissing,
                        if regex {
                            format!(
                                "the engine cannot search the page for a regular expression: no engine's native find takes one, and this engine does not claim the {} capability a content script would need",
                                missing.name()
                            )
                        } else {
                            format!(
                                "the engine cannot search the page: it does not claim the {} capability, and it cannot evaluate a content script either",
                                missing.name()
                            )
                        },
                    )
                    .with_reason("find"))
                }
            }
            "proxy" => {
                let proxy = proxy_config(&arguments)?;
                announce(&format!(
                    "view.command {handle} proxy {}{}",
                    proxy.kind(),
                    proxy
                        .host()
                        .map(|host| format!(
                            " {host}:{}",
                            proxy.port().expect("a proxy with a host has a port")
                        ))
                        .unwrap_or_default()
                ));
                let (id, engine) = (view.id, &mut view.engine);
                engine
                    .set_proxy(id, &proxy)
                    .map_err(|error| refused_command(&handle, &error))?;
                Ok(json!({}))
            }
            "clear-storage" => {
                let origin = origin_argument(&arguments)?;
                announce(&format!(
                    "view.command {handle} clear-storage {origin}"
                ));
                let (id, engine) = (view.id, &mut view.engine);
                let report = engine
                    .clear_storage(id, &origin)
                    .map_err(|error| refused_command(&handle, &error))?;
                // The answer is what the engine removed, not merely that it accepted:
                // a clear that said nothing left a person unable to tell an empty store
                // from a store the engine never reached (M5-05).
                Ok(json!({
                    "origin": origin,
                    "cookies": report.cookies(),
                    "localStorage": report.local_storage(),
                    "cache": report.cache(),
                    "serviceWorkers": report.service_workers(),
                }))
            }
            "save-page" => {
                let kind = text(&arguments, "kind", "save-page")?;
                let path = text(&arguments, "path", "save-page")?;
                let expected = match kind.as_str() {
                    "pdf" => ".pdf",
                    "screenshot" => ".bmp",
                    other => {
                        return Err(ErrorBody::new(
                            ErrorKind::Malformed,
                            format!(
                                "save-page needs kind to be pdf or screenshot, not {other:?}"
                            ),
                        )
                        .with_reason("kind"));
                    }
                };
                if !path.to_ascii_lowercase().ends_with(expected) {
                    return Err(ErrorBody::new(
                        ErrorKind::Malformed,
                        format!(
                            "save-page writes a {kind} only to a path ending in {expected}, not {path:?}"
                        ),
                    )
                    .with_reason("path"));
                }
                announce(&format!("view.command {handle} save-page {kind} {path}"));
                let id = view.id;
                self.engine
                    .save_page(id, &kind, Path::new(&path))
                    .map_err(|error| match error {
                        SavePageError::Unavailable(sentence) => ErrorBody::new(
                            ErrorKind::CapabilityMissing,
                            format!("{handle} cannot save a page: {sentence}"),
                        )
                        .with_reason("save-page"),
                        SavePageError::Engine(error) => refused(&handle, &error),
                    })?;
                Ok(json!({}))
            }
            "devtools" => {
                no_arguments(
                    "devtools",
                    "the engine opens an inspector for the page it is showing",
                    &arguments,
                )?;
                announce(&format!("view.command {handle} devtools"));
                let (id, engine) = (view.id, &mut view.engine);
                engine
                    .open_devtools(id)
                    .map_err(|error| refused_command(&handle, &error))?;
                Ok(json!({}))
            }
            "accessibility-tree" => {
                no_arguments(
                    "accessibility-tree",
                    "the engine exports the page's accessibility tree",
                    &arguments,
                )?;
                announce(&format!("view.command {handle} accessibility-tree"));
                let (id, engine) = (view.id, &mut view.engine);
                let tree = engine
                    .accessibility_tree(id)
                    .map_err(|error| refused_command(&handle, &error))?;
                Ok(json!({ "tree": tree }))
            }
            "permission" => {
                let origin = origin_argument(&arguments)?;
                let kind = text(&arguments, "kind", "permission")?;
                let verdict = text(&arguments, "verdict", "permission")?;
                let allow = match verdict.as_str() {
                    "allow" => true,
                    "deny" => false,
                    other => {
                        return Err(ErrorBody::new(
                            ErrorKind::Malformed,
                            format!(
                                "permission needs verdict to be allow or deny, not {other:?}"
                            ),
                        )
                        .with_reason("verdict"));
                    }
                };
                announce(&format!(
                    "view.command {handle} permission {verdict} {kind} {origin}"
                ));
                let (id, engine) = (view.id, &mut view.engine);
                engine
                    .apply_permission(id, &origin, &kind, allow)
                    .map_err(|error| refused_command(&handle, &error))?;
                Ok(json!({}))
            }
            other => Err(ErrorBody::new(
                ErrorKind::Malformed,
                format!(
                    "{other} is not a command this host has; v0 declares navigate, reload, stop, zoom, scroll, evaluate, find, proxy, clear-storage, save-page, devtools, accessibility-tree and permission"
                ),
            )
            .with_reason("command")),
        }
    }

    /// Answer `view.destroy`: the view goes, and a view that was already gone is not an
    /// error (the schema says so: "the view being absent is what was asked for").
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] when the parameters name no view at all.
    pub fn destroy(&mut self, params: &Value) -> Result<Value, ErrorBody> {
        let handle = text(params, "view", "view.destroy")?;
        match self.views.iter().position(|open| open.handle == handle) {
            Some(index) => {
                let open = self.views.remove(index);
                // A suspended view has no backend attachment to release, but it keeps
                // a page file and a record, and both go with it.
                if !open.suspended {
                    let _ = self.backend.destroy(open.id);
                }
                // The page belonged to the view: a destroyed view that left its file
                // behind would be a megabyte the window can no longer be told to draw.
                if let Some(pages) = self.pages.as_ref() {
                    pages.forget(open.id.get());
                }
                announce(&format!("view.destroy {handle} detached"));
            }
            None => announce(&format!("view.destroy {handle} was already gone")),
        }
        // The pane the view filled is gone: a window that kept drawing it would be
        // drawing a view this host no longer has.
        self.refresh_window();
        Ok(json!({}))
    }

    /// Answer `download.cancel`: ask the engine to stop a download (M4-09).
    ///
    /// The download table decides whether there is anything to cancel.  An ended
    /// download answers the empty object the schema names, because the caller's
    /// question was "is it over?" and the answer is yes; the engine is asked only for
    /// one that is still running.  The end itself travels as `download.finished` on the
    /// frame clock and never in this answer, for the same reason a load's end does not.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::CapabilityMissing`] when this build has no engine process at all,
    /// and [`ErrorKind::Malformed`] naming `download` for a request that names none, a
    /// download this host does not hold, or an engine that refuses the cancellation.
    pub fn download_cancel(&mut self, params: &Value) -> Result<Value, ErrorBody> {
        if let Some(reason) = self.engine.reason() {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!("there is no engine process to cancel a download: {reason}"),
            )
            .with_reason("download"));
        }
        let Some(id) = self.downloads.begin_cancel(params)? else {
            return Ok(json!({}));
        };
        self.engine.cancel_download(&id).map_err(|error| {
            ErrorBody::new(
                ErrorKind::Malformed,
                format!("{id} could not be cancelled: {error}"),
            )
            .with_reason("download")
        })?;
        announce(&format!("download.cancel {id} asked the engine to stop"));
        Ok(json!({}))
    }

    /// Answer `download.open`: hand a finished download to the desktop's opener.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] naming `download` for a download this host does not
    /// hold or one that has no whole file, and [`ErrorKind::CapabilityMissing`] when
    /// the opener cannot be started or refuses -- a machine with no opener is a missing
    /// platform capability, not a broken download.
    pub fn download_open(&mut self, params: &Value) -> Result<Value, ErrorBody> {
        let path = self.downloads.open_target(params)?;
        self.run_opener(&path, "download.open")?;
        announce(&format!("download.open {}", path.display()));
        Ok(json!({}))
    }

    /// Answer `download.reveal`: show a finished download's directory.
    ///
    /// # Errors
    ///
    /// What [`Browser::download_open`] answers; revealing a path with no directory is
    /// `capability-missing` with the reason that says so.
    pub fn download_reveal(&mut self, params: &Value) -> Result<Value, ErrorBody> {
        let path = self.downloads.target(params, "download.reveal")?;
        self.run_opener(&path, "download.reveal")?;
        announce(&format!("download.reveal {}", path.display()));
        Ok(json!({}))
    }

    /// Run the table's opener on `path`, as `method` asked it to.
    ///
    /// `reveal` and `open` are one call with two targets, which is why the method's name
    /// is the refusal's reason: a person reading *Messages* can tell which command
    /// wanted the desktop and could not have it.
    fn run_opener(&self, path: &Path, method: &str) -> Result<(), ErrorBody> {
        let opened = if method == "download.reveal" {
            self.downloads.reveal(path)
        } else {
            self.downloads.open(path)
        };
        opened.map_err(|error| {
            ErrorBody::new(ErrorKind::CapabilityMissing, error.to_string()).with_reason(method)
        })
    }

    /// The downloads this host is writing, for a test or a diagnostic.
    #[must_use]
    pub fn downloads(&self) -> &Downloads {
        &self.downloads
    }

    /// Point the download table's opener at `program`, for a test or a caller that knows
    /// what opening a file means on this machine.
    pub fn set_download_opener(&mut self, program: impl Into<std::path::PathBuf>) {
        self.downloads.set_opener(program);
    }

    /// Apply an event the core sent: where a view sits, which view has the focus,
    /// the tab strip, and the open prompt.
    ///
    /// These are the two messages the core *states* rather than asks for (README.md,
    /// the IPC; task M1-01).  A frame's layout and its focused window are core state
    /// (the object model, invariant 4), so the core decides them and this host applies them to
    /// the display backend it chose -- it never answers with a rectangle of its own.
    ///
    /// Each is applied twice and in one order: the display backend first, which is what
    /// tells the engine the backend presents, and then the control handle, which is the
    /// same engine reached the other way (see the module documentation).  Holding both
    /// to one value is what makes "the control plane and the presented engine agree" a
    /// fact about the process instead of a hope about it.  The rectangle and the focus
    /// are recorded on the view as well, for [`Browser::view_rect`],
    /// [`Browser::view_focused`] and a log line.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`], naming the event and the field, for an event the host
    /// does not apply (the three the host *sends*), a payload with no `view`, no `rect`
    /// or no `focused`, a view this host does not have, a `rect` that is not
    /// `[x, y, width, height]` of integers with a non-negative origin and a positive
    /// size, and a refusal the backend or the engine gave.  A refusal is reported as
    /// `malformed` because the schema's error kinds are a closed list (the IPC): a
    /// new kind is a protocol change, not a convenience.
    pub fn apply_event(&mut self, name: EventName, payload: &Value) -> Result<(), ErrorBody> {
        match name {
            EventName::KeymapChanged => self.set_keymap(payload),
            EventName::ViewShow => self.show(payload),
            EventName::ViewHide => self.hide(payload),
            EventName::ViewSuspend => self.suspend(payload),
            EventName::ViewResume => self.resume(payload),
            EventName::TabStrip => self.set_strip(payload),
            EventName::FacesChanged => self.set_faces(payload),
            EventName::ChromeLayout => self.set_layout(payload),
            EventName::ChromeModeLine => self.set_mode_line(payload),
            EventName::ChromeRows => self.set_echo_rows(payload),
            EventName::Prompt => self.set_prompt(payload),
            EventName::PromptClose => self.close_prompt(),
            EventName::ViewFocus => self.focus_view(payload),
            EventName::ViewPermissionDecision => self.apply_permission_decision(payload),
            other => Err(refusal(
                other,
                "event",
                format!(
                    "is not an event the host applies: the core states a view's rectangle with view.show, takes it out of the window with view.hide, releases its surface with view.suspend, rebuilds it with view.resume, moves focus with view.focus, replaces its grammar with keymap.changed, installs its palette with faces.changed, states its mode line with chrome.mode-line, its tab strip with tab.strip, its echo area with chrome.rows, its open prompt with prompt and its closed prompt with prompt.close, answers a page's permission request with view.permission-decision, and {other} is one the host reports"
                ),
            )),
        }
    }

    /// Answer a page's permission request on the view and origin the core named.
    ///
    /// The decision is applied through [`anansi_view::Engine::apply_permission`] and
    /// nowhere else: the engine keeps the callback CEF or WebKit is holding, and the
    /// host must not resolve some other view or another origin's request.  A stored
    /// decision arrives here on a later visit just like a fresh prompt's answer, with
    /// no way for the host to tell the two apart -- which is what makes the core the
    /// one owner of whether a page is asked (M6-01c).
    fn apply_permission_decision(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ViewPermissionDecision;
        let handle = event_text(event, payload, "view")?;
        let origin = event_origin(event, payload, "origin")?;
        let kind = event_text(event, payload, "kind")?;
        if !PERMISSION_KINDS.contains(&kind.as_str()) {
            return Err(refusal(
                event,
                "kind",
                format!(
                    "needs a permission kind the core knows ({}), not {kind:?}",
                    PERMISSION_KINDS.join(", ")
                ),
            ));
        }
        let verdict = event_text(event, payload, "verdict")?;
        let allow = match verdict.as_str() {
            "allow" => true,
            "deny" => false,
            other => {
                return Err(refusal(
                    event,
                    "verdict",
                    format!("needs verdict to be allow or deny, not {other:?}"),
                ));
            }
        };
        let index = self.open_index(event, &handle)?;
        let view = &mut self.views[index];
        let (id, engine) = (view.id, &mut view.engine);
        engine
            .apply_permission(id, &origin, &kind, allow)
            .map_err(|error| refused_command(&handle, &error))?;
        Ok(())
    }

    /// Replace the routing grammar with the snapshot the core compiled.
    ///
    /// The whole router is replaced rather than patched: a prefix half-typed against
    /// the old grammar has no meaning in the new one (the key routing).  A snapshot the
    /// input crate refuses is a malformed event, because the two sides disagree about
    /// the shape of a value the core owns.
    fn set_keymap(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::KeymapChanged;
        let text = serde_json::to_string(payload)
            .map_err(|error| refusal(event, "keymap", format!("could not be read: {error}")))?;
        let snapshot = Snapshot::from_json(&text).map_err(|error| {
            refusal(
                event,
                "keymap",
                format!("is not the compiled keymap the core sends: {error}"),
            )
        })?;
        let router = Router::new(snapshot).map_err(|error| {
            refusal(
                event,
                "keymap",
                format!("is not a routing grammar: {error}"),
            )
        })?;
        self.router = Some(router);
        self.clear_which_key();
        // The window's claim set changed with the grammar, so it is sent even when the
        // chrome's picture did not move (ADR-083).
        self.refresh_window();
        Ok(())
    }

    /// Apply `view.hide`: the view leaves the window but stays open.
    ///
    /// A tab switch hides every view of the tab it leaves; the engines keep their
    /// pages and scroll positions, and a later `view.show` puts them back without a
    /// reload.  Hiding a view that is already hidden is not an error: only the
    /// newest visibility matters, which is why the schema declares the event
    /// coalescible.
    fn hide(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ViewHide;
        let handle = event_text(event, payload, "view")?;
        let index = self.open_index(event, &handle)?;
        if self.views[index].visible {
            self.views[index].visible = false;
            self.views[index].scroll.clear();
            self.cancel_key_prefix();
            announce(&format!("view.hide {handle} hidden"));
            self.refresh_window();
        }
        Ok(())
    }

    /// Apply `view.suspend`: release the view's engine and surface, keep its handle.
    ///
    /// This is the memory policy M1-10's `tab-unload` sends.  The backend attachment is
    /// destroyed -- for Chromium that closes the browser and lets its renderer exit -- and
    /// the control handle is replaced with the refusing [`NoEngine`], so nothing in this
    /// host can command a surface that is gone.  The record stays: the core's frame, panes
    /// and buffers still name this handle, and `view.resume` rebuilds it at the rectangle
    /// it had, unfocused.  The page file is forgotten too; the pixels belong to the engine
    /// that painted them.  Suspending a view that is already suspended changes nothing,
    /// because a coalesced suspend and a repeated one mean the same state.
    fn suspend(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ViewSuspend;
        let handle = event_text(event, payload, "view")?;
        let index = self.open_index(event, &handle)?;
        if self.views[index].suspended {
            return Ok(());
        }
        let id = self.views[index].id;
        self.backend.destroy(id).map_err(|error| {
            refusal(
                event,
                "view",
                format!("could not release {handle}'s surface: {error}"),
            )
        })?;
        if let Some(pages) = self.pages.as_ref() {
            pages.forget(id.get());
        }
        let open = &mut self.views[index];
        open.engine = Box::new(NoEngine);
        open.suspended = true;
        open.visible = false;
        open.focused = false;
        open.scroll.clear();
        open.frame = None;
        open.pending.clear();
        announce(&format!("view.suspend {handle} released"));
        self.refresh_window();
        Ok(())
    }

    /// Apply `view.resume`: rebuild a suspended view under the handle it already has.
    ///
    /// A fresh engine surface is attached at the rectangle and scale the host recorded.
    /// Suspend clears focus, so the view comes back unfocused; the core follows with
    /// `view.focus` as it does for any activation.  The page is not navigated here: its
    /// address is the core's, and the core follows a resume with `view.command navigate`.
    /// Resuming a live view is a no-op, which is what makes a retry safe.  If the engine
    /// or backend refuses, the half-built attachment is destroyed and the view stays
    /// suspended.
    fn resume(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ViewResume;
        let handle = event_text(event, payload, "view")?;
        let index = self.open_index(event, &handle)?;
        if !self.views[index].suspended {
            return Ok(());
        }
        let (id, rect, focused) = {
            let open = &self.views[index];
            (open.id, open.rect, open.focused)
        };
        let (mut control, presented) = self.handles();
        self.backend
            .attach(id, presented, rect, self.scale)
            .map_err(|error| {
                refusal(
                    event,
                    "view",
                    format!("could not rebuild {handle}'s surface: {error}"),
                )
            })?;
        let scripts = self.preload_scripts();
        let attached = (|| -> Result<(), ErrorBody> {
            control
                .set_view_rect(id, rect, self.scale)
                .map_err(|error| {
                    refusal(
                        event,
                        "view",
                        format!("could not tell {handle}'s engine its rectangle: {error}"),
                    )
                })?;
            control.focus(id, focused).map_err(|error| {
                refusal(
                    event,
                    "view",
                    format!("could not restore {handle}'s focus: {error}"),
                )
            })?;
            if !self.intercept.is_empty() {
                control
                    .set_intercept_rules(&self.intercept)
                    .map_err(|error| {
                        refusal(
                            event,
                            "intercept",
                            format!("could not restore {handle}'s request rules: {error}"),
                        )
                    })?;
            }
            control.set_preload_scripts(id, &scripts).map_err(|error| {
                refusal(
                    event,
                    "content",
                    format!("could not restore {handle}'s document-start scripts: {error}"),
                )
            })?;
            self.backend.focus(id, focused).map_err(|error| {
                refusal(
                    event,
                    "view",
                    format!("could not restore {handle}'s focus in the backend: {error}"),
                )
            })
        })();
        if let Err(error) = attached {
            let _ = self.backend.destroy(id);
            return Err(error);
        }
        let open = &mut self.views[index];
        open.engine = control;
        open.suspended = false;
        open.visible = false;
        open.frame = None;
        open.pending.clear();
        announce(&format!("view.resume {handle} attached"));
        self.refresh_window();
        Ok(())
    }

    /// Replace the strip with the core's snapshot.
    ///
    /// The whole value is replaced: the core owns order, activity, pinning and
    /// depth, and a host that patched rows would be deciding which tab is current.
    /// An older revision is refused, because a coalescible snapshot that arrives
    /// after a newer one would make the strip go backwards.  An equal revision is
    /// not a redraw: the core sends only when a rendered row changes, and a host
    /// that received the same strip twice has nothing to draw.
    fn set_strip(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::TabStrip;
        let strip: TabStrip = serde_json::from_value(payload.clone()).map_err(|error| {
            refusal(
                event,
                "tabs",
                format!("could not be read as a tab strip: {error}"),
            )
        })?;
        if strip.revision() < self.strip.revision() {
            return Err(refusal(
                event,
                "revision",
                format!(
                    "is {} but the host already has revision {}; a strip snapshot never goes backwards",
                    strip.revision(),
                    self.strip.revision()
                ),
            ));
        }
        if strip.revision() == self.strip.revision() && strip != self.strip {
            return Err(refusal(
                event,
                "revision",
                format!(
                    "is {} twice with different rows; equal revisions name the same strip",
                    strip.revision()
                ),
            ));
        }
        if strip != self.strip {
            announce(&format!(
                "tab.strip revision {} with {} rows",
                strip.revision(),
                strip.rows().len()
            ));
            self.strip = strip;
            self.refresh_window();
        }
        Ok(())
    }

    /// The strip the core last stated.
    #[must_use]
    pub fn strip(&self) -> &TabStrip {
        &self.strip
    }

    /// The faces sheet the core last stated (M3-06).
    ///
    /// It is the value the window is handed, and the theme it names is the core's
    /// answer; `system` is left for the window to resolve against the platform's
    /// dark preference.  Empty is the state before `faces.changed` arrives, which
    /// draws exactly as the chrome did before faces.
    #[must_use]
    pub fn faces(&self) -> &Faces {
        &self.faces
    }

    /// The chrome layout the core last stated (`chrome.layout`).
    #[must_use]
    pub fn layout(&self) -> ChromeLayout {
        self.layout.clone()
    }

    /// Apply the core's faces sheet: the theme and both stylesheets (M3-06).
    ///
    /// The core owns the palette and sends both sheets, so nothing is chosen here;
    /// the window installs the one the theme names, and `system` is left for it to
    /// answer.  A sheet the window cannot read is the host's refusal and not a
    /// crash: the schema validated the line, so a failure here names the field.
    /// An empty sheet is a sheet with no rules, which draws as before faces.
    ///
    /// `Faces` is `#[serde(default)]` so that an older peer's state can be read,
    /// which also makes a payload that omits `dark` deserialize as an empty dark
    /// sheet.  A `faces.changed` line is required by the schema to carry all three
    /// fields, so they are checked here before the value is built: a missing or
    /// non-string field is a refusal that names it, not a sheet that blanks one
    /// theme silently.
    fn set_faces(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::FacesChanged;
        for field in ["theme", "light", "dark"] {
            if payload.get(field).and_then(Value::as_str).is_none() {
                return Err(refusal(
                    event,
                    field,
                    "is missing or is not a string; a sheet names its theme and both stylesheets",
                ));
            }
        }
        let faces: Faces = serde_json::from_value(payload.clone()).map_err(|error| {
            refusal(
                event,
                "faces",
                format!("could not be read as a stylesheet: {error}"),
            )
        })?;
        self.faces = faces;
        self.refresh_window();
        Ok(())
    }

    /// Apply the chrome's layout: the interface and the tab strip's placement.
    ///
    /// The core owns the choice from its `interface` and strip rows; this host
    /// stores the value and hands it to the window, which draws the arrangement.
    /// The three required fields are checked by name so a payload that omitted
    /// one is a refusal naming it rather than a layout defaulted silently.
    fn set_layout(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ChromeLayout;
        for field in ["interface", "strip-position", "strip-width"] {
            if payload.get(field).is_none() {
                return Err(refusal(
                    event,
                    field,
                    format!("needs a {field}, and this layout has none"),
                ));
            }
        }
        let layout: ChromeLayout = serde_json::from_value(payload.clone()).map_err(|error| {
            refusal(
                event,
                "layout",
                format!("could not be read as a chrome layout: {error}"),
            )
        })?;
        self.layout = layout;
        self.refresh_window();
        Ok(())
    }

    /// Apply the rows the core's echo area holds (M3-06).
    ///
    /// The whole list replaces the last one: the core writes what the latest
    /// command said, so a new list is the echo area's new content and an empty
    /// list is how a core that has nothing to say clears it.  This host does not
    /// keep a log, number the rows or wrap a message of its own around them.
    /// The schema says a row is a non-empty string; `serde` does not enforce a
    /// schema, so an empty row and an over-long list are refused here by name --
    /// a row a person cannot see, or a list the core did not promise, would be a
    /// chrome the core and the host disagree about.
    fn set_echo_rows(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ChromeRows;
        let listed = payload
            .get("rows")
            .and_then(Value::as_array)
            .ok_or_else(|| {
                refusal(
                    event,
                    "rows",
                    "is missing or is not an array; the echo area is a list of rows",
                )
            })?;
        if listed.len() > ECHO_ROWS_MAX {
            return Err(refusal(
                event,
                "rows",
                format!(
                    "has {} rows; the echo area holds at most {ECHO_ROWS_MAX}",
                    listed.len()
                ),
            ));
        }
        let mut rows = Vec::with_capacity(listed.len());
        for row in listed {
            let text = row.as_str().filter(|text| !text.is_empty());
            let Some(text) = text else {
                return Err(refusal(
                    event,
                    "rows",
                    format!("has a row that is not a non-empty string: {row}"),
                ));
            };
            rows.push(text.to_owned());
        }
        if rows != self.echo_rows {
            announce(&format!("chrome.rows with {} row(s)", rows.len()));
            self.echo_rows = rows;
            self.refresh_window();
        }
        Ok(())
    }

    /// Apply the mode line the core sent (ADR-051).
    ///
    /// The row is the core's whole mode line: which facts it carries, in which
    /// order, and what the buffer is called are decisions the core makes, so this
    /// host replaces what it draws with the spans it was given and composes
    /// nothing.  The schema bounds a row at `MODE_LINE_SPANS_MAX` spans; `serde`
    /// does not enforce a schema, so an over-long row is refused here by name -- a
    /// row the core did not promise would be a chrome the two sides disagree
    /// about.  A mode line with no spans is a window with no buffer to describe,
    /// which is a legitimate state and not an error.
    fn set_mode_line(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ChromeModeLine;
        let listed = payload
            .get("spans")
            .and_then(Value::as_array)
            .ok_or_else(|| {
                refusal(
                    event,
                    "spans",
                    "is missing or is not an array; a mode line is a row of spans",
                )
            })?;
        if listed.len() > MODE_LINE_SPANS_MAX {
            return Err(refusal(
                event,
                "spans",
                format!(
                    "has {} spans; a mode line holds at most {MODE_LINE_SPANS_MAX}",
                    listed.len()
                ),
            ));
        }
        let mode_line: ModeLine = serde_json::from_value(payload.clone()).map_err(|error| {
            refusal(
                event,
                "spans",
                format!("could not be read as a row of spans: {error}"),
            )
        })?;
        // The window's title travels beside the spans: it changes at the same
        // moments (a title, an address, a focus, a tab switch), and the core is
        // what names it (ADR-095).  A title that is not a string is refused by
        // name, and one the schema bounds as a row's text is bounded here too.
        let title = match payload.get("title") {
            None | Some(Value::Null) => None,
            Some(Value::String(text)) if text.len() <= MODE_LINE_TITLE_MAX => Some(text.clone()),
            Some(_) => {
                return Err(refusal(
                    event,
                    "title",
                    format!(
                        "is not a string of at most {MODE_LINE_TITLE_MAX} bytes; a window's \
                         title is the core's text"
                    ),
                ));
            }
        };
        if self.mode_line.as_ref() != Some(&mode_line) || self.window_title != title {
            announce(&format!(
                "chrome.mode-line with {} span(s)",
                mode_line.spans().len()
            ));
            self.mode_line = Some(mode_line);
            self.window_title = title;
            self.refresh_window();
        }
        Ok(())
    }

    /// Replace the prompt the chrome draws with the one the core stated.
    ///
    /// The payload is the core's whole prompt snapshot, already filtered and
    /// limited: this host does not select, mark or run a row (M2-01).  An empty
    /// row list is an open prompt with no match, not a close; `prompt.close` is
    /// how the core says the prompt area is gone.
    fn set_prompt(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::Prompt;
        let prompt: Prompt = serde_json::from_value(payload.clone()).map_err(|error| {
            refusal(
                event,
                "prompt",
                format!("could not be read as a prompt: {error}"),
            )
        })?;
        // The schema's minimums are not carried by `serde` itself, and a title
        // or row id that is empty would make the chrome name nothing.
        if prompt.title().is_empty() {
            return Err(refusal(
                event,
                "title",
                "is empty; a prompt names what it asks",
            ));
        }
        if let Some(row) = prompt.rows().iter().find(|row| row.id().is_empty()) {
            return Err(refusal(
                event,
                "rows",
                format!("has a row whose id is empty: {:?}", row.title()),
            ));
        }
        let mut ids = BTreeSet::new();
        if let Some(row) = prompt.rows().iter().find(|row| !ids.insert(row.id())) {
            return Err(refusal(
                event,
                "rows",
                format!("has two rows with the id {:?}", row.id()),
            ));
        }
        if prompt.selected() >= prompt.rows().len() && prompt.selected() != 0 {
            return Err(refusal(
                event,
                "selected",
                format!(
                    "is {} but the prompt has {} row(s)",
                    prompt.selected(),
                    prompt.rows().len()
                ),
            ));
        }
        if prompt.is_menu() && prompt.anchor().is_none() {
            return Err(refusal(
                event,
                "anchor",
                "is missing for a menu prompt; a traditional menu needs the point it opens at",
            ));
        }
        if !prompt.is_menu() && prompt.anchor().is_some() {
            return Err(refusal(
                event,
                "anchor",
                "belongs only to a menu prompt; an ordinary prompt has no anchor",
            ));
        }
        if let Some(anchor) = prompt.anchor()
            && (anchor.x() < 0 || anchor.y() < 0)
        {
            return Err(refusal(
                event,
                "anchor",
                format!(
                    "is ({}, {}), but a frame anchor is a non-negative point",
                    anchor.x(),
                    anchor.y()
                ),
            ));
        }
        if self.prompt.as_ref() != Some(&prompt) {
            announce(&format!(
                "prompt {:?} with {} rows",
                prompt.title(),
                prompt.rows().len()
            ));
            self.prompt = Some(prompt);
            // A chord that opened the prompt may have left its text to swallow;
            // the prompt's first character must not be the chord's leftover.
            self.swallow_text = false;
            // A prompt owns the keyboard now; a prefix hint would be about a
            // grammar the person has already left, and the router must not
            // complete that prefix with the prompt's first key.
            self.cancel_key_prefix();
            self.refresh_window();
        }
        Ok(())
    }

    /// Forget the open prompt because the core closed it.
    ///
    /// The host draws no prompt area once this returns; a later `prompt` event
    /// opens a new one.  Closing a prompt that is already closed is a no-op, so a
    /// repeated close does not redraw the window.
    fn close_prompt(&mut self) -> Result<(), ErrorBody> {
        if self.prompt.take().is_some() {
            announce("prompt closed");
            self.refresh_window();
        }
        Ok(())
    }

    /// The prompt the core last stated, or `None` when no prompt is open.
    #[must_use]
    pub fn prompt(&self) -> Option<&Prompt> {
        self.prompt.as_ref()
    }

    /// Run the prompt row a pointer clicked, and answer whether it was sent.
    ///
    /// The window hit-tests its own GTK labels and names the row by the core's id.
    /// The core owns the row's action; this host checks that the prompt it last stated
    /// still offers that id and sends one reliable @code{prompt.input} with kind
    /// @code{row}, which runs exactly that row even when another is marked.  An id the
    /// prompt no longer offers does nothing: a click can race a refresh that removed
    /// the row, and running the row now in that position would be the wrong command.
    pub fn prompt_row(&mut self, id: &str) -> bool {
        let Some(prompt) = self.prompt.as_ref() else {
            return false;
        };
        if !prompt.rows().iter().any(|row| row.id() == id) {
            return false;
        }
        self.send_prompt_input("row", id);
        true
    }

    /// Move the open prompt's selection to the row the pointer entered, and
    /// answer whether a prompt accepted the hover.
    ///
    /// Only a traditional menu follows the pointer: the bottom prompt keeps its
    /// keyboard selection, and a row the prompt no longer offers is ignored for
    /// the same race `prompt_row` guards against.  The core owns the selection,
    /// so the window names the row and the host sends one reliable
    /// @code{prompt.input} with kind @code{hover}.
    pub fn prompt_hover(&mut self, id: &str) -> bool {
        let Some(prompt) = self.prompt.as_ref() else {
            return false;
        };
        if !prompt.is_menu() || !prompt.rows().iter().any(|row| row.id() == id) {
            return false;
        }
        self.send_prompt_input("hover", id);
        true
    }

    /// Dismiss the open prompt because a click landed outside its rows.
    ///
    /// The window reports a click on the prompt's title, input, preview, tab strip,
    /// mode line or echo area; the page area reports its own pointer on the input
    /// path.  Both end here, so both send the same reliable @code{prompt.input} with
    /// @code{ESC}.  A prompt that has already closed answers no, and a click with no
    /// prompt open is not forwarded to the page as an escape key.
    pub fn prompt_outside(&mut self) -> bool {
        if self.prompt.is_none() {
            return false;
        }
        self.send_prompt_input("key", "ESC");
        true
    }

    /// Tell the core the page area changed size, when a serving loop is there.
    ///
    /// The core owns the frame's layout, so the host reports the space the window gave
    /// it and the core resizes the frame with `resize-frame!`, answering with the views'
    /// new rectangles through `view.show`.
    pub fn window_resized(&mut self, width: u32, height: u32) {
        if width == 0 || height == 0 {
            return;
        }
        let Some(commands) = self.commands.as_ref() else {
            return;
        };
        let _ = commands.send(Outgoing::new(
            EventName::WindowResized,
            json!({ "width": width, "height": height }),
        ));
    }

    /// Forward a gesture on a tab-strip row to the core, and answer whether one was.
    ///
    /// The window hit-tests its own rows and names the row by the core's id and the
    /// action the gesture asked for.  The core owns the tree and which tab is active,
    /// so this host only checks the strip it last drew still offers that id (and the
    /// move target, when one is named) and sends one reliable @code{tab.click}, which
    /// the core applies through the same rules its keyboard commands use.  An id the
    /// strip no longer offers does nothing: a gesture can race a strip that changed,
    /// and acting on a stale id would act on a row the person is not pointing at.
    pub fn tab_click(
        &mut self,
        id: u64,
        action: TabAction,
        target: Option<u64>,
        placement: Option<TabPlacement>,
    ) -> bool {
        if !self.strip.rows().iter().any(|row| row.id() == id) {
            return false;
        }
        let Some(commands) = self.commands.as_ref() else {
            return false;
        };
        let action = match action {
            TabAction::Activate => "activate",
            TabAction::Close => "close",
            TabAction::Collapse => "collapse",
            TabAction::Move => {
                let Some(placement) = placement else {
                    return false;
                };
                if placement == TabPlacement::Into && target.is_none() {
                    return false;
                }
                if let Some(target) = target
                    && !self.strip.rows().iter().any(|row| row.id() == target)
                {
                    return false;
                }
                let mut payload = json!({
                    "tab": id,
                    "action": "move",
                    "target": target,
                    "placement": placement.name(),
                });
                let _ = commands.send(Outgoing::new(EventName::TabClick, payload.take()));
                return true;
            }
        };
        let _ = commands.send(Outgoing::new(
            EventName::TabClick,
            json!({ "tab": id, "action": action }),
        ));
        true
    }

    /// Send the core the new-tab command when the tab strip's + button was clicked.
    ///
    /// The button is chrome input like a tab click, and it needs no tab id because
    /// it adds a tab rather than selecting or closing one.  The host sends the same
    /// `command` event a keyboard binding sends, naming the core's `new-tab` command;
    /// the core owns the new tab and its start page.  Answers whether the command
    /// had a serving loop to reach.
    pub fn new_tab(&mut self) -> bool {
        self.send_command("new-tab-button", "new-tab")
    }

    /// Send the core the back command when the clickable back button was clicked.
    ///
    /// The button is chrome input like the strip's + button: it names no view,
    /// and the host sends the same `command` event a keyboard binding sends,
    /// naming the core's `back` command, so the visit tree stays the one owner.
    /// Answers whether the command had a serving loop to reach.
    pub fn navigate_back(&mut self) -> bool {
        self.send_command("back-button", "back")
    }

    /// Send the core the forward command when the clickable forward button was clicked.
    ///
    /// Answers whether the command had a serving loop to reach.
    pub fn navigate_forward(&mut self) -> bool {
        self.send_command("forward-button", "forward")
    }

    /// Whether the named view is currently in the window, or [`None`] when this host
    /// has no view called `handle`.
    #[must_use]
    pub fn view_visible(&self, handle: &str) -> Option<bool> {
        self.views
            .iter()
            .find(|open| open.handle == handle)
            .map(|open| open.visible)
    }

    /// Whether the named view is suspended, or [`None`] when this host has no view
    /// called `handle`.
    #[must_use]
    pub fn view_suspended(&self, handle: &str) -> Option<bool> {
        self.views
            .iter()
            .find(|open| open.handle == handle)
            .map(|open| open.suspended)
    }

    /// The rectangle the core has placed the named view at, or [`None`] when this host
    /// has no view called `handle`.
    ///
    /// A view the core has not placed yet answers the rectangle it was attached at,
    /// which is the whole window.
    #[must_use]
    pub fn view_rect(&self, handle: &str) -> Option<Rect> {
        self.views
            .iter()
            .find(|open| open.handle == handle)
            .map(|open| open.rect)
    }

    /// Whether the core has told this host that the named view has the keyboard focus,
    /// or [`None`] when this host has no view called `handle`.
    ///
    /// A view the core has not focused yet answers `false`, because a view that never
    /// hears otherwise stays unfocused (the schema's own rule for `view.focus`).
    #[must_use]
    pub fn view_focused(&self, handle: &str) -> Option<bool> {
        self.views
            .iter()
            .find(|open| open.handle == handle)
            .map(|open| open.focused)
    }

    /// How many views this host has open, which is what `view.destroy` and the window's
    /// own bookkeeping take a view from.
    #[must_use]
    pub fn view_count(&self) -> usize {
        self.views.len()
    }

    /// Apply `view.show`: this view occupies `rect` from now on.
    ///
    /// The payload's `rect` is parsed before the view is looked up, because a bad
    /// rectangle is a bad message whatever it names and the sentence should say which
    /// field was wrong rather than which view it was about.
    fn show(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ViewShow;
        let handle = event_text(event, payload, "view")?;
        let rect = rectangle(event, payload)?;
        let buffer = event_optional_text(event, payload, "buffer")?;
        let index = self.open_index(event, &handle)?;
        if self.views[index].suspended {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "{handle} is suspended and has no engine surface; send view.resume before view.show"
                ),
            )
            .with_reason("suspended"));
        }
        let id = self.views[index].id;
        self.backend.resize(id, rect).map_err(|error| {
            refusal(
                event,
                "rect",
                format!("could not move {handle} in this display backend: {error}"),
            )
        })?;
        self.views[index]
            .engine
            .set_view_rect(id, rect, self.scale)
            .map_err(|error| {
                refusal(
                    event,
                    "rect",
                    format!("could not tell {handle}'s engine its rectangle: {error}"),
                )
            })?;
        self.views[index].rect = rect;
        self.views[index].visible = true;
        if let Some(buffer) = buffer {
            self.views[index].buffer = Some(buffer);
        }
        announce(&format!(
            "view.show {handle} {},{} {}x{}",
            rect.x,
            rect.y,
            rect.width(),
            rect.height()
        ));
        // The window draws the frame the core just stated, so a split is visible as
        // soon as the second pane has a rectangle.
        self.refresh_window();
        Ok(())
    }

    /// Apply `view.focus`: the keyboard belongs to this view, or no longer does.
    ///
    /// Both the view that gained focus and the one that gave it up are told, so nothing
    /// here has to infer which view lost it.
    fn focus_view(&mut self, payload: &Value) -> Result<(), ErrorBody> {
        let event = EventName::ViewFocus;
        let handle = event_text(event, payload, "view")?;
        let focused = payload
            .get("focused")
            .and_then(Value::as_bool)
            .ok_or_else(|| {
                refusal(
                    event,
                    "focused",
                    format!(
                        "needs a focused that is true or false, and this event's is {}",
                        payload.get("focused").unwrap_or(&Value::Null)
                    ),
                )
            })?;
        let index = self.open_index(event, &handle)?;
        if self.views[index].suspended {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "{handle} is suspended and has no engine surface; send view.resume before view.focus"
                ),
            )
            .with_reason("suspended"));
        }
        let id = self.views[index].id;
        self.backend.focus(id, focused).map_err(|error| {
            refusal(
                event,
                "focused",
                format!("could not focus {handle} in this display backend: {error}"),
            )
        })?;
        self.views[index]
            .engine
            .focus(id, focused)
            .map_err(|error| {
                refusal(
                    event,
                    "focused",
                    format!("could not tell {handle}'s engine about the focus: {error}"),
                )
            })?;
        self.views[index].focused = focused;
        // The keyboard changed hands, so a prefix typed into the previous view
        // cannot continue here.
        self.cancel_key_prefix();
        announce(&format!("view.focus {handle} {focused}"));
        // Focus decides which view's mode line the window shows, so it is a change of
        // the whole state and not only of a pane's border.
        self.refresh_window();
        Ok(())
    }

    /// The position of the view `handle` names, or the refusal that names the event.
    ///
    /// A position and not a borrow, because the caller writes to the backend as well and
    /// the two are different fields of this struct.
    fn open_index(&self, event: EventName, handle: &str) -> Result<usize, ErrorBody> {
        self.views
            .iter()
            .position(|open| open.handle == handle)
            .ok_or_else(|| {
                refusal(
                    event,
                    "view",
                    format!("names the view {handle}, and this host has no view called that"),
                )
            })
    }

    /// Drain the view's events, present the frames it produced, and queue the events
    /// for the serving loop's next tick.
    ///
    /// The presentation is the headless demo's display: a frame that its recording backend
    /// never presented is a frame the demo produced into nothing, and the demo's job is to
    /// exercise the path a real engine will take.  A windowed session's display is the
    /// window, and [`Browser::paint`] is what shows a frame there -- including between
    /// requests, where [`Browser::tick`] is the caller.  A backend refusal is reported and
    /// the events still travel, because an engine's news matters more than a surface's
    /// complaint.
    ///
    /// The frame is presented into the rectangle the core placed the view at, and not
    /// into the window: a present tells the engine where it composes, so presenting at
    /// the window would undo the layout the core stated with `view.show` on the first
    /// frame after it (M1-01).  A view the core has not placed is the whole window,
    /// which is where it was attached.
    ///
    /// After the present, the frame's *pixels* go to the page surface when this host has
    /// a window ([`Browser::paint`]): a present is the geometry and the page is the
    /// picture, and only the window can draw the second (ADR-044).
    fn collect(&mut self, handle: &str, events: &mut Vec<Outgoing>) -> Result<(), ErrorBody> {
        let index = self
            .views
            .iter()
            .position(|open| open.handle == handle)
            .ok_or_else(|| {
                ErrorBody::new(
                    ErrorKind::Malformed,
                    format!("the host has no view called {handle}"),
                )
            })?;
        self.pump_events(index);
        self.take_frames(index);
        events.extend(self.views[index].pending.drain(..));
        self.refresh_window();
        Ok(())
    }

    /// Take every event the ticker has queued for the core, oldest first.
    ///
    /// The serving loop calls this after [`Browser::tick`] and sends the events through
    /// its bounded, coalescing outbox.  That is what makes a page's load, title and URL
    /// changes reach the core while the core is waiting for one, instead of only in the
    /// answer to a request the core had to make first.  A download's report is queued
    /// here too: it is not about a view, but it is the same handoff and the same clock
    /// (M4-09).
    pub fn take_events(&mut self) -> Vec<Outgoing> {
        let mut events = Vec::new();
        for view in &mut self.views {
            events.extend(view.pending.drain(..));
        }
        events.extend(self.downloads.take());
        events
    }

    /// Queue one find report for the core, on the view's own bounded queue.
    ///
    /// It pushes the same [`Outgoing`] [`Browser::pump_events`] would push, and respects
    /// the same [`PENDING_EVENTS`] bound, because a count the host itself produced with a
    /// content script is a report like any other: it reaches the core through the one path
    /// that carries events, and not as something the core had to ask for again.
    fn queue_find(&mut self, index: usize, query: &str, matches: u32, active: u32) {
        let report = outgoing(&ViewEvent::FindChanged {
            view: self.views[index].id,
            query: query.to_owned(),
            matches,
            active,
            // The content script counts the whole page in one pass, so its first report
            // for a query is already the settled one.
            final_update: true,
        });
        let view = &mut self.views[index];
        if view.pending.len() == PENDING_EVENTS {
            view.pending.pop_front();
        }
        view.pending.push_back(report);
    }

    /// Drain the engine's events for the view at `index`, update the facts the window
    /// draws, and queue them for the serving loop.
    ///
    /// The frame ticker calls this as well as [`Browser::collect`], which is what keeps
    /// the mode line honest while the core is not asking anything: typing into a page
    /// changes its title, and a title that changed under the person's fingers is a
    /// window fact before it is a core event (ADR-045).  The event waits in the view for
    /// the next `collect` or [`Browser::take_events`], up to [`PENDING_EVENTS`] of them.
    ///
    /// Answers whether the window's facts changed.
    fn pump_events(&mut self, index: usize) -> bool {
        let mut pending = Vec::new();
        {
            let view = &mut self.views[index];
            view.engine.drain_events(&mut pending);
        }
        if pending.is_empty() {
            return false;
        }
        let mut finished = false;
        for event in &pending {
            // The window's facts are the engine's own: the same event that tells the core
            // the title also tells the mode line, so the two cannot disagree.
            let view = &mut self.views[index];
            match event {
                ViewEvent::LoadChanged { state, url, .. } => {
                    set_engine_url(view, url);
                    view.load = Some(*state);
                    finished = *state == LoadState::Finished;
                }
                ViewEvent::TitleChanged { title, .. } => view.title.clone_from(title),
                ViewEvent::UrlChanged { url, .. } => set_engine_url(view, url),
                // A crash is not a new fact about the page: the page is gone.  The
                // core answers with the crash page, and that document's own URL and
                // title arrive as ordinary reports; until then the window keeps the
                // last facts it had rather than inventing a failed load.
                ViewEvent::Crashed { .. } => {}
                // A new-tab request is not a fact about this page: the page that
                // asked stays where it is, and the request travels to the core,
                // which owns whether a tab appears and which tab is its parent.
                ViewEvent::NewTabRequest { .. } => {}
                // A permission request is not a fact the window draws either: the
                // page keeps waiting on its callback while the request travels to the
                // core, which owns the stored decision and the prompt (M6-01c).
                ViewEvent::PermissionRequest { .. } => {}
                // A find's count is not a fact the window draws: the mode line has
                // three facts (address, title, state) and none of them is a match
                // count, so the report travels to the core, which decides where a
                // count is shown (M2-04).
                ViewEvent::FindChanged { .. } => {}
            }
            let pending = &mut self.views[index].pending;
            if pending.len() == PENDING_EVENTS {
                pending.pop_front();
            }
            pending.push_back(outgoing(event));
        }
        if finished {
            self.apply_content(index, false);
        }
        true
    }

    /// Take every frame the view at `index` has and show it.
    ///
    /// The frames are all taken before any is shown: taking one is a borrow of the
    /// view's engine, and showing one is a borrow of the host, and the two cannot be
    /// held at once.  A headless session shows a frame by presenting it to the display
    /// backend; a windowed session's display is the window, and [`Browser::paint`] is
    /// how the frame reaches it (ADR-044).  Answers whether the view showed a frame,
    /// which is what tells [`Browser::tick`] that the window has something new to draw.
    fn take_frames(&mut self, index: usize) -> bool {
        let (id, rect) = (self.views[index].id, self.views[index].rect);
        let mut frames = Vec::new();
        {
            let view = &mut self.views[index];
            while let Ok(Some(frame)) = view.engine.take_frame(view.id) {
                frames.push(frame);
            }
        }
        let mut painted = false;
        for frame in frames {
            // A windowed session's display is the window, and the page surface is how a
            // frame gets there; the recording backend is the headless demo's stand-in
            // for a window, so there is nothing for it to present when there is one --
            // and a tick at the window's frame rate would grow its recording by sixty
            // frames a second for nobody to read.
            if self.pages.is_none() {
                let handle = &self.views[index].handle;
                match self.backend.present(frame, rect, self.scale, Damage::Full) {
                    Ok(presented) => announce(&format!(
                        "presented {} of {handle} at {}x{}",
                        presented.serial, presented.size.width, presented.size.height
                    )),
                    Err(error) => announce(&format!("{handle} could not present a frame: {error}")),
                }
            }
            self.paint(id, frame);
            painted = true;
        }
        painted
    }

    /// Pump every view's engine for frames and put the new page where the window reads
    /// it.
    ///
    /// The core drives everything else this host does: a request comes in, the browser
    /// answers it, and the loop waits for the next one.  A frame is not a request.  An
    /// off-screen engine paints on its own schedule -- the paint is a timer's work,
    /// delivered when the message loop is pumped over wall-clock time -- so a host that
    /// only asked for frames while answering a request would show the first page and
    /// then never another one, and a tight pump with no time between turns would show
    /// nothing at all.  The windowed loop ticks this at the window's frame rate, which
    /// is both when the engine may have a new page and the interval its timers need
    /// (ADR-044).
    ///
    /// Events are taken here as well as frames, because the window draws facts the engine
    /// reports (ADR-045): a title a page changed while it was typed into has to reach the
    /// mode line at once.  The event then waits in the view for the serving loop's
    /// [`Browser::take_events`], which is what sends it to the core; it is not lost by the
    /// tick, only taken earlier.
    pub fn tick(&mut self) {
        let mut changed = false;
        for index in 0..self.views.len() {
            self.advance_scroll(index);
            // The engine's facts and its pixels arrive on the same clock: a title a
            // page changed while it was being typed into has to reach the mode line
            // before the frame that shows the typing does (ADR-045).
            changed |= self.pump_events(index);
            changed |= self.take_frames(index);
            changed |= self.refresh_cursor(index);
        }
        // A download is the engine's, not a pane's, so it is drained once per tick and
        // not once per view: the page that started it may already be gone (M4-09).
        let reports = self.engine.take_downloads();
        if !reports.is_empty() {
            for report in reports {
                self.downloads.note(report);
            }
            changed = true;
        }
        if self.which_key_due.is_some_and(|due| Instant::now() >= due) {
            let prefix = self
                .router
                .as_ref()
                .and_then(Router::pending)
                .map(str::to_owned);
            self.which_key = prefix
                .as_deref()
                .and_then(|prefix| self.which_key_panel(prefix));
            self.which_key_due = None;
            changed = true;
        }
        if changed {
            self.refresh_window();
        }
    }

    /// Read the pointer shape the view's page asked for and note a change.
    ///
    /// It is read on the frame clock beside the frame, because the window draws the
    /// pointer over the page it shows and a hover can change the shape without a new
    /// pixel or event.  A view with no engine surface has no pointer to show.
    fn refresh_cursor(&mut self, index: usize) -> bool {
        if self.views[index].suspended {
            return false;
        }
        let open = &mut self.views[index];
        let cursor = open.engine.cursor(open.id);
        if cursor == open.cursor {
            return false;
        }
        open.cursor = cursor;
        true
    }

    /// Move one view by the next eased step of its pending scroll (ADR-087).
    ///
    /// One engine scroll call per frame at most, and none when nothing is pending.
    /// A view the engine no longer has lost the same race `input` accepts, and a
    /// suspended view has no surface to move; neither is a sentence for the log.
    fn advance_scroll(&mut self, index: usize) {
        if self.views[index].suspended {
            self.views[index].scroll.clear();
            return;
        }
        let Some((delta_x, delta_y)) = self.views[index].scroll.step() else {
            return;
        };
        let open = &mut self.views[index];
        if let Err(error) = open
            .engine
            .scroll(open.id, &ScrollEvent::changed(delta_x, delta_y))
            && !matches!(error, anansi_view::EngineError::NoView { .. })
        {
            announce(&format!("{}'s page could not scroll: {error}", open.handle));
        }
    }

    /// Put a frame's pixels where the window will read them, and tell the window which
    /// frame it can draw.
    ///
    /// The order is the handshake of ADR-044: the bytes are written first, then the state
    /// that names their serial, so a window that reads the file on a serial it has not
    /// drawn is never reading a half-written page.  A host with no window has nowhere to
    /// put them: the engine's copy is taken and dropped, because the whole point of the
    /// copy is the window it goes to.
    fn paint(&mut self, view: ViewId, frame: Frame) {
        let Some(bytes) = self.take_bitmap(view, frame.serial()) else {
            return;
        };
        let Some(pages) = self.pages.as_ref() else {
            return;
        };
        let page = PageFrame::new(frame.serial(), bytes.size());
        match pages.store(view.get(), page, bytes.bytes()) {
            Ok(()) => {
                if let Some(open) = self.views.iter_mut().find(|open| open.id == view) {
                    open.frame = Some(page);
                }
            }
            Err(error) => announce(&format!(
                "{view}'s frame could not be written for the window: {error}"
            )),
        }
    }

    /// The pixels of frame `serial`, when the engine this host drives keeps them.
    ///
    /// Both off-screen adapters -- Chromium and WebKit -- keep the frame's pixels beside
    /// its serial and hand them over here; the scripted double draws nothing and an
    /// absent engine has no view, which is why a windowed `maak demo` shows the frame's
    /// geometry and no page.  The adapter is asked through its own interface and not
    /// through `anansi_view::Engine`: a frame there is a size and a serial and no pixels
    /// (README.md, invariant 1; ADR-044).
    fn take_bitmap(&mut self, view: ViewId, serial: FrameSerial) -> Option<Bitmap> {
        match &mut self.engine {
            #[cfg(feature = "cef-runtime")]
            Engines::Chromium(engine) => engine.take_bitmap(view, serial),
            #[cfg(feature = "webkit-runtime")]
            Engines::WebKit(engine) => engine.take_bitmap(view, serial),
            #[cfg(feature = "servo-runtime")]
            Engines::Servo(engine) => engine.take_bitmap(view, serial),
            _ => {
                let _ = (view, serial);
                None
            }
        }
    }
}

impl Default for Browser {
    fn default() -> Self {
        Self::new()
    }
}

impl std::fmt::Debug for Browser {
    /// The engine, the number of views and the one this host would open next -- never
    /// the backend's internals, which a real backend's would make enormous.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("Browser")
            .field("engine", &self.engine)
            .field("views", &self.views)
            .field("next", &self.next)
            .finish_non_exhaustive()
    }
}

/// The protocol's message for one engine event (README.md, the IPC).
///
/// The mapping lives here and not in `anansi-view` because the view crate is the
/// engine contract and must not know the wire format; it is one `match` with no
/// wildcard arm, so a new event is a compile error until the host says how to send it.
fn outgoing(event: &ViewEvent) -> Outgoing {
    let (name, payload) = match event {
        ViewEvent::LoadChanged {
            view,
            state,
            url,
            error,
        } => {
            let mut payload = json!({
                "view": view_handle(*view),
                "state": state.name(),
                "url": url,
            });
            if let Some(reason) = error {
                payload["error"] = json!(reason);
            }
            (EventName::ViewLoadChanged, payload)
        }
        ViewEvent::TitleChanged { view, title } => (
            EventName::ViewTitleChanged,
            json!({ "view": view_handle(*view), "title": title }),
        ),
        ViewEvent::UrlChanged { view, url } => (
            EventName::ViewUrlChanged,
            json!({ "view": view_handle(*view), "url": url }),
        ),
        ViewEvent::Crashed { view, reason } => {
            let mut payload = json!({ "view": view_handle(*view) });
            if let Some(reason) = reason {
                payload["reason"] = json!(reason);
            }
            (EventName::ViewCrashed, payload)
        }
        ViewEvent::NewTabRequest {
            view,
            url,
            disposition,
        } => (
            EventName::ViewNewTabRequest,
            json!({
                "view": view_handle(*view),
                "url": url,
                "disposition": disposition.name(),
            }),
        ),
        ViewEvent::PermissionRequest { view, origin, kind } => (
            EventName::ViewPermissionRequest,
            json!({
                "view": view_handle(*view),
                "origin": origin,
                "kind": kind,
            }),
        ),
        ViewEvent::FindChanged {
            view,
            query,
            matches,
            active,
            final_update,
        } => (
            EventName::ViewFindChanged,
            json!({
                "view": view_handle(*view),
                "query": query,
                "matches": matches,
                "active": active,
                "final": final_update,
            }),
        ),
    };
    Outgoing::new(name, payload)
}

/// The handle the core knows a view by: the display layer numbers views with the same
/// number the host printed when it minted one, so the two spellings are one number.
fn view_handle(view: ViewId) -> String {
    format!("v{}", view.get())
}

/// An optional text field of `object`, or the refusal naming which method wanted it.
///
/// `navigate` is the one method with an optional field today: `display` is the
/// readable address for a page whose engine URL is not one, and a request that
/// leaves it out asks for the URL to be shown.
fn optional_text(object: &Value, field: &str, method: &str) -> Result<Option<String>, ErrorBody> {
    match object.get(field) {
        None => Ok(None),
        Some(Value::String(value)) if !value.is_empty() => Ok(Some(value.clone())),
        Some(_) => Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("{method} needs a {field} as text when it is present"),
        )
        .with_reason(field)),
    }
}

/// An optional load-state field of `object`, spelled as the protocol spells it.
///
/// This is the state to show with a readable address, not an engine report: the
/// core uses it when an internal document's own load state would describe the
/// document rather than the page the address names.
fn optional_load_state(
    object: &Value,
    field: &str,
    method: &str,
) -> Result<Option<LoadState>, ErrorBody> {
    let Some(state) = optional_text(object, field, method)? else {
        return Ok(None);
    };
    match state.as_str() {
        "started" => Ok(Some(LoadState::Started)),
        "finished" => Ok(Some(LoadState::Finished)),
        "failed" => Ok(Some(LoadState::Failed)),
        _ => Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("{method} needs {field} to be started, finished or failed, not {state}"),
        )
        .with_reason(field)),
    }
}

/// The a text field of `object`, or the refusal naming which method wanted it.
///
/// The schema validates a shipping peer's *envelope* and leaves each method's
/// parameters to the handler (the IPC), so this is where a missing field becomes a
/// sentence instead of a panic.
fn text(object: &Value, field: &str, method: &str) -> Result<String, ErrorBody> {
    object
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| {
            ErrorBody::new(
                ErrorKind::Malformed,
                format!("{method} needs a {field}, and this request has none"),
            )
            .with_reason(field)
        })
}

/// A numeric field of `object`, or the refusal naming which method wanted it.
///
/// JSON has one number type and this reader accepts both spellings a peer may use
/// for a whole factor (`2`) and a fractional one (`1.5`): an engine cares about
/// the number, not the JSON token.  The command checks the finite and positive
/// rule, so this reader only says that a number was there.
fn number(object: &Value, field: &str, method: &str) -> Result<f64, ErrorBody> {
    object.get(field).and_then(Value::as_f64).ok_or_else(|| {
        ErrorBody::new(
            ErrorKind::Malformed,
            format!("{method} needs a number for {field}, and this request has none"),
        )
        .with_reason(field)
    })
}

/// A text field of `object` whose empty value is a value, or the refusal naming the field.
///
/// It is [`text`]'s twin for the one field where an empty string is a command and not a
/// missing value: `view.command find` with an empty query *stops* a find, which is how a
/// cancelled search is told apart from one that found nothing (M2-04).  So unlike [`text`]
/// this helper accepts `""`, and only a request with no `query` at all -- or one whose
/// `query` is not a string -- is refused, by the field's own name.
fn find_query(object: &Value, method: &str) -> Result<String, ErrorBody> {
    match object.get("query") {
        Some(Value::String(query)) => Ok(query.clone()),
        Some(_) => Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("{method} needs query to be text, and this request has something else there"),
        )
        .with_reason("query")),
        None => Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("{method} needs a query, and this request has none; an empty query is a find that stops, but the field still has to be there"),
        )
        .with_reason("query")),
    }
}

/// An optional boolean field of `object`, or `default` when it is absent.
///
/// `find`'s three flags are the schema's optional booleans, and their defaults are a find
/// bar's own: `forward` is true (the next match), `matchCase` and `regex` are false.  A
/// field that is present and is not a boolean is refused instead of quietly taking the
/// default, because `"forward": "yes"` would otherwise be a request the host silently
/// answered differently (invariant 6).
fn optional_boolean(
    object: &Value,
    field: &str,
    method: &str,
    default: bool,
) -> Result<bool, ErrorBody> {
    match object.get(field) {
        None => Ok(default),
        Some(Value::Bool(value)) => Ok(*value),
        Some(_) => Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("{method} needs {field} to be true or false, and this request has something else there"),
        )
        .with_reason(field)),
    }
}

/// Refuse a command that accepts no arguments only when `arguments` is not the empty
/// object the schema spells as `{}`.
///
/// `detail` is the sentence's reason, so two commands that take nothing cannot drift
/// into two different ways of saying it.
fn no_arguments(command: &str, detail: &str, arguments: &Value) -> Result<(), ErrorBody> {
    if arguments
        .as_object()
        .is_some_and(|arguments| arguments.is_empty())
    {
        Ok(())
    } else {
        Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("{command} takes no arguments: {detail}"),
        )
        .with_reason("arguments"))
    }
}

/// The prompt key an engine key event names, or `None` when it is ordinary text
/// or a key the prompt does not use.  The prompt owns its own key grammar, so the
/// host maps the Emacs, CUA and Vi spellings of a movement to the same canonical
/// prompt key before the core sees them.
fn prompt_key(event: &KeyEvent) -> Option<&'static str> {
    if event.key.eq_ignore_ascii_case("enter") {
        return Some("RET");
    }
    let canonical = chord_of(event)?.canonical();
    match canonical.as_str() {
        "RET" => Some("RET"),
        "ESC" | "C-g" => Some("ESC"),
        "BS" => Some("BS"),
        "UP" | "C-p" => Some("UP"),
        "DOWN" | "C-n" => Some("DOWN"),
        "TAB" | "M-n" => Some("DOWN"),
        "S-TAB" | "M-p" => Some("UP"),
        "PGDN" | "C-v" => Some("PGDN"),
        "PGUP" | "M-v" => Some("PGUP"),
        "HOME" | "M-<" | "M-S-<" => Some("HOME"),
        "END" | "M->" | "M-S->" => Some("END"),
        "C-r" => Some("C-r"),
        "C-s" => Some("C-s"),
        _ => None,
    }
}

/// The routing grammar's chord for one page key event, or `None` when this crate does
/// not know the key's spelling.
///
/// The event's modifiers are the toolkit's, and the chord's are the grammar's: Control,
/// Meta and Shift are the three the core compiles, so Alt and the platform's Logo key
/// both become Meta and an unknown name is left to the page rather than guessed at.
fn chord_of(event: &KeyEvent) -> Option<Chord> {
    let key = match event.key.as_str() {
        "PageDown" | "pagedown" => Key::PgDn,
        "PageUp" | "pageup" => Key::PgUp,
        _ => Key::parse(&event.key).ok()?,
    };
    let mut chord = Chord::new(key);
    if event.modifiers.control {
        chord = chord.with_control();
    }
    if event.modifiers.alt || event.modifiers.logo {
        chord = chord.with_meta();
    }
    // A single character keys an already-shifted keyval (`H`, `!`, `<`), so the
    // Shift flag is not part of its chord; named keys keep it (`S-TAB`,
    // `S-LEFT`, `S-F3`).  See the window's `chord_of_key` for the same rule.
    if event.modifiers.shift && !matches!(key, Key::Char(_)) {
        chord = chord.with_shift();
    }
    Some(chord)
}

/// Whether a key press will be followed by a text event this host must swallow when it
/// consumes the press.  A character with no command modifier types text; a function key,
/// an arrow and a Control chord do not.
fn key_produces_text(event: &KeyEvent) -> bool {
    event.key.chars().count() == 1
        && !event.modifiers.control
        && !event.modifiers.alt
        && !event.modifiers.logo
}

/// A command's refusal, where a missing capability is reported as one, by name.
///
/// [`refused`] is for a call the engine answered badly; a command that asked for a
/// capability the engine does not claim is a gap a core can act on, so the error's kind is
/// `capability-missing` and its reason is the capability's own name (invariant 6).  Every
/// other engine failure keeps the sentence and the `malformed` kind it had.
/// The transcript line for an `evaluate`, without the script.
///
/// A script can carry anything a page is about to be given, and a password fill
/// puts the secret in a form; a transcript that printed it would put that secret
/// in the host's log.  The length is enough to tell two evaluates apart.
fn evaluate_announcement(handle: &str, script: &str) -> String {
    format!(
        "view.command {handle} evaluate ({} characters)",
        script.chars().count()
    )
}

fn refused_command(handle: &str, error: &anansi_view::EngineError) -> ErrorBody {
    match error {
        anansi_view::EngineError::Unsupported { capability, .. } => ErrorBody::new(
            ErrorKind::CapabilityMissing,
            format!("{handle} could not do what was asked: {error}"),
        )
        .with_reason(capability.name()),
        other => refused(handle, other),
    }
}

/// A canonical origin: an http or https scheme and an authority and nothing else.
///
/// The protocol's origin pattern is `^https?://[^/?#@\s]+$`, and this is its Rust
/// spelling: no path, query, fragment, user name or whitespace after the scheme.
fn canonical_origin(origin: &str) -> bool {
    let authority = origin
        .strip_prefix("https://")
        .or_else(|| origin.strip_prefix("http://"));
    authority.is_some_and(|authority| {
        !authority.is_empty()
            && !authority.chars().any(|character| {
                character.is_whitespace() || matches!(character, '/' | '?' | '#' | '@')
            })
    })
}

/// The origin a `view.command clear-storage` names.
///
/// The core sends one from its own URL canonicaliser, and the host checks it again
/// because a clear is destructive and must hit exactly the site the person saw: a
/// path, query, fragment or user name would make the sentence name a URL where the
/// engine expects an origin.
fn origin_argument(arguments: &Value) -> Result<String, ErrorBody> {
    let origin = text(arguments, "origin", "clear-storage")?;
    if !canonical_origin(&origin) {
        return Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!(
                "clear-storage needs a canonical origin -- http:// or https:// and a host, with no path, query, fragment or user name -- not {origin:?}"
            ),
        )
        .with_reason("origin"));
    }
    Ok(origin)
}

/// A canonical origin field of an event's payload, or the refusal naming the event.
fn event_origin(event: EventName, payload: &Value, field: &str) -> Result<String, ErrorBody> {
    let origin = event_text(event, payload, field)?;
    if !canonical_origin(&origin) {
        return Err(refusal(
            event,
            field,
            format!(
                "needs a canonical origin -- http:// or https:// and a host, with no path, query, fragment or user name -- not {origin:?}"
            ),
        ));
    }
    Ok(origin)
}

/// The proxy context a `view.command proxy` asks for.
///
/// `kind` is required and decides which fields matter: `direct` has no endpoint, and the
/// three proxy schemes need a host and a whole port.  The host is a bare name or address:
/// the port has its own field, and a value with a slash or whitespace in it would be a URL
/// the engine cannot put in its proxy setting.
fn proxy_config(arguments: &Value) -> Result<anansi_view::ProxyConfig, ErrorBody> {
    let kind = text(arguments, "kind", "proxy")?;
    if kind == "direct" {
        return Ok(anansi_view::ProxyConfig::direct());
    }
    if !matches!(kind.as_str(), "http" | "https" | "socks5") {
        return Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("proxy's kind is direct, http, https or socks5, not {kind:?}"),
        )
        .with_reason("kind"));
    }
    let host = text(arguments, "host", "proxy")?;
    if host
        .chars()
        .any(|character| character.is_whitespace() || character == '/' || character == ':')
    {
        return Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!(
                "proxy's host is a bare name or address, not {host:?}; its port has its own field"
            ),
        )
        .with_reason("host"));
    }
    let port = number(arguments, "port", "proxy")?;
    if !port.is_finite() || port.fract() != 0.0 || !(1.0..=65535.0).contains(&port) {
        return Err(ErrorBody::new(
            ErrorKind::Malformed,
            format!("proxy's port is a whole number from 1 to 65535, not {port}"),
        )
        .with_reason("port"));
    }
    let port = port as u16;
    Ok(match kind.as_str() {
        "http" => anansi_view::ProxyConfig::Http { host, port },
        "https" => anansi_view::ProxyConfig::Https { host, port },
        _ => anansi_view::ProxyConfig::Socks5 { host, port },
    })
}

/// The refusal an engine gave, as the protocol's error body.
fn refused(handle: &str, error: &anansi_view::EngineError) -> ErrorBody {
    ErrorBody::new(
        ErrorKind::Malformed,
        format!("{handle} could not do what was asked: {error}"),
    )
    .with_reason("view")
}

/// The refusal an event gets, with the event and the field it is about named.
///
/// An event has no id to answer, so its refusal is the reason the connection ends
/// (`serve_with_notifications`): the sentence has to be readable on its own, which is
/// why the event's own name is the first word of it and the field it is about is the
/// reason beside it.
fn refusal(event: EventName, field: &str, sentence: impl std::fmt::Display) -> ErrorBody {
    ErrorBody::new(ErrorKind::Malformed, format!("{event} {sentence}")).with_reason(field)
}

/// A text field of an event's payload, or the refusal naming which event wanted it.
///
/// It is [`text`]'s twin for the other direction of the protocol: an event is not a
/// request, so a message that said "this request has none" would name the wrong
/// envelope.
fn event_text(event: EventName, payload: &Value, field: &str) -> Result<String, ErrorBody> {
    payload
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| {
            refusal(
                event,
                field,
                format!("needs a {field}, and this event has none"),
            )
        })
}

/// An optional text field of an event's payload, or the refusal naming the event.
///
/// `view.show` names the buffer a pane shows when it has one; a pane with no
/// buffer leaves the field out, and a value present but empty or not text is
/// refused rather than stored as a content id nobody could match.
fn event_optional_text(
    event: EventName,
    payload: &Value,
    field: &str,
) -> Result<Option<String>, ErrorBody> {
    match payload.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(value)) if !value.is_empty() => Ok(Some(value.clone())),
        Some(other) => Err(refusal(
            event,
            field,
            format!("needs a {field} as non-empty text when it is present, not {other}"),
        )),
    }
}

/// The rectangle a `view.show` payload states, as the display layer's own type.
///
/// The schema's `viewRect` is `[x, y, width, height]` of integers with an origin of at
/// least zero and a size of at least one, and this is the same rule written as refusals
/// that name the field they are about: a peer that sent three numbers, a fractional
/// width or a zero height has to be able to read which of the four was wrong, instead of
/// being told that "the rect is invalid".
fn rectangle(event: EventName, payload: &Value) -> Result<Rect, ErrorBody> {
    let components = payload
        .get("rect")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            refusal(
                event,
                "rect",
                "needs a rect of four integers [x, y, width, height], and this event has none",
            )
        })?;
    if components.len() != 4 {
        return Err(refusal(
            event,
            "rect",
            format!(
                "needs a rect of exactly four integers [x, y, width, height], and this one has {}",
                components.len()
            ),
        ));
    }
    let x: i32 = component(event, "x", &components[0], 0)?;
    let y: i32 = component(event, "y", &components[1], 0)?;
    let width: u32 = component(event, "width", &components[2], 1)?;
    let height: u32 = component(event, "height", &components[3], 1)?;
    Ok(Rect::new(x, y, Size::new(width, height)))
}

/// One number of a `view.show` rectangle, as the display layer stores it.
///
/// The minimum is the schema's per-component one -- zero for an origin, one for a size,
/// because a collapsed pane is a layout bug rather than a zero-sized surface an engine
/// has to survive -- and the conversion is checked rather than truncated, so a number no
/// display coordinate could hold is refused by name.
fn component<T>(event: EventName, field: &str, value: &Value, minimum: u64) -> Result<T, ErrorBody>
where
    T: TryFrom<u64>,
{
    let number = value
        .as_u64()
        .filter(|number| *number >= minimum)
        .ok_or_else(|| {
            refusal(
                event,
                field,
                format!(
                    "needs a rect whose {field} is an integer of at least {minimum}, and this one is {value}"
                ),
            )
        })?;
    T::try_from(number).map_err(|_| {
        refusal(
            event,
            field,
            format!("has a rect whose {field} is {number}, which is more than a display coordinate holds"),
        )
    })
}

/// Print one observation line, flushed before it is relied on.
///
/// The flush is explicit because the caller is a pipe as often as a terminal -- the
/// launcher inherits this stdout, and the demo's transcript is read from it -- and a
/// line waiting in a buffer when a child is killed is a line nobody observes.
pub(crate) fn announce(message: &str) {
    println!("{NAME}: {message}");
    let _ = io::stdout().flush();
}

/// The text a content rule injects: its own, or the file its `url` names.
fn content_text(rule: &ContentRule) -> Option<String> {
    if let Some(text) = rule.text() {
        return Some(text.to_owned());
    }
    let url = rule.url()?;
    match fs::read_to_string(url) {
        Ok(text) => Some(text),
        Err(error) => {
            eprintln!(
                "anansi-host: the {} mode's content file {url} cannot be read: {error}",
                rule.mode()
            );
            None
        }
    }
}

/// The script that removes every content sheet a previous bundle installed.
///
/// The registry is on the page: a sheet is kept by its id, and cleanup drops every
/// registered sheet from `document.adoptedStyleSheets`.  A `<style>` element from an
/// older host is removed too, so an upgrade does not leave a stale sheet behind.
pub const CONTENT_CLEANUP: &str = "(function(){const key='__anansiContentSheets';\
     const sheets=window[key]||{};\
     const drop=Object.keys(sheets).map(function(k){return sheets[k];});\
     document.adoptedStyleSheets=document.adoptedStyleSheets.filter(\
       function(s){return drop.indexOf(s)<0;});\
     for(const s of document.querySelectorAll('style[data-anansi-content]'))s.remove();\
     window[key]={};return 'ok';})()";

/// The longest link or selection the context menu carries.
///
/// The protocol's fields have the same bound.  A page can select a whole article,
/// and an event that carried it would be a line the host has to buffer; the menu
/// can still search a useful prefix and the page keeps the full selection.
pub const CONTEXT_TARGET_LIMIT: usize = 8192;

/// How long a secondary press waits for the page's target answer.
///
/// The menu is on the input path, so a page whose main thread is busy gives up its
/// target rows after half a second and still opens; the engine's ordinary deadline
/// is for callers that can wait.
const CONTEXT_TARGET_PATIENCE: Duration = Duration::from_millis(500);

/// What a real page has under a secondary click.
///
/// Both fields are optional because a click is usually on neither a link nor a
/// selection.  The host reads them from the page at the click's point; the core
/// decides which menu rows they become.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ContextTarget {
    /// The absolute address of the nearest link under the point.
    pub link: Option<String>,
    /// The page's selected text, when it has one.
    pub selection: Option<String>,
}

/// The script that reads the link and selection at `position`.
///
/// The result is one JSON string, because [`Engine::evaluate`](anansi_view::Engine)
/// answers text and a JSON string is the one shape that can carry two optional
/// fields without a second parse on the page.  `elementFromPoint` uses the same
/// logical coordinates the pointer event carried.  The script changes nothing.
#[must_use]
pub fn context_target_script(position: Point) -> String {
    format!(
        "(function () {{\n\
         const element = document.elementFromPoint({x}, {y});\n\
         const link = element && typeof element.closest === 'function'\n\
           ? element.closest('a[href]') : null;\n\
         const selection = window.getSelection ? String(window.getSelection()) : '';\n\
         return JSON.stringify({{\n\
           link: link ? (link.href || link.getAttribute('href')) : null,\n\
           selection: selection\n\
         }});\n\
         }})()",
        x = position.x,
        y = position.y
    )
}

/// Read the answer [`context_target_script`] produced.
///
/// `None` is a page that did not answer JSON, or answered a shape this host does
/// not know; an empty or whitespace-only link or selection is no target.  A text
/// longer than [`CONTEXT_TARGET_LIMIT`] is cut to that many characters, which is
/// the protocol's bound and not an error: a person can select far more than a menu
/// should carry.
#[must_use]
pub fn parse_context_target(answer: &str) -> Option<ContextTarget> {
    let value: Value = serde_json::from_str(answer).ok()?;
    if !value.is_object() {
        return None;
    }
    Some(ContextTarget {
        link: context_target_text(value.get("link")),
        selection: context_target_text(value.get("selection")),
    })
}

/// One optional string from the page's answer, trimmed and bounded.
fn context_target_text(value: Option<&Value>) -> Option<String> {
    let text = value?.as_str()?.trim();
    if text.is_empty() {
        return None;
    }
    Some(text.chars().take(CONTEXT_TARGET_LIMIT).collect())
}

/// One content rule as the JavaScript that applies it.
///
/// A sheet is a constructable `CSSStyleSheet` added to `document.adoptedStyleSheets`,
/// not a `style` element: a strict `style-src` policy blocks an inserted element and
/// would silently disable every mode, while an adopted sheet is allowed.  A script is
/// wrapped in a function because the engine's `evaluate` takes one expression, so its
/// statements are valid.  Both run after the document has finished (M6-05).
pub fn content_script(rule: &ContentRule, position: usize, text: &str) -> String {
    let guard = content_guard(rule);
    match rule.kind() {
        ContentKind::Css => {
            let id = json!(format!("anansi-content-{}-{position}", rule.mode())).to_string();
            let text = json!(text).to_string();
            format!(
                "(function(){{{guard}const id={id};const css={text};\
                 const key='__anansiContentSheets';\
                 const sheets=window[key]||(window[key]={{}});\
                 let sheet=sheets[id];\
                 if(!sheet){{sheet=new CSSStyleSheet();sheets[id]=sheet;}}\
                 sheet.replaceSync(css);\
                 if(!document.adoptedStyleSheets.includes(sheet)){{\
                   document.adoptedStyleSheets=[...document.adoptedStyleSheets,sheet];\
                 }}return 'ok';}})()"
            )
        }
        ContentKind::Script => format!("(function(){{{guard}{text}\n}})()"),
    }
}

/// The page-host guard a scoped content rule runs before its sheet or script.
///
/// A site matches the page when the hostname is the site or a subdomain of it;
/// an excluded site always wins.  `sites` empty means every page, and
/// `exclude-sites` empty removes nothing.  The guard is empty for a generic rule,
/// so an unscoped rule's script is the script it always was.
fn content_guard(rule: &ContentRule) -> String {
    if rule.sites().is_empty() && rule.exclude_sites().is_empty() {
        return String::new();
    }
    let normalize = |domains: &[String]| -> Vec<String> {
        domains
            .iter()
            .map(|domain| domain.trim().to_ascii_lowercase())
            .collect()
    };
    let sites = json!(normalize(rule.sites())).to_string();
    let excludes = json!(normalize(rule.exclude_sites())).to_string();
    format!(
        "const host=location.hostname.toLowerCase();\
         const matchSite=function(domain){{return host===domain||host.endsWith('.'+domain);}};\
         const sites={sites};const excludes={excludes};\
         if((sites.length&&!sites.some(matchSite))||excludes.some(matchSite)){{\
           return 'skipped';\
         }}\n"
    )
}

#[cfg(test)]
mod tests {
    //! M1-01's host clauses, proved against the display backend and the engine the

    //! host really attached.
    //!
    //! Two views, two rectangles and two focus answers: the point of the task is that a
    //! split is two views in one window and that neither is the whole window any more.
    //! The engine is named rather than read from the environment, because a test that
    //! depended on `ANANSI_ENGINE` would pass or fail depending on who ran it.

    use serde_json::json;

    #[test]
    fn an_evaluate_announcement_never_prints_the_script() {
        let script = "set(user,'alice');set(pass,'s3cret');";
        let line = super::evaluate_announcement("v7", script);
        assert!(line.contains("v7"));
        assert!(line.contains("evaluate"));
        assert!(!line.contains("s3cret"), "the transcript leaked the script");
        assert!(!line.contains("alice"));
        assert!(line.ends_with("characters)"));
    }

    use anansi_chrome::{PageEvent, PageInput, TabAction, TabPlacement};
    use anansi_engine_mock::{Input, MockEngine, Received, Script};
    use anansi_ipc::{ErrorKind, EventName};
    use anansi_view::{
        ImeEvent, KeyEvent, LoadState, Modifiers, Point, PointerButton, PointerEvent, Rect,
        ScrollEvent, Size, TabDisposition, ViewId, WheelEvent,
    };

    use super::{
        Browser, CONTEXT_TARGET_LIMIT, ENGINE_NAMES, Engines, MODE_LINE_SPANS_MAX, chord_of,
        content_script, context_target_script, parse_context_target, set_engine_url, window_rect,
    };

    /// The double this host drives, as a handle a test can read beside the browser.
    fn double() -> MockEngine {
        MockEngine::new(Script::new().answering_any_url())
    }

    /// A host driving the scripted double, with no view open.
    fn mock() -> Browser {
        Browser::with_sink(Engines::Mock(double()), None, None)
    }

    #[test]
    fn a_policy_bundle_installs_its_intercept_rules() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        let mut bundle: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        bundle["intercept"] = json!([{
            "action": "block",
            "pattern": "ads.example.com",
            "mode": "blocklist"
        }]);
        assert_eq!(
            browser.set_policy(&bundle).expect("the bundle decodes"),
            json!({}),
            "policy.set answers an empty object"
        );
        assert_eq!(browser.intercept.len(), 1, "one rule is stored");
        assert_eq!(browser.intercept[0].action().name(), "block");
        assert_eq!(browser.intercept[0].pattern(), "ads.example.com");
        assert_eq!(
            engine.intercept_rules().len(),
            1,
            "the decoded rule reaches the engine"
        );
        assert_eq!(engine.intercept_rules()[0].pattern(), "ads.example.com");
        browser
            .create_from(&json!({ "engine": "mock" }))
            .expect("a view created after the bundle accepts the stored rules");
        let refused = browser
            .set_policy(&json!({ "version": 1 }))
            .expect_err("a bundle without its sections is refused");
        assert_eq!(refused.kind, ErrorKind::Malformed);
        assert_eq!(refused.reason.as_deref(), Some("policy"));
        assert_eq!(
            browser.intercept.len(),
            1,
            "a refused bundle leaves the installed rules in force"
        );
    }

    #[test]
    fn the_downloads_section_is_the_rule_the_download_table_applies() {
        let mut browser = mock();
        let mut bundle: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        bundle["downloads"] = json!({ "unsafe-extensions": ["runme"] });
        browser
            .set_policy(&bundle)
            .expect("a downloads section is a bundle this host reads");
        assert_eq!(
            browser.downloads().unsafe_extensions(),
            ["runme".to_owned()],
            "the core's list is the table's list (ADR-095)"
        );
        assert!(
            browser.downloads().never_opens("installer.runme"),
            "and a finished download is judged by it"
        );
        assert!(
            !browser.downloads().never_opens("setup.exe"),
            "the host's own default list is replaced, not appended to"
        );
        let mut empty = bundle.clone();
        empty["downloads"] = json!({ "unsafe-extensions": [] });
        let refused = browser
            .set_policy(&empty)
            .expect_err("a bundle that turns the rule off is refused");
        assert_eq!(refused.reason.as_deref(), Some("policy"));
        assert_eq!(
            browser.downloads().unsafe_extensions(),
            ["runme".to_owned()],
            "and a refused bundle leaves the installed list in force"
        );
    }

    #[test]
    fn an_allow_rule_and_its_matchers_reach_the_engine() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        let mut bundle: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        bundle["intercept"] = json!([
            {
                "mode": "adblock",
                "action": "block",
                "pattern": "example.com",
                "path": "/ads/",
                "domains": ["example.com", "news.example.com"],
                "exclude-domains": ["skip.example.com"],
                "party": "third-party",
                "types": ["script", "image"]
            },
            {
                "mode": "adblock",
                "action": "allow",
                "pattern": "example.com",
                "path": "/ok",
                "types": ["script"]
            }
        ]);
        browser
            .set_policy(&bundle)
            .expect("an allow rule and matchers are a bundle this host reads");
        assert_eq!(browser.intercept.len(), 2);
        let rules = engine.intercept_rules();
        assert_eq!(rules.len(), 2, "both rules reach the engine");
        assert_eq!(rules[0].action(), anansi_view::RequestAction::Block);
        assert_eq!(rules[0].path(), Some("/ads/"));
        assert_eq!(
            rules[0].domains(),
            ["example.com".to_owned(), "news.example.com".to_owned()]
        );
        assert_eq!(rules[0].exclude_domains(), ["skip.example.com".to_owned()]);
        assert_eq!(
            rules[0].party().map(|party| party.name()),
            Some("third-party")
        );
        assert_eq!(
            rules[0]
                .types()
                .iter()
                .map(|kind| kind.name())
                .collect::<Vec<_>>(),
            ["script", "image"]
        );
        assert_eq!(rules[1].action(), anansi_view::RequestAction::Allow);
        assert_eq!(rules[1].path(), Some("/ok"));
        assert_eq!(rules[1].to(), None);
    }

    #[test]
    fn a_scoped_content_rule_guards_its_hostname_and_a_generic_one_does_not() {
        let mut value: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        value["content"] = json!([
            {
                "mode": "adblock",
                "kind": "css",
                "text": ".scoped { display: none !important; }",
                "sites": ["Example.COM"],
                "exclude-sites": ["Skip.Example.com"]
            },
            {
                "mode": "adblock",
                "kind": "css",
                "text": ".generic { display: none !important; }"
            }
        ]);
        let bundle = crate::policy::Bundle::decode(&value.to_string())
            .expect("scoped and generic sheets decode");
        let scoped = content_script(
            &bundle.content()[0],
            0,
            ".scoped { display: none !important; }",
        );
        assert!(scoped.contains("location.hostname"), "{scoped}");
        assert!(!scoped.contains("\"sites\":[]"));
        assert!(scoped.contains("const sites=[\"example.com\"]"), "{scoped}");
        assert!(
            scoped.contains("const excludes=[\"skip.example.com\"]"),
            "{scoped}"
        );
        assert!(scoped.contains("matchSite"), "{scoped}");
        assert!(!scoped.contains("Example.COM"), "{scoped}");
        let generic = content_script(
            &bundle.content()[1],
            0,
            ".generic { display: none !important; }",
        );
        assert!(!generic.contains("location.hostname"), "{generic}");
        assert!(!generic.contains("matchSite"), "{generic}");
    }

    #[test]
    fn a_headers_rule_reaches_the_engine_with_its_pairs() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        let mut bundle: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        bundle["intercept"] = json!([{
            "action": "headers",
            "pattern": "example.com",
            "mode": "nosniff",
            "headers": { "X-Content-Type-Options": "nosniff" }
        }]);
        browser
            .set_policy(&bundle)
            .expect("a headers rule is a bundle this host reads");
        let rules = engine.intercept_rules();
        assert_eq!(rules.len(), 1, "the headers rule reaches the engine");
        assert_eq!(rules[0].action(), anansi_view::RequestAction::Headers);
        assert_eq!(rules[0].pattern(), "example.com");
        assert_eq!(
            rules[0].headers(),
            [("X-Content-Type-Options".to_owned(), "nosniff".to_owned())],
            "the pairs reach the engine with their values"
        );
        assert_eq!(rules[0].to(), None, "a headers rule redirects nothing");
    }

    #[test]
    fn a_policy_bundle_injects_its_content_rules() {
        let engine = MockEngine::new(Script::new().answering_any_url().answering_any_script());
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser
            .create_from(&json!({ "engine": "mock" }))
            .expect("a view is open before the bundle arrives");
        let mut bundle: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        bundle["content"] = json!([
            {
                "kind": "css",
                "mode": "dark",
                "text": "body { background: #101010; }"
            },
            {
                "kind": "script",
                "mode": "reader",
                "text": "document.body.dataset.anansiReader = 'on';"
            }
        ]);
        browser
            .set_policy(&bundle)
            .expect("the bundle with content decodes");
        assert_eq!(browser.content.len(), 2, "both rules are kept");
        let scripts: Vec<String> = engine
            .record()
            .entries()
            .iter()
            .filter_map(|entry| match entry {
                Received::Evaluated { script, .. } => Some(script.clone()),
                _ => None,
            })
            .collect();
        assert!(
            scripts
                .iter()
                .any(|script| script.contains("background: #101010")),
            "the sheet reaches the page: {scripts:?}"
        );
        assert!(
            scripts
                .iter()
                .any(|script| script.contains("anansiReader = 'on'")),
            "the script reaches the page: {scripts:?}"
        );
        assert!(
            scripts
                .iter()
                .any(|script| script.contains("data-anansi-content")),
            "a new bundle clears the sheets the old one installed"
        );
    }

    #[test]
    fn a_document_start_content_rule_is_refused_by_name() {
        let engine = MockEngine::with_capabilities(
            Script::new().answering_any_url(),
            anansi_engine_mock::without(anansi_view::EngineCapability::Preload),
        );
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let mut bundle: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        bundle["content"] = json!([{
            "kind": "script",
            "mode": "early",
            "when": "document-start",
            "text": "window.early = true;"
        }]);
        let refused = browser.set_policy(&bundle).expect_err(
            "an engine without the capability cannot inject before the document starts",
        );
        assert_eq!(refused.kind, ErrorKind::CapabilityMissing);
        assert_eq!(refused.reason.as_deref(), Some("content"));
        assert!(refused.message.contains("document-end"), "{refused:?}");
    }

    #[test]
    fn a_document_start_content_rule_is_installed_as_preload_scripts() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        let mut bundle: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/fixtures/policy.json"))
                .expect("the fixture is the bundle --dump-policy prints");
        bundle["content"] = json!([{
            "kind": "script",
            "mode": "early",
            "when": "document-start",
            "text": "window.early = true;"
        }]);
        browser
            .set_policy(&bundle)
            .expect("an engine with the capability accepts a document-start rule");
        browser.create().expect("a view can be created");
        let record = engine.record();
        let scripts: Vec<String> = record
            .entries()
            .iter()
            .filter_map(|entry| match entry {
                Received::PreloadScripts { scripts, .. } => Some(scripts.join("\n")),
                _ => None,
            })
            .collect();
        assert!(
            scripts
                .iter()
                .any(|script| script.contains("window.early = true;")),
            "the document-start script reached the engine: {scripts:?}"
        );
        let evaluated = record
            .entries()
            .iter()
            .filter_map(|entry| match entry {
                Received::Evaluated { script, .. } => Some(script.clone()),
                _ => None,
            })
            .collect::<Vec<_>>();
        assert!(
            !evaluated
                .iter()
                .any(|script| script.contains("window.early = true;")),
            "a document-start rule is not re-run after the load: {evaluated:?}"
        );

        bundle["content"] = json!([]);
        browser
            .set_policy(&bundle)
            .expect("a bundle with no content is accepted");
        let last = engine
            .record()
            .entries()
            .iter()
            .rev()
            .find_map(|entry| match entry {
                Received::PreloadScripts { scripts, .. } => Some(scripts.clone()),
                _ => None,
            });
        assert_eq!(
            last,
            Some(Vec::new()),
            "dropping the rule clears the view's preload set"
        );
    }

    #[test]
    fn every_engine_name_the_host_announces_is_in_the_schema() {
        // The schema is the protocol, the const is what the host is willing to put
        // in hello-ack, and a name in one but not the other would make the handshake
        // a message the core has to reject.
        let schema: serde_json::Value =
            serde_json::from_str(include_str!("../../../../protocol/schema.json"))
                .expect("the schema is valid JSON");
        let declared: Vec<&str> = schema["$defs"]["engine"]["enum"]
            .as_array()
            .expect("$defs.engine is a closed enum")
            .iter()
            .map(|value| value.as_str().expect("an engine name is a string"))
            .collect();
        assert_eq!(declared, ENGINE_NAMES);
    }

    #[test]
    fn view_create_refuses_an_engine_this_host_does_not_drive() {
        // The core asks for an engine by name in every view.create.  A host that
        // quietly attached its own adapter would make the buffer name an engine that
        // is not rendering it, so the mismatch is a capability this host lacks and
        // the sentence names both sides of it.
        let mut browser = mock();
        // The browser owns the method's shape too: a request that names no engine is
        // malformed before any adapter is considered.
        let malformed = browser
            .create_from(&json!({ "buffer": "b1" }))
            .expect_err("view.create requires an engine");
        assert_eq!(malformed.kind, ErrorKind::Malformed);
        assert_eq!(malformed.reason.as_deref(), Some("engine"));
        let unknown = browser
            .create_from(&json!({ "buffer": "b1", "engine": "foo" }))
            .expect_err("foo is not an engine name in the protocol");
        assert_eq!(unknown.kind, ErrorKind::Malformed);
        assert_eq!(unknown.reason.as_deref(), Some("engine"));
        let refusal = browser
            .create_for(Some("chromium"))
            .expect_err("the mock host cannot attach a chromium view");
        assert_eq!(refusal.kind, ErrorKind::CapabilityMissing);
        assert_eq!(refusal.reason.as_deref(), Some("chromium"));
        assert!(
            refusal.message.contains("mock") && refusal.message.contains("chromium"),
            "the sentence must name both engines, got {:?}",
            refusal.message
        );
        assert_eq!(browser.view_rect("v1"), None, "a refusal creates no view");

        // The engine the host does drive is accepted, with the name it announced.
        assert_eq!(
            browser
                .create_for(Some("mock"))
                .expect("the mock host can attach a mock view"),
            json!({ "view": "v1" })
        );

        // An absent engine still says why it is absent when the core asks for it by
        // name; that reason is the one M0's `--engines` prints.
        let mut absent = Browser::with_sink(
            Engines::Absent {
                name: "chromium".to_owned(),
                reason: "this build has no CEF".to_owned(),
            },
            None,
            None,
        );
        let refusal = absent
            .create_for(Some("chromium"))
            .expect_err("there is no engine to attach");
        assert_eq!(refusal.kind, ErrorKind::CapabilityMissing);
        assert_eq!(refusal.reason.as_deref(), Some("create-view"));
        assert!(
            refusal.message.contains("no CEF"),
            "the absent engine's reason must reach the core, got {:?}",
            refusal.message
        );
        // A different name on an absent host is still an absence, not a mismatch:
        // the host has no adapter to prefer, and saying it "drives" one would be a
        // sentence about an engine that is not there.
        let refusal = absent
            .create_for(Some("mock"))
            .expect_err("an absent host cannot attach another engine either");
        assert_eq!(refusal.reason.as_deref(), Some("create-view"));
        assert!(
            refusal.message.contains("no CEF"),
            "absence is reported before a mismatch, got {:?}",
            refusal.message
        );
    }

    /// The rectangle the named view's *attachment* is at, which is what the presented
    /// engine was told: the backend writes this only after the engine accepted the
    /// rectangle, so a disagreeing engine would have failed the call instead.
    fn attached(browser: &Browser, number: u64) -> Rect {
        browser
            .backend
            .views()
            .get(ViewId::new(number))
            .expect("this host created the view, so the backend must hold it")
            .rect()
    }

    /// The two views M1-01 splits a window into: one above the other, or side by side.
    fn two_views(browser: &mut Browser) {
        assert_eq!(
            browser.create().expect("the double can attach a view"),
            json!({ "view": "v1" })
        );
        assert_eq!(
            browser.create().expect("the double can attach a view"),
            json!({ "view": "v2" })
        );
        assert_eq!(browser.view_count(), 2, "two views are open");
    }

    #[test]
    fn the_window_is_told_what_the_host_knows_after_every_change() {
        // A window is a sink: every change the host makes arrives as one state, and the
        // last state is what a person would be looking at.  The sink here is a recording
        // one, which is why this needs no display.
        use std::cell::RefCell;
        use std::rc::Rc;

        use anansi_chrome::Pane;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );

        // A host with nothing open still tells its window so: the echo area says there
        // is no page, and there is no pane to draw.
        let first = states
            .borrow()
            .last()
            .cloned()
            .expect("a window is told the empty state when it opens");
        assert_eq!(first.chrome().echo().text(), "no page yet");
        assert!(first.panes().is_empty(), "there is no view to place yet");

        // One view, placed and focused, on a page that loaded: the pane is the core's
        // rectangle, the mode line is the engine's three facts, and the echo is empty.
        assert_eq!(
            browser.create().expect("the double attaches a view"),
            json!({ "view": "v1" })
        );
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 800, 600] }),
            )
            .expect("a well-formed view.show is applied");
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": true }),
            )
            .expect("a well-formed view.focus is applied");
        let mut events = Vec::new();
        browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "navigate",
                    "arguments": { "url": "https://example.org/" }
                }),
                &mut events,
            )
            .expect("the double can navigate");
        // The load's events arrive on the frame clock now, not in the command's answer.
        browser.tick();
        let _ = browser.take_events();

        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the navigation sent a state");
        assert_eq!(
            last.panes(),
            &[Pane::new(
                ViewId::new(1),
                Rect::new(0, 0, Size::new(800, 600)),
                true
            )],
            "the pane is the rectangle and focus the core stated"
        );
        let mode_line: Vec<&str> = last
            .chrome()
            .mode_line_spans()
            .iter()
            .map(|span| span.text())
            .collect();
        assert_eq!(
            mode_line,
            vec!["finished", "https://example.org/", "https://example.org/"],
            "the mode line is the engine's load state, title and URL"
        );
        assert!(
            last.chrome().echo().is_empty(),
            "a page that exists needs no explanation in the echo area"
        );
    }

    #[test]
    fn the_core_s_echo_rows_are_drawn_below_the_page() {
        // The echo area is core state (M3-06): `list-faces` and `describe-face`
        // write rows there, and the window draws the rows it is sent instead of
        // deciding what to say.  The sink is a recording one, so this needs no
        // display.
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );

        browser
            .apply_event(
                EventName::ChromeRows,
                &json!({
                    "event": "chrome.rows",
                    "rows": [
                        "mode-line-url -- The address the mode line shows.",
                        "echo-area -- The echo area: what the last command said."
                    ]
                }),
            )
            .expect("a well-formed chrome.rows is applied");
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the rows sent a state to the window");
        assert_eq!(
            last.chrome().echo().text(),
            "mode-line-url -- The address the mode line shows.\necho-area -- The echo area: what the last command said.",
            "the echo is the core's rows, in the order the core wrote them"
        );
        assert_eq!(
            last.chrome().echo().kind(),
            anansi_chrome::EchoKind::Message,
            "a core report is an ordinary message, not an error"
        );

        // A row a person cannot see is a row the core and the host disagree
        // about, so the host refuses it by name rather than drawing a blank line.
        let refusal = browser
            .apply_event(
                EventName::ChromeRows,
                &json!({ "event": "chrome.rows", "rows": ["a row", ""] }),
            )
            .expect_err("an empty row is refused");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(
            refusal.message.contains("non-empty"),
            "the refusal names the rule, got {:?}",
            refusal.message
        );

        // An empty list is the core clearing its echo; with no page yet the
        // window falls back to what it knows, exactly as before chrome.rows.
        browser
            .apply_event(
                EventName::ChromeRows,
                &json!({ "event": "chrome.rows", "rows": [] }),
            )
            .expect("an empty row list is applied");
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("clearing the echo sent a state");
        assert_eq!(
            last.chrome().echo().text(),
            "no page yet",
            "an empty core echo leaves the host's own sentence when there is no page"
        );
    }

    #[test]
    fn the_core_s_mode_line_is_what_the_window_draws() {
        // ADR-051: the mode line is the core's.  The window draws the spans it is
        // sent -- which facts a mode line carries, in which order, and what the
        // buffer is called are the core's decisions -- so a host that composed one
        // of its own from the engine's events would be a second writer.
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        browser
            .apply_event(
                EventName::ChromeModeLine,
                &json!({
                    "event": "chrome.mode-line",
                    "spans": [
                        { "role": "mode", "text": "b2" },
                        { "role": "mode", "text": "reader" },
                        { "role": "load", "text": "finished" },
                        { "role": "title", "text": "Example Domain" },
                        { "role": "url", "text": "https://example.org/" }
                    ]
                }),
            )
            .expect("a well-formed chrome.mode-line is applied");
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the row sent a state to the window");
        let spans: Vec<(String, String)> = last
            .chrome()
            .mode_line_spans()
            .iter()
            .map(|span| (span.role().name().to_owned(), span.text().to_owned()))
            .collect();
        assert_eq!(
            spans,
            vec![
                ("mode".to_owned(), "b2".to_owned()),
                ("mode".to_owned(), "reader".to_owned()),
                ("load".to_owned(), "finished".to_owned()),
                ("title".to_owned(), "Example Domain".to_owned()),
                ("url".to_owned(), "https://example.org/".to_owned()),
            ],
            "the row is the core's own, span for span and in its order"
        );

        // The zoom and find spans are the core's too: a zoomed page says its
        // factor and an open search says which match over how many, and the host
        // draws both without deciding them.
        browser
            .apply_event(
                EventName::ChromeModeLine,
                &json!({
                    "event": "chrome.mode-line",
                    "spans": [
                        { "role": "mode", "text": "b2" },
                        { "role": "load", "text": "finished" },
                        { "role": "title", "text": "Example Domain" },
                        { "role": "url", "text": "https://example.org/" },
                        { "role": "zoom", "text": "1.5x" },
                        { "role": "find", "text": "3/17" }
                    ]
                }),
            )
            .expect("a row with zoom and find is applied");
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the row sent a state to the window");
        let spans: Vec<(String, String)> = last
            .chrome()
            .mode_line_spans()
            .iter()
            .map(|span| (span.role().name().to_owned(), span.text().to_owned()))
            .collect();
        assert_eq!(
            spans,
            vec![
                ("mode".to_owned(), "b2".to_owned()),
                ("load".to_owned(), "finished".to_owned()),
                ("title".to_owned(), "Example Domain".to_owned()),
                ("url".to_owned(), "https://example.org/".to_owned()),
                ("zoom".to_owned(), "1.5x".to_owned()),
                ("find".to_owned(), "3/17".to_owned()),
            ],
            "a zoomed, searching buffer's row reaches the window span for span"
        );

        // A row the schema does not allow is refused by name rather than drawn.
        let too_many: Vec<serde_json::Value> = (0..=MODE_LINE_SPANS_MAX)
            .map(|index| json!({ "role": "mode", "text": format!("m{index}") }))
            .collect();
        let refusal = browser
            .apply_event(
                EventName::ChromeModeLine,
                &json!({ "event": "chrome.mode-line", "spans": too_many }),
            )
            .expect_err("a row past the schema's bound is refused");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(
            refusal.message.contains("at most"),
            "the refusal names the bound, got {:?}",
            refusal.message
        );

        // An empty row is a window with no buffer to describe, not an error.
        browser
            .apply_event(
                EventName::ChromeModeLine,
                &json!({ "event": "chrome.mode-line", "spans": [] }),
            )
            .expect("an empty row is applied");
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the empty row sent a state");
        assert!(
            last.chrome().mode_line_spans().is_empty(),
            "and it clears the line the window was drawing"
        );
    }

    #[test]
    fn the_window_s_title_is_the_cores_text_beside_the_spans() {
        // ADR-095: what a window is called is the core's text, exactly as which
        // facts its mode line carries is.  The title rides on `chrome.mode-line`
        // because the two change at the same moments, and the host carries it to
        // the window without composing one.
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        browser
            .apply_event(
                EventName::ChromeModeLine,
                &json!({
                    "event": "chrome.mode-line",
                    "title": "GNU Guile — anansi",
                    "spans": [{ "role": "title", "text": "GNU Guile" }]
                }),
            )
            .expect("a mode line with a title is applied");
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the message sent a state to the window");
        assert_eq!(
            last.chrome().window_title(),
            Some("GNU Guile — anansi"),
            "the window's title is the core's string"
        );

        // The title is the core's and not the mode line's: a message with no
        // title keeps the window's own name, which is what a core before the
        // field sends.
        browser
            .apply_event(
                EventName::ChromeModeLine,
                &json!({
                    "event": "chrome.mode-line",
                    "spans": [{ "role": "title", "text": "GNU Guile" }]
                }),
            )
            .expect("a mode line without a title is applied");
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the message sent a state to the window");
        assert_eq!(
            last.chrome().window_title(),
            None,
            "and a core that names none leaves the window's own name alone"
        );

        let refusal = browser
            .apply_event(
                EventName::ChromeModeLine,
                &json!({
                    "event": "chrome.mode-line",
                    "title": 7,
                    "spans": []
                }),
            )
            .expect_err("a title that is not a string is refused");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(
            refusal.message.contains("title"),
            "the refusal names the field, got {:?}",
            refusal.message
        );
    }

    #[test]
    fn navigate_can_give_the_chrome_a_readable_address_for_an_internal_page() {
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(
            Engines::Mock(engine),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        assert_eq!(
            browser.create().expect("the double attaches a view"),
            json!({ "view": "v1" })
        );
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 1280, 800] }),
            )
            .expect("the core places the view it created");
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": true }),
            )
            .expect("a well-formed view.focus is applied");
        let mut events = Vec::new();
        browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "navigate",
                    "arguments": {
                        "url": "data:text/html;charset=utf-8,error",
                        "display": "https://example.org/",
                        "displayState": "failed"
                    }
                }),
                &mut events,
            )
            .expect("the double can navigate");
        browser.tick();
        let _ = browser.take_events();

        assert!(
            control.record().entries().contains(&Received::Navigated {
                view: ViewId::new(1),
                url: "data:text/html;charset=utf-8,error".to_owned()
            }),
            "the engine is given the document URL, got {:?}",
            control.record()
        );
        let last = states
            .borrow()
            .last()
            .cloned()
            .expect("the navigation sent a state");
        let mode_line: Vec<&str> = last
            .chrome()
            .mode_line_spans()
            .iter()
            .map(|span| span.text())
            .collect();
        assert_eq!(
            mode_line.last(),
            Some(&"https://example.org/"),
            "the chrome's address is the readable one, got {mode_line:?}"
        );
        assert_eq!(
            mode_line.first(),
            Some(&"failed"),
            "the chrome shows the core's state, not the internal document's, got {mode_line:?}"
        );
        set_engine_url(&mut browser.views[0], "");
        assert_eq!(
            browser.views[0].url.as_deref(),
            Some("data:text/html;charset=utf-8,error"),
            "an empty engine URL is not a place"
        );
        assert_eq!(
            browser.views[0].display.as_deref(),
            Some("https://example.org/"),
            "and it does not erase the readable address"
        );
        set_engine_url(&mut browser.views[0], "about:blank");
        assert_eq!(
            browser.views[0].display.as_deref(),
            Some("https://example.org/"),
            "the blank CEF reports while tearing a failed load down is not a place"
        );
        assert_eq!(
            browser.views[0].display_state,
            Some(LoadState::Failed),
            "and it does not turn the failed address into a finished blank"
        );
        // The failed document can also report its old address after the error page
        // has replaced it.  That is stale too: the chrome must not show the address
        // with the error page's state.
        set_engine_url(&mut browser.views[0], "https://example.org/old");
        assert_eq!(
            browser.views[0].display.as_deref(),
            Some("https://example.org/"),
            "a late report from the failed document does not replace the readable address"
        );
        assert_eq!(
            browser.views[0].url.as_deref(),
            Some("data:text/html;charset=utf-8,error"),
            "and the engine URL under it stays the document the core navigated to"
        );
    }

    #[test]
    fn view_command_reload_asks_the_engine_for_the_page_again() {
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        assert_eq!(
            browser.create().expect("the double can attach a view"),
            json!({ "view": "v1" })
        );
        let mut events = Vec::new();
        browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "navigate",
                    "arguments": { "url": "https://example.org/" }
                }),
                &mut events,
            )
            .expect("the double can navigate");
        events.clear();

        let answer = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "reload",
                    "arguments": {}
                }),
                &mut events,
            )
            .expect("the double can reload");
        browser.tick();
        events.extend(browser.take_events());
        assert_eq!(answer, json!({}));
        assert!(
            control.record().entries().contains(&Received::Reloaded {
                view: ViewId::new(1)
            }),
            "the command reached the engine as a reload, got {:?}",
            control.record()
        );
        assert_eq!(
            browser.views[0].url.as_deref(),
            Some("https://example.org/"),
            "a reload keeps the URL the page is on"
        );
        assert_eq!(
            browser.views[0].load,
            Some(LoadState::Finished),
            "the reload's load events reached the host"
        );
        assert!(
            events.iter().any(|event| {
                event.name == EventName::ViewLoadChanged
                    && event.payload["state"] == "started"
                    && event.payload["url"] == "https://example.org/"
            }),
            "the core is told the reload started, got {events:?}"
        );

        let refusal = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "reload",
                    "arguments": { "url": "https://example.org/" }
                }),
                &mut events,
            )
            .expect_err("reload takes no arguments");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(
            refusal.message.contains("no arguments"),
            "the refusal says what reload does not take, got {:?}",
            refusal.message
        );
    }

    #[test]
    fn view_command_zoom_sets_the_page_zoom_without_navigating() {
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        browser.create().expect("the double can attach a view");
        let mut events = Vec::new();
        browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "navigate",
                    "arguments": { "url": "https://example.org/" }
                }),
                &mut events,
            )
            .expect("the double can navigate");
        browser.tick();
        let _ = browser.take_events();
        events.clear();

        let answer = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "zoom",
                    "arguments": { "factor": 1.5 }
                }),
                &mut events,
            )
            .expect("the double can zoom");
        assert_eq!(answer, json!({}));
        assert!(
            control.record().entries().contains(&Received::Zoomed {
                view: ViewId::new(1),
                factor: 1.5,
            }),
            "the factor reached the engine as a zoom, got {:?}",
            control.record()
        );
        assert_eq!(
            browser.views[0].url.as_deref(),
            Some("https://example.org/"),
            "zoom is not navigation: the page's URL is untouched"
        );
        assert_eq!(
            browser.views[0].load,
            Some(LoadState::Finished),
            "zoom is not a load: the page's state is untouched"
        );

        let refusal = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "zoom",
                    "arguments": { "factor": 0 }
                }),
                &mut events,
            )
            .expect_err("a zoom of zero is not a zoom");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert_eq!(refusal.reason.as_deref(), Some("factor"));
    }

    #[test]
    fn the_three_operations_this_engine_lacks_refuse_by_name() {
        // The engine capability matrix: a command this build cannot serve is a named error, not a
        // silent no-op and not a crash.  The engine's default methods answer
        // Unsupported with the capability's name, and the host turns that into
        // capability-missing with the same reason.
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        browser.create().expect("the double can attach a view");
        let mut events = Vec::new();
        for (command, arguments, reason) in [
            ("devtools", json!({}), "devtools"),
            ("accessibility-tree", json!({}), "accessibility-tree"),
            (
                "permission",
                json!({
                    "origin": "https://example.org",
                    "kind": "notifications",
                    "verdict": "allow"
                }),
                "permissions",
            ),
        ] {
            let refusal = browser
                .command(
                    &json!({ "view": "v1", "command": command, "arguments": arguments }),
                    &mut events,
                )
                .expect_err("this engine does not serve the operation");
            assert_eq!(
                refusal.kind,
                ErrorKind::CapabilityMissing,
                "{command} is a capability this engine lacks"
            );
            assert_eq!(refusal.reason.as_deref(), Some(reason), "{command}");
            assert!(
                refusal.message.contains(reason),
                "{command} names the capability it lacks: {}",
                refusal.message
            );
        }

        let refusal = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "permission",
                    "arguments": {
                        "origin": "https://example.org",
                        "kind": "notifications",
                        "verdict": "maybe"
                    }
                }),
                &mut events,
            )
            .expect_err("a verdict is allow or deny");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert_eq!(refusal.reason.as_deref(), Some("verdict"));
    }

    #[test]
    fn a_refused_zoom_is_named_for_the_capability_it_needs() {
        let engine = MockEngine::with_capabilities(
            Script::new().answering_any_url(),
            anansi_engine_mock::without(anansi_view::EngineCapability::Zoom),
        );
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        browser.create().expect("the double attaches a view");
        let mut events = Vec::new();
        let refusal = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "zoom",
                    "arguments": { "factor": 1.25 }
                }),
                &mut events,
            )
            .expect_err("an engine without zoom refuses the command");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(
            refusal.message.contains("zoom"),
            "the refusal names the missing capability, got {:?}",
            refusal.message
        );
        assert!(
            !control
                .record()
                .entries()
                .iter()
                .any(|entry| matches!(entry, Received::Zoomed { .. })),
            "a refused zoom leaves no record of one"
        );
    }

    #[test]
    fn view_command_stop_cancels_the_load_without_navigating() {
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        assert_eq!(
            browser.create().expect("the double can attach a view"),
            json!({ "view": "v1" })
        );
        control
            .hold_load(ViewId::new(1))
            .expect("the double can hold a load on an attached view");
        let mut events = Vec::new();
        browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "navigate",
                    "arguments": { "url": "https://example.org/" }
                }),
                &mut events,
            )
            .expect("the double can navigate");
        browser.tick();
        let _ = browser.take_events();
        assert_eq!(
            browser.views[0].load,
            Some(LoadState::Started),
            "the page is still loading when the user presses stop"
        );
        events.clear();

        let answer = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "stop",
                    "arguments": {}
                }),
                &mut events,
            )
            .expect("the double can stop");
        browser.tick();
        events.extend(browser.take_events());
        assert_eq!(answer, json!({}));
        assert!(
            control.record().entries().contains(&Received::Stopped {
                view: ViewId::new(1)
            }),
            "the command reached the engine as a stop, got {:?}",
            control.record()
        );
        assert_eq!(
            browser.views[0].url.as_deref(),
            Some("https://example.org/"),
            "a stop keeps the URL the page is on"
        );
        assert_eq!(
            browser.views[0].load,
            Some(LoadState::Finished),
            "the stop's load-end event reached the host"
        );
        assert!(
            events.iter().any(|event| {
                event.name == EventName::ViewLoadChanged
                    && event.payload["state"] == "finished"
                    && event.payload["url"] == "https://example.org/"
            }),
            "the core is told the load ended, got {events:?}"
        );

        let refusal = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "stop",
                    "arguments": { "url": "https://example.org/" }
                }),
                &mut events,
            )
            .expect_err("stop takes no arguments");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(
            refusal.message.contains("no arguments"),
            "the refusal says what stop does not take, got {:?}",
            refusal.message
        );
    }

    #[test]
    fn an_open_prompt_takes_text_and_named_keys_before_the_page() {
        // While a prompt is open the core owns the keyboard: the page must not see
        // typing that was meant for the prompt, and the prompt must see keys the
        // normal path would otherwise route through the compiled keymap.
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        assert_eq!(
            browser.create().expect("the double can attach a view"),
            json!({ "view": "v1" })
        );
        browser
            .apply_event(
                EventName::Prompt,
                &json!({
                    "event": "prompt",
                    "title": "Open URL",
                    "input": "",
                    "selected": 0,
                    "rows": []
                }),
            )
            .expect("the double's view is open and a prompt can follow it");

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Text("g".to_owned()),
        ));
        let typed = routed.try_recv().expect("text reached the core");
        assert_eq!(typed.name, EventName::PromptInput);
        assert_eq!(typed.payload, json!({ "kind": "text", "value": "g" }));

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("Return")),
        ));
        let submitted = routed.try_recv().expect("RET reached the core");
        assert_eq!(submitted.name, EventName::PromptInput);
        assert_eq!(submitted.payload, json!({ "kind": "key", "value": "RET" }));
        for (name, expected) in [
            ("Escape", "ESC"),
            ("Backspace", "BS"),
            ("Up", "UP"),
            ("Down", "DOWN"),
            ("Enter", "RET"),
            ("PageUp", "PGUP"),
            ("PageDown", "PGDN"),
            ("Home", "HOME"),
            ("End", "END"),
        ] {
            browser.input(&PageInput::new(
                ViewId::new(1),
                PageEvent::Key(KeyEvent::pressed(name)),
            ));
            let key = routed
                .try_recv()
                .expect("every prompt key reached the core");
            assert_eq!(key.name, EventName::PromptInput);
            assert_eq!(
                key.payload,
                json!({ "kind": "key", "value": expected }),
                "{name} must be sent as {expected}"
            );
        }
        let shortcuts = [
            ("n", Modifiers::NONE.with_control(), "DOWN"),
            ("p", Modifiers::NONE.with_control(), "UP"),
            ("g", Modifiers::NONE.with_control(), "ESC"),
            ("v", Modifiers::NONE.with_control(), "PGDN"),
            ("v", Modifiers::NONE.with_alt(), "PGUP"),
            ("n", Modifiers::NONE.with_alt(), "DOWN"),
            ("p", Modifiers::NONE.with_alt(), "UP"),
            ("r", Modifiers::NONE.with_control(), "C-r"),
            ("s", Modifiers::NONE.with_control(), "C-s"),
            ("<", Modifiers::NONE.with_alt().with_shift(), "HOME"),
            (">", Modifiers::NONE.with_alt().with_shift(), "END"),
            ("Tab", Modifiers::NONE, "DOWN"),
            ("Tab", Modifiers::NONE.with_shift(), "UP"),
        ];
        for (name, modifiers, expected) in shortcuts {
            browser.input(&PageInput::new(
                ViewId::new(1),
                PageEvent::Key(KeyEvent::pressed(name).with_modifiers(modifiers)),
            ));
            let key = routed
                .try_recv()
                .expect("every prompt shortcut reached the core");
            assert_eq!(key.name, EventName::PromptInput);
            assert_eq!(
                key.payload,
                json!({ "kind": "key", "value": expected }),
                "{name} with {modifiers:?} must be sent as {expected}"
            );
        }

        // A character press is consumed here, and its text is the prompt's;
        // neither may reach the page.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("x")),
        ));
        assert!(
            routed.try_recv().is_err(),
            "a text key press is not a prompt command"
        );
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Text("x".to_owned()),
        ));
        let typed = routed.try_recv().expect("the text still reached the core");
        assert_eq!(typed.payload, json!({ "kind": "text", "value": "x" }));
        assert!(
            !control
                .record()
                .entries()
                .iter()
                .any(|entry| matches!(entry, Received::Input { .. })),
            "an open prompt swallows every key and character the page would get"
        );

        // A key held before the prompt opened still gets its release: the page
        // must not be left with a stuck modifier because the prompt changed
        // under the key.
        let before = control.record().entries().len();
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::released("q")),
        ));
        assert!(
            control.record().entries().len() > before
                && control
                    .record()
                    .entries()
                    .iter()
                    .any(|entry| matches!(entry, Received::Input { .. })),
            "an unconsumed release still reaches the page"
        );
    }

    #[test]
    fn a_shifted_character_keeps_its_own_chord_not_a_second_shift() {
        let uppercase =
            chord_of(&KeyEvent::pressed("H").with_modifiers(Modifiers::NONE.with_shift()))
                .expect("H is a key");
        assert_eq!(uppercase.canonical(), "H");
        let less = chord_of(
            &KeyEvent::pressed("<").with_modifiers(Modifiers::NONE.with_alt().with_shift()),
        )
        .expect("< is a key");
        assert_eq!(less.canonical(), "M-<");
        let tab = chord_of(&KeyEvent::pressed("Tab").with_modifiers(Modifiers::NONE.with_shift()))
            .expect("Tab is a key");
        assert_eq!(tab.canonical(), "S-TAB");
    }

    #[test]
    fn a_menu_prompt_follows_pointer_hover_and_an_ordinary_prompt_does_not() {
        let mut browser = Browser::new();
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser
            .apply_event(
                EventName::Prompt,
                &json!({
                    "event": "prompt",
                    "title": "Open URL",
                    "input": "",
                    "selected": 0,
                    "rows": [
                        { "id": "one", "title": "One" },
                        { "id": "two", "title": "Two" }
                    ]
                }),
            )
            .expect("an ordinary prompt is accepted");
        assert!(
            !browser.prompt_hover("two"),
            "the bottom prompt keeps its keyboard selection"
        );
        assert!(
            routed.try_recv().is_err(),
            "an ordinary prompt sends no hover input"
        );

        browser
            .apply_event(
                EventName::Prompt,
                &json!({
                    "event": "prompt",
                    "title": "Context menu",
                    "input": "",
                    "selected": 0,
                    "style": "menu",
                    "anchor": { "x": 10, "y": 20 },
                    "rows": [
                        { "id": "one", "title": "One" },
                        { "id": "two", "title": "Two" }
                    ]
                }),
            )
            .expect("a menu prompt is accepted");
        assert!(browser.prompt_hover("two"), "a menu row accepts hover");
        let hover = routed.try_recv().expect("the hover reached the core");
        assert_eq!(hover.name, EventName::PromptInput);
        assert_eq!(hover.payload, json!({ "kind": "hover", "value": "two" }));
        assert!(
            !browser.prompt_hover("gone"),
            "a row the menu no longer offers sends nothing"
        );
        assert!(routed.try_recv().is_err());
    }

    #[test]
    fn a_prompt_row_click_names_the_row_and_a_page_click_dismisses_the_prompt() {
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser.create().expect("the double attaches a view");
        browser
            .apply_event(
                EventName::Prompt,
                &json!({
                    "event": "prompt",
                    "title": "Context menu",
                    "input": "",
                    "selected": 0,
                    "rows": [
                        { "id": "context:back", "title": "Back" },
                        { "id": "context:reload", "title": "Reload" }
                    ]
                }),
            )
            .expect("a prompt with two rows is accepted");

        assert!(
            browser.prompt_row("context:reload"),
            "the clicked row is a row the host can send"
        );
        let clicked = routed.try_recv().expect("the row click reached the core");
        assert_eq!(clicked.name, EventName::PromptInput);
        assert_eq!(
            clicked.payload,
            json!({ "kind": "row", "value": "context:reload" })
        );
        assert!(
            !browser.prompt_row("context:gone"),
            "an id the prompt does not have is not sent"
        );
        assert!(
            routed.try_recv().is_err(),
            "a stale row click sends nothing"
        );

        let before = control.record().entries().len();
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::pressed(
                Point::new(4, 5),
                PointerButton::Primary,
            )),
        ));
        let dismissed = routed
            .try_recv()
            .expect("the outside click reached the core");
        assert_eq!(dismissed.name, EventName::PromptInput);
        assert_eq!(dismissed.payload, json!({ "kind": "key", "value": "ESC" }));
        assert_eq!(
            control.record().entries().len(),
            before,
            "the page must not see the click that closed the prompt"
        );
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::released(
                Point::new(4, 5),
                PointerButton::Primary,
            )),
        ));
        assert!(
            routed.try_recv().is_err(),
            "the release after a dismiss is swallowed too"
        );
        assert_eq!(
            control.record().entries().len(),
            before,
            "the page must not see the release either"
        );
    }

    #[test]
    fn a_window_resize_reaches_the_core_as_its_page_area_size() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser.window_resized(800, 600);
        let resized = routed.try_recv().expect("the resize reached the core");
        assert_eq!(resized.name, EventName::WindowResized);
        assert_eq!(resized.payload["width"], 800);
        assert_eq!(resized.payload["height"], 600);
        browser.window_resized(0, 600);
        assert!(
            routed.try_recv().is_err(),
            "a zero side is not a window size and is not sent"
        );
    }

    #[test]
    fn a_tab_click_names_the_tab_and_only_a_tab_the_strip_offers() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser
            .apply_event(
                EventName::TabStrip,
                &json!({
                    "event": "tab.strip",
                    "revision": 1,
                    "tabs": [
                        { "id": 1, "title": "First", "active": true, "pinned": false, "depth": 0 },
                        { "id": 2, "title": "Second", "active": false, "pinned": false, "depth": 0 }
                    ]
                }),
            )
            .expect("a two-tab strip is accepted");

        assert!(
            browser.tab_click(2, TabAction::Activate, None, None),
            "a click on a tab the strip offers is sent"
        );
        let clicked = routed.try_recv().expect("the tab click reached the core");
        assert_eq!(clicked.name, EventName::TabClick);
        assert_eq!(clicked.payload, json!({ "tab": 2, "action": "activate" }));

        assert!(
            browser.tab_click(1, TabAction::Close, None, None),
            "a middle click closes a tab the strip offers"
        );
        let closed = routed.try_recv().expect("the tab close reached the core");
        assert_eq!(closed.name, EventName::TabClick);
        assert_eq!(closed.payload, json!({ "tab": 1, "action": "close" }));

        assert!(
            !browser.tab_click(9, TabAction::Activate, None, None),
            "a tab the strip no longer offers is not sent"
        );
        assert!(
            routed.try_recv().is_err(),
            "a stale tab click sends nothing"
        );

        assert!(
            browser.tab_click(2, TabAction::Collapse, None, None),
            "a collapse gesture on a row the strip offers is sent"
        );
        let collapsed = routed.try_recv().expect("the collapse reached the core");
        assert_eq!(collapsed.name, EventName::TabClick);
        assert_eq!(collapsed.payload, json!({ "tab": 2, "action": "collapse" }));

        assert!(
            browser.tab_click(2, TabAction::Move, Some(1), Some(TabPlacement::Before)),
            "a drag onto a row the strip offers is sent"
        );
        let moved = routed.try_recv().expect("the move reached the core");
        assert_eq!(moved.name, EventName::TabClick);
        assert_eq!(
            moved.payload,
            json!({ "tab": 2, "action": "move", "target": 1, "placement": "before" })
        );

        assert!(
            browser.tab_click(2, TabAction::Move, None, Some(TabPlacement::After)),
            "a drag to the root end is sent with a null target"
        );
        let root_moved = routed.try_recv().expect("the root move reached the core");
        assert_eq!(
            root_moved.payload,
            json!({ "tab": 2, "action": "move", "target": null, "placement": "after" })
        );

        assert!(
            !browser.tab_click(2, TabAction::Move, Some(9), Some(TabPlacement::Into)),
            "a drop on a row the strip does not offer is refused"
        );
        assert!(
            !browser.tab_click(2, TabAction::Move, Some(1), None),
            "a move without a placement is refused"
        );
        assert!(
            !browser.tab_click(2, TabAction::Move, None, Some(TabPlacement::Into)),
            "a move into no target is refused"
        );
        assert!(routed.try_recv().is_err(), "refused moves send nothing");
    }

    #[test]
    fn the_new_tab_button_sends_the_new_tab_command() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        assert!(
            !browser.new_tab(),
            "a host with no serving loop has nowhere to send the click"
        );
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        assert!(
            browser.new_tab(),
            "the + button's click reaches the serving loop"
        );
        let event = routed.try_recv().expect("the command reached the core");
        assert_eq!(event.name, EventName::Command);
        assert_eq!(event.payload["command"], "new-tab");
        assert_eq!(event.payload["sequence"], "new-tab-button");
        assert!(routed.try_recv().is_err(), "one click sends one command");
    }

    #[test]
    fn the_history_buttons_send_the_back_and_forward_commands() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        assert!(
            !browser.navigate_back() && !browser.navigate_forward(),
            "a host with no serving loop has nowhere to send a click"
        );
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        assert!(browser.navigate_back(), "the back button reaches the loop");
        let back = routed
            .try_recv()
            .expect("the back command reached the core");
        assert_eq!(back.name, EventName::Command);
        assert_eq!(back.payload["command"], "back");
        assert_eq!(back.payload["sequence"], "back-button");
        assert!(
            browser.navigate_forward(),
            "the forward button reaches the loop"
        );
        let forward = routed
            .try_recv()
            .expect("the forward command reached the core");
        assert_eq!(forward.name, EventName::Command);
        assert_eq!(forward.payload["command"], "forward");
        assert_eq!(forward.payload["sequence"], "forward-button");
        assert!(routed.try_recv().is_err(), "one click sends one command");
    }

    #[test]
    fn mouse_back_and_forward_navigate_and_the_page_sees_neither_half() {
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser.create().expect("the double attaches a view");

        let before = control.record().entries().len();
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::pressed(Point::new(4, 5), PointerButton::Back)),
        ));
        let back = routed.try_recv().expect("the back button reached the core");
        assert_eq!(back.name, EventName::Command);
        assert_eq!(back.payload["command"], "back");
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::released(
                Point::new(4, 5),
                PointerButton::Back,
            )),
        ));
        assert!(
            routed.try_recv().is_err(),
            "the release after a navigation sends nothing more"
        );
        assert_eq!(
            control.record().entries().len(),
            before,
            "the page must not see either half of the back button"
        );

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::pressed(
                Point::new(4, 5),
                PointerButton::Forward,
            )),
        ));
        let forward = routed
            .try_recv()
            .expect("the forward button reached the core");
        assert_eq!(forward.name, EventName::Command);
        assert_eq!(forward.payload["command"], "forward");
        assert_eq!(
            control.record().entries().len(),
            before,
            "the page must not see the forward button either"
        );
    }

    #[test]
    fn a_secondary_click_carries_the_link_and_selection_under_it() {
        let answer = r#"{"link":"https://example.org/a-link","selection":"selected words"}"#;
        let script = context_target_script(Point::new(12, 34));
        let engine = MockEngine::new(
            Script::new()
                .answering_any_url()
                .with_answer(&script, answer),
        );
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser.create().expect("the double attaches a view");
        let before = control.record().entries().len();

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::pressed(
                Point::new(12, 34),
                PointerButton::Secondary,
            )),
        ));
        let asked = routed.try_recv().expect("the click reached the core");
        assert_eq!(asked.name, EventName::ViewContextMenu);
        assert_eq!(
            asked.payload,
            json!({
                "view": "v1",
                "x": 12,
                "y": 34,
                "link": "https://example.org/a-link",
                "selection": "selected words"
            })
        );
        assert_eq!(
            control.record().entries().len(),
            before + 1,
            "the host asked the page exactly once and still sent nothing to the page"
        );
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::released(
                Point::new(12, 34),
                PointerButton::Secondary,
            )),
        ));
        assert!(
            routed.try_recv().is_err(),
            "the release is not a second probe or menu"
        );
    }

    #[test]
    fn the_context_target_bound_is_the_protocols() {
        let schema = std::fs::read_to_string(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../protocol/schema.json"
        ))
        .expect("the protocol schema is in the tree");
        let schema: serde_json::Value =
            serde_json::from_str(&schema).expect("the protocol schema is JSON");
        let event = &schema["$defs"]["events"]["view.context-menu"]["properties"];
        for field in ["link", "selection"] {
            assert_eq!(
                event[field]["maxLength"].as_u64(),
                Some(CONTEXT_TARGET_LIMIT as u64),
                "{field}'s protocol bound and the host's agree"
            );
        }
    }

    #[test]
    fn a_context_target_is_trimmed_and_bounded() {
        let long = "x".repeat(CONTEXT_TARGET_LIMIT + 20);
        let answer = json!({"link": " https://example.org/ ", "selection": long}).to_string();
        let target = parse_context_target(&answer).expect("the answer is JSON");
        assert_eq!(target.link.as_deref(), Some("https://example.org/"));
        assert_eq!(
            target.selection.as_deref().map(str::len),
            Some(CONTEXT_TARGET_LIMIT),
            "a whole-article selection is cut to the protocol's bound"
        );
        assert_eq!(
            parse_context_target(r#"{"link":"  ","selection":""}"#),
            Some(super::ContextTarget::default()),
            "whitespace is no target"
        );
        assert_eq!(parse_context_target("not json"), None);
    }

    #[test]
    fn a_secondary_click_opens_the_context_menu_and_never_reaches_the_page() {
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser.create().expect("the double attaches a view");
        let before = control.record().entries().len();

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::pressed(
                Point::new(12, 34),
                PointerButton::Secondary,
            )),
        ));
        let asked = routed.try_recv().expect("the click reached the core");
        assert_eq!(asked.name, EventName::ViewContextMenu);
        assert_eq!(asked.payload, json!({ "view": "v1", "x": 12, "y": 34 }));
        assert_eq!(
            control.record().entries().len(),
            before + 1,
            "the probe asks the page one question; the page sees no right press"
        );

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::released(
                Point::new(12, 34),
                PointerButton::Secondary,
            )),
        ));
        assert!(
            routed.try_recv().is_err(),
            "the release is not a second menu"
        );
        assert_eq!(
            control.record().entries().len(),
            before + 1,
            "the page must not see the right release either"
        );

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::pressed(
                Point::new(1, 2),
                PointerButton::Primary,
            )),
        ));
        assert!(
            control.record().entries().len() > before,
            "a primary click still belongs to the page"
        );
    }

    #[test]
    fn control_g_cancels_a_pending_prefix_and_escapes_an_insert_mode() {
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(
            Engines::Mock(engine),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser.create().expect("the double attaches a view");
        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "normal",
                    "bindings": {
                        "C-x C-c": "quit",
                        "C-x C-f": "open",
                        "g": "reload"
                    },
                    "prefixes": ["C-x"],
                    "passthrough": [],
                    "leader": "ESC"
                }),
            )
            .expect("the normal keymap is applied");
        let control_x = KeyEvent::pressed("x").with_modifiers(Modifiers::NONE.with_control());
        let control_g = KeyEvent::pressed("g").with_modifiers(Modifiers::NONE.with_control());
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(control_x)));
        assert!(routed.try_recv().is_err(), "a prefix is held, not sent");
        let before = control.record().entries().len();
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(control_g.clone()),
        ));
        assert!(
            routed.try_recv().is_err(),
            "C-g aborts the prefix without running a command"
        );
        assert_eq!(
            control.record().entries().len(),
            before,
            "the page does not see the prefix or its cancellation"
        );
        let cancelled = states
            .borrow()
            .last()
            .cloned()
            .expect("the cancelled prefix reached the window");
        let claims = cancelled.claims().clone();
        assert!(claims.claims("g"), "normal bindings are live again");
        assert!(
            !claims.claims("C-c"),
            "the abandoned prefix's continuation is no longer claimed"
        );
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("g")),
        ));
        let reload = routed
            .try_recv()
            .expect("the next g routes normally after the cancel");
        assert_eq!(reload.payload["command"], "reload");

        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "insert",
                    "bindings": {},
                    "prefixes": [],
                    "passthrough": [],
                    "leader": "ESC"
                }),
            )
            .expect("the insert keymap is applied");
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(control_g)));
        let escape = routed
            .try_recv()
            .expect("C-g in insert mode reaches the core as escape");
        assert_eq!(escape.name, EventName::Command);
        assert_eq!(escape.payload["command"], "escape");
        assert_eq!(escape.payload["sequence"], "C-g");
        assert_eq!(
            control.record().entries().len(),
            before,
            "neither the cancelled prefix, C-g, nor the escape reached the page"
        );
    }

    #[test]
    fn which_key_shows_the_choices_under_a_prefix_after_its_delay() {
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        browser.create().expect("the double attaches a view");
        let keymap = |delay: u64| {
            json!({
                "event": "keymap.changed",
                "mode": "normal",
                "bindings": {
                    "C-x C-c": "quit",
                    "C-x C-f": "open",
                    "C-x t o": "tab-next"
                },
                "prefixes": ["C-x", "C-x t"],
                "passthrough": [],
                "leader": "ESC",
                "which-key": { "enabled": true, "delay-ms": delay }
            })
        };
        let control_x = KeyEvent::pressed("x").with_modifiers(Modifiers::NONE.with_control());
        let control_c = KeyEvent::pressed("c").with_modifiers(Modifiers::NONE.with_control());

        // A zero delay shows the panel with the same key that enters the prefix.
        browser
            .apply_event(EventName::KeymapChanged, &keymap(0))
            .expect("the keymap is applied");
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(control_x.clone()),
        ));
        let hinted = states
            .borrow()
            .last()
            .cloned()
            .expect("the prefix state reached the window");
        let panel = hinted
            .chrome()
            .which_key()
            .expect("the prefix has choices to show");
        assert_eq!(panel.prefix(), "C-x");
        assert!(
            panel
                .rows()
                .iter()
                .any(|row| row.key() == "C-f" && row.command() == "open" && !row.group()),
            "a direct choice says the command it runs, got {:?}",
            panel.rows()
        );
        assert!(
            panel
                .rows()
                .iter()
                .any(|row| row.key() == "t" && row.group()),
            "a longer prefix is one group row, got {:?}",
            panel.rows()
        );

        // The group key opens the next panel instead of running a command.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("t")),
        ));
        let grouped = states
            .borrow()
            .last()
            .cloned()
            .expect("the second prefix reached the window");
        let tabs = grouped
            .chrome()
            .which_key()
            .expect("the group has its own choices");
        assert_eq!(tabs.prefix(), "C-x t");
        assert!(
            tabs.rows()
                .iter()
                .any(|row| row.key() == "o" && row.command() == "tab-next" && !row.group()),
            "the tab prefix names tab-next, got {:?}",
            tabs.rows()
        );
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("o")),
        ));
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_none(),
            "a command under the group finishes the sequence"
        );

        // Completing the prefix runs the command and takes the hint away.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(control_x.clone()),
        ));
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(control_c)));
        let after = states
            .borrow()
            .last()
            .cloned()
            .expect("the completion reached the window");
        assert!(
            after.chrome().which_key().is_none(),
            "a finished sequence leaves no hint"
        );

        // A non-zero delay waits for the pause, and the frame clock is what ends it.
        browser
            .apply_event(EventName::KeymapChanged, &keymap(120))
            .expect("the delayed keymap is applied");
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(control_x.clone()),
        ));
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_none(),
            "the hint waits while the person may still be typing"
        );
        std::thread::sleep(std::time::Duration::from_millis(150));
        browser.tick();
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_some(),
            "the frame clock shows the hint after the compiled delay"
        );

        // A config file that turns which-key off wins over everything else.
        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "normal",
                    "bindings": { "C-x C-c": "quit" },
                    "prefixes": ["C-x"],
                    "passthrough": [],
                    "leader": "ESC",
                    "which-key": { "enabled": false, "delay-ms": 0 }
                }),
            )
            .expect("the disabled keymap is applied");
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(control_x)));
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_none(),
            "which-key off shows no panel"
        );
    }

    #[test]
    fn which_key_ends_when_a_click_or_a_focus_change_takes_the_keyboard() {
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        browser.create().expect("the double attaches a view");
        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "normal",
                    "bindings": { "C-x C-c": "quit" },
                    "prefixes": ["C-x"],
                    "passthrough": [],
                    "leader": "ESC",
                    "which-key": { "enabled": true, "delay-ms": 0 }
                }),
            )
            .expect("the keymap is applied");
        let control_x = KeyEvent::pressed("x").with_modifiers(Modifiers::NONE.with_control());
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(control_x.clone()),
        ));
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_some(),
            "the prefix is shown before the test clears it"
        );

        // A click is the page's, so the prefix it interrupted must not survive.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::pressed(
                Point::new(4, 5),
                PointerButton::Primary,
            )),
        ));
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_none(),
            "a page click hides the prefix hint"
        );
        assert!(
            browser
                .router
                .as_ref()
                .is_none_or(|router| router.pending().is_none()),
            "a page click forgets the pending prefix, not only its panel"
        );

        // A bare motion or a leave is not a gesture.  GTK sends one when the panel
        // changes the window's allocation, so cancelling on it would end the prefix
        // the panel describes before the next chord can continue it.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(control_x.clone()),
        ));
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::moved(Point::new(4, 5))),
        ));
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Pointer(PointerEvent::left(Point::new(4, 5))),
        ));
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_some(),
            "a bare pointer motion keeps the prefix hint"
        );
        assert!(
            browser
                .router
                .as_ref()
                .is_some_and(|router| router.pending() == Some("C-x")),
            "a bare pointer motion keeps the pending prefix"
        );

        // A focus change is the same: the next key belongs to the new owner.
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": true }),
            )
            .expect("a well-formed view.focus is applied");
        assert!(
            states
                .borrow()
                .last()
                .and_then(|state| state.chrome().which_key().cloned())
                .is_none(),
            "a focus change hides the prefix hint"
        );
        assert!(
            browser
                .router
                .as_ref()
                .is_none_or(|router| router.pending().is_none()),
            "a focus change forgets the pending prefix too"
        );
    }

    #[test]
    fn the_compiled_keymap_routes_navigation_and_palette_keys_to_the_core() {
        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        assert_eq!(
            browser.create().expect("the double attaches a view"),
            json!({ "view": "v1" })
        );
        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "normal",
                    "bindings": {
                        "C-x C-c": "quit",
                        "M-x": "execute-extended-command",
                        "g": "reload",
                        "F5": "reload"
                    },
                    "prefixes": ["C-x"],
                    "passthrough": [],
                    "leader": "ESC"
                }),
            )
            .expect("a compiled keymap is applied");

        for key in ["g", "F5"] {
            browser.input(&PageInput::new(
                ViewId::new(1),
                PageEvent::Key(KeyEvent::pressed(key)),
            ));
            let event = routed.try_recv().expect("the key routed a command");
            assert_eq!(event.name, EventName::Command);
            assert_eq!(event.payload["command"], "reload");
            assert_eq!(event.payload["sequence"], key);
        }

        // The palette's M-x chord is compiled like any other command binding.
        let meta_x = KeyEvent::pressed("x").with_modifiers(Modifiers::NONE.with_alt());
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(meta_x)));
        let palette = routed.try_recv().expect("M-x routed the command palette");
        assert_eq!(palette.payload["command"], "execute-extended-command");
        assert_eq!(palette.payload["sequence"], "M-x");

        // A prefix is held, not sent, and the key that completes it routes too: the
        // window no longer owns `C-x C-c`, so quitting is one more compiled chord.
        let control_key = KeyEvent::pressed("x").with_modifiers(Modifiers::NONE.with_control());
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(control_key)));
        assert!(
            routed.try_recv().is_err(),
            "a half-typed prefix is not a command"
        );
        let cancel_key = KeyEvent::pressed("c").with_modifiers(Modifiers::NONE.with_control());
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(cancel_key)));
        let quit = routed.try_recv().expect("C-x C-c routed quit");
        assert_eq!(quit.payload["command"], "quit");
        assert_eq!(quit.payload["sequence"], "C-x C-c");

        assert!(
            !control
                .record()
                .entries()
                .iter()
                .any(|entry| matches!(entry, Received::Input { .. })),
            "a bound key must not reach the page"
        );

        // A character key sends its text after the key event; a consumed `g` must
        // swallow both, or the page would receive the command's letter as typing.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("g")),
        ));
        assert!(routed.try_recv().is_ok(), "g routed again");
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Text("g".to_owned()),
        ));
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::released("g")),
        ));
        assert!(
            !control
                .record()
                .entries()
                .iter()
                .any(|entry| matches!(entry, Received::Input { .. })),
            "neither the text nor the release of a consumed key reaches the page"
        );

        // A key for a view that has gone is dropped before it can route a command;
        // a stale `g` is not a reload of whatever is left.  Its text is dropped too,
        // and the flag does not leak into the next view's typing.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("g")),
        ));
        assert!(routed.try_recv().is_ok(), "the live g routed");
        browser.input(&PageInput::new(
            ViewId::new(99),
            PageEvent::Text("g".to_owned()),
        ));
        browser.input(&PageInput::new(
            ViewId::new(99),
            PageEvent::Key(KeyEvent::pressed("g")),
        ));
        assert!(
            routed.try_recv().is_err(),
            "a key for a view that is gone must not run a command"
        );

        // An unbound key is still invariant 3's fast path: both the key and its text
        // go to the engine without the core hearing about them.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("a")),
        ));
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Text("a".to_owned()),
        ));
        let inputs = control
            .record()
            .entries()
            .iter()
            .filter(|entry| matches!(entry, Received::Input { .. }))
            .count();
        assert_eq!(inputs, 2, "an unbound key and its text both reach the page");
        assert!(routed.try_recv().is_err(), "a, not g, is the page's key");
    }

    #[test]
    fn an_insert_keymap_gives_typing_to_the_page_and_the_leader_to_the_core() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        let (commands, mut routed) = tokio::sync::mpsc::unbounded_channel();
        browser.set_command_sink(commands);
        browser.create().expect("the double attaches a view");
        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "insert",
                    "bindings": {},
                    "prefixes": [],
                    "passthrough": [],
                    "leader": "ESC"
                }),
            )
            .expect("an insert keymap is applied");

        // `g` is a normal-mode command, but an insert page is typing into the
        // page: the host must not keep routing the scheme's grammar.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("g")),
        ));
        assert!(
            routed.try_recv().is_err(),
            "insert mode gives a letter to the page, not to the browser"
        );

        // The leader is the one chord that reaches the core in every mode, and
        // `escape` is the command the core runs to leave the mode.
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("Escape")),
        ));
        let leader = routed.try_recv().expect("the leader reaches the core");
        assert_eq!(leader.name, EventName::Command);
        assert_eq!(leader.payload["command"], "escape");
        assert_eq!(leader.payload["sequence"], "ESC");

        // The core's answer to `escape` is the normal snapshot again, and the
        // browser's grammar comes back with it.
        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "normal",
                    "bindings": { "g": "reload" },
                    "prefixes": [],
                    "passthrough": [],
                    "leader": "ESC"
                }),
            )
            .expect("the normal keymap is applied");
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("g")),
        ));
        let reload = routed.try_recv().expect("normal mode routes g again");
        assert_eq!(reload.payload["command"], "reload");
        assert_eq!(reload.payload["sequence"], "g");
    }

    #[test]
    fn a_refused_reload_leaves_the_page_state_alone() {
        let engine = MockEngine::with_capabilities(
            Script::new().answering_any_url(),
            anansi_engine_mock::without(anansi_view::EngineCapability::Reload),
        );
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        browser.create().expect("the double attaches a view");
        let mut events = Vec::new();
        browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "navigate",
                    "arguments": { "url": "https://example.org/" }
                }),
                &mut events,
            )
            .expect("the double can navigate");
        browser.tick();
        let _ = browser.take_events();
        events.clear();

        let refusal = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "reload",
                    "arguments": {}
                }),
                &mut events,
            )
            .expect_err("an engine without Reload refuses the command");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert_eq!(
            browser.views[0].load,
            Some(LoadState::Finished),
            "a refused reload must not leave the page marked loading"
        );
        assert!(
            !control
                .record()
                .entries()
                .iter()
                .any(|entry| matches!(entry, Received::Reloaded { .. })),
            "the engine never started a reload"
        );
    }

    #[test]
    fn the_layout_the_core_states_moves_the_backend_and_the_engine() {
        let mut browser = mock();
        two_views(&mut browser);
        assert_eq!(
            browser.view_rect("v1"),
            Some(window_rect()),
            "before the core places it, a view is attached at the whole window"
        );

        let top = Rect::new(0, 0, Size::new(1280, 400));
        let bottom = Rect::new(0, 400, Size::new(1280, 400));
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 1280, 400] }),
            )
            .expect("a well-formed view.show is applied");
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v2", "rect": [0, 400, 1280, 400] }),
            )
            .expect("a well-formed view.show is applied");

        // The rectangle the core stated, on the view and on the backend's attachment.
        assert_eq!(browser.view_rect("v1"), Some(top));
        assert_eq!(browser.view_rect("v2"), Some(bottom));
        assert_eq!(
            attached(&browser, 1),
            top,
            "the presented engine of v1 was told the top half"
        );
        assert_eq!(
            attached(&browser, 2),
            bottom,
            "the presented engine of v2 was told the bottom half"
        );

        // A second view.show for the same view is a resize, and it moves nothing else:
        // the schema says a view has one rectangle and the newest one is the one it
        // occupies.
        let taller = Rect::new(0, 0, Size::new(1280, 200));
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 1280, 200] }),
            )
            .expect("a resize is a second view.show");
        assert_eq!(browser.view_rect("v1"), Some(taller));
        assert_eq!(attached(&browser, 1), taller);
        assert_eq!(
            browser.view_rect("v2"),
            Some(bottom),
            "resizing one leaf must leave the other where the core put it"
        );
        assert_eq!(attached(&browser, 2), bottom);
        assert_eq!(browser.view_count(), 2, "placing a view creates nothing");
    }

    #[test]
    fn a_tab_strip_replaces_the_whole_strip_and_redraws_once() {
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        let told = states.borrow().len();
        browser
            .apply_event(
                EventName::TabStrip,
                &json!({
                    "event": "tab.strip",
                    "revision": 3,
                    "tabs": [
                        { "id": 1, "title": "A", "active": true, "pinned": false, "depth": 0 },
                        { "id": 2, "title": "B", "active": false, "pinned": true, "depth": 1 }
                    ]
                }),
            )
            .expect("a well-formed tab.strip is applied");
        assert_eq!(browser.strip().revision(), 3);
        assert_eq!(browser.strip().rows().len(), 2);
        assert!(browser.strip().rows()[0].active());
        assert!(browser.strip().rows()[1].pinned());
        assert_eq!(
            states.borrow().len(),
            told + 1,
            "the window was told once, because the strip changed"
        );
        let last = states.borrow().last().cloned().expect("a window was told");
        assert_eq!(
            last.chrome().tabs().rows().len(),
            2,
            "the chrome state carries the strip the host drew"
        );
        assert_eq!(last.chrome().tabs().revision(), 3);

        let failure = browser
            .apply_event(
                EventName::TabStrip,
                &json!({ "event": "tab.strip", "revision": 3, "tabs": [] }),
            )
            .expect_err("an equal revision with different rows is a contradiction");
        assert_eq!(failure.kind(), ErrorKind::Malformed);
        assert_eq!(
            states.borrow().len(),
            told + 1,
            "a refused snapshot draws nothing"
        );
        let failure = browser
            .apply_event(
                EventName::TabStrip,
                &json!({ "event": "tab.strip", "revision": 2, "tabs": [] }),
            )
            .expect_err("a strip snapshot never goes backwards");
        assert_eq!(failure.kind(), ErrorKind::Malformed);
    }

    #[test]
    fn hiding_a_view_takes_it_out_of_the_window_but_leaves_it_open() {
        let mut browser = mock();
        two_views(&mut browser);
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 1280, 800] }),
            )
            .expect("a well-formed view.show is applied");
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v2", "rect": [0, 0, 1280, 800] }),
            )
            .expect("a second view is placed by the core too");
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v2", "focused": true }),
            )
            .expect("a well-formed view.focus is applied");

        browser
            .apply_event(EventName::ViewHide, &json!({ "view": "v1" }))
            .expect("a well-formed view.hide is applied");

        assert_eq!(browser.view_visible("v1"), Some(false));
        assert_eq!(
            browser.view_count(),
            2,
            "hiding a view is a tab switch, not a destroy: the page stays alive"
        );
        let state = browser.window_state();
        assert_eq!(
            state.panes().len(),
            1,
            "the window draws only visible views"
        );
        assert_eq!(
            state.panes()[0].view(),
            ViewId::new(2),
            "the second view is the only pane left"
        );
        assert!(
            state.panes()[0].focused(),
            "hiding another view does not take the keyboard from the one left"
        );
    }

    #[test]
    fn a_pages_new_tab_request_reaches_the_protocol() {
        // The page names the view that asked, the URL it wants and whether the tab
        // should come to the front.  The core owns the tree, so the host's whole job
        // is to carry the request across without inventing a tab of its own.
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        let _ = browser.create().expect("the double can attach a view");
        let mut events = Vec::new();
        browser
            .collect("v1", &mut events)
            .expect("the page's events can be read");
        events.clear();

        engine.request_new_tab(
            ViewId::new(1),
            "https://example.org/from-link",
            TabDisposition::Background,
        );
        browser
            .collect("v1", &mut events)
            .expect("the page's events can be read");

        let request = events
            .iter()
            .find(|event| event.name == EventName::ViewNewTabRequest)
            .expect("the request is queued for the core");
        assert_eq!(request.payload["view"], "v1");
        assert_eq!(request.payload["url"], "https://example.org/from-link");
        assert_eq!(
            request.payload["disposition"], "background",
            "the engine's own foreground/background choice is preserved"
        );
        assert_eq!(
            browser.view_count(),
            1,
            "the host does not open the tab itself"
        );
    }

    #[test]
    fn the_focus_the_core_states_reaches_the_backend_and_the_engine() {
        let mut browser = mock();
        two_views(&mut browser);
        assert_eq!(
            browser.view_focused("v1"),
            Some(false),
            "a view that never hears otherwise stays unfocused"
        );
        assert_eq!(browser.view_focused("v2"), Some(false));
        assert!(
            !browser
                .backend
                .views()
                .get(ViewId::new(1))
                .expect("v1 is attached")
                .focused(),
            "the backend agrees that a fresh view is unfocused"
        );

        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": true }),
            )
            .expect("a well-formed view.focus is applied");
        assert_eq!(browser.view_focused("v1"), Some(true));
        assert!(
            browser
                .backend
                .views()
                .get(ViewId::new(1))
                .expect("v1 is attached")
                .focused(),
            "the backend was told which view the keyboard belongs to"
        );

        // Focus moves: both the view that loses it and the one that gains it are told,
        // so the host never has to infer which one gave it up.
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": false }),
            )
            .expect("losing the focus is a view.focus too");
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v2", "focused": true }),
            )
            .expect("gaining the focus is a view.focus");
        assert_eq!(browser.view_focused("v1"), Some(false));
        assert_eq!(browser.view_focused("v2"), Some(true));
        assert!(
            !browser
                .backend
                .views()
                .get(ViewId::new(1))
                .expect("v1 is attached")
                .focused()
        );
        assert!(
            browser
                .backend
                .views()
                .get(ViewId::new(2))
                .expect("v2 is attached")
                .focused()
        );
    }

    #[test]
    fn an_event_the_host_cannot_apply_is_malformed_and_names_the_event() {
        let mut browser = mock();
        two_views(&mut browser);

        // The three events this host *sends* come back refused, and the sentence says
        // which one, because a core that sent one has its directions confused.
        for name in [
            EventName::ViewLoadChanged,
            EventName::ViewTitleChanged,
            EventName::ViewUrlChanged,
        ] {
            let refusal = browser
                .apply_event(name, &json!({ "view": "v1" }))
                .expect_err("the host does not apply the events it reports");
            assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
            assert!(
                refusal.message.contains(name.as_str()),
                "the sentence must name {name}, got {:?}",
                refusal.message
            );
        }

        // A view this host does not have: malformed, naming the event and the handle.
        let refusal = browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v7", "rect": [0, 0, 1280, 400] }),
            )
            .expect_err("v7 was never created");
        assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
        assert!(
            refusal.message.contains("view.show") && refusal.message.contains("v7"),
            "the sentence must name the event and the handle, got {:?}",
            refusal.message
        );

        // Every way a rect can be wrong: too few, too many, a negative origin, a zero
        // and a negative size, a fraction, and something that is not an array at all.
        let bad_rects = [
            json!([0, 0, 1280]),
            json!([0, 0, 1280, 400, 1]),
            json!([-1, 0, 1280, 400]),
            json!([0, -1, 1280, 400]),
            json!([0, 0, 0, 400]),
            json!([0, 0, 1280, 0]),
            json!([0, 0, 1280, -400]),
            json!([0, 0, 1280.5, 400]),
            json!("0,0,1280,400"),
        ];
        for rect in bad_rects {
            let refusal = browser
                .apply_event(EventName::ViewShow, &json!({ "view": "v1", "rect": rect }))
                .expect_err("that is not a rectangle the schema declares");
            assert_eq!(
                refusal.kind,
                ErrorKind::Malformed,
                "{rect} gave {refusal:?}"
            );
            assert!(
                refusal.message.contains("view.show"),
                "{rect} must be refused by an event-naming sentence, got {:?}",
                refusal.message
            );
        }

        // The refusals changed nothing: v1 is still where the core last put it, and
        // still unfocused.
        assert_eq!(browser.view_rect("v1"), Some(window_rect()));
        assert_eq!(
            attached(&browser, 1),
            window_rect(),
            "a refused view.show must not have moved the backend"
        );

        // `focused` is a boolean: a string and an absent field are both refusals.
        for payload in [
            json!({ "view": "v1", "focused": "yes" }),
            json!({ "view": "v1" }),
        ] {
            let refusal = browser
                .apply_event(EventName::ViewFocus, &payload)
                .expect_err("focused must be true or false");
            assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
            assert!(
                refusal.message.contains("view.focus"),
                "the sentence must name view.focus, got {:?}",
                refusal.message
            );
        }
        assert_eq!(
            browser.view_focused("v1"),
            Some(false),
            "a refused view.focus must not have focused anything"
        );

        // A focus for a view this host does not have is refused the same way.
        let refusal = browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v7", "focused": true }),
            )
            .expect_err("v7 was never created");
        assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
        assert!(
            refusal.message.contains("view.focus") && refusal.message.contains("v7"),
            "got {:?}",
            refusal.message
        );
    }

    #[test]
    fn a_tick_between_requests_shows_the_frames_the_engine_produced() {
        // The core is not talking between requests, which is most of a session's life: an
        // engine that paints then has nobody asking it for a frame.  The windowed loop's
        // tick is that ask (ADR-044): it takes what the engine has, paints it into the
        // page surface when the engine hands over pixels, and tells the window.
        use std::cell::RefCell;
        use std::rc::Rc;

        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let pages = anansi_chrome::PageSurface::create_in(&std::env::temp_dir())
            .expect("a page surface is creatable");
        let directory = pages.directory().to_path_buf();
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            Some(pages),
        );
        assert_eq!(
            browser.create().expect("the double can attach a view"),
            json!({ "view": "v1" })
        );
        // The double queues its frames when it is told to navigate.  Asking the engine
        // directly is a frame that arrived while the host was not collecting one, which
        // is exactly the frame a tick exists for.
        let view = ViewId::new(1);
        browser.views[0]
            .engine
            .navigate(view, "https://example.org/")
            .expect("the double can navigate");
        let before = states.borrow().len();
        browser.tick();
        assert!(
            states.borrow().len() > before,
            "a tick that took a frame must tell the window"
        );
        assert_eq!(
            std::fs::read_dir(&directory)
                .expect("the page directory is readable")
                .count(),
            0,
            "the scripted double has no pixels, so a tick writes no page"
        );
    }

    #[test]
    fn a_view_that_was_destroyed_is_no_longer_placed_or_focused() {
        let mut browser = mock();
        two_views(&mut browser);
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 1280, 400] }),
            )
            .expect("a well-formed view.show is applied");
        browser
            .destroy(&json!({ "view": "v1" }))
            .expect("destroying a view this host has is answered");

        assert_eq!(browser.view_count(), 1);
        assert_eq!(browser.view_rect("v1"), None);
        assert_eq!(browser.view_focused("v1"), None);
        let refusal = browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 1280, 400] }),
            )
            .expect_err("the view is gone, so there is nothing to place");
        assert_eq!(refusal.kind, ErrorKind::Malformed, "got {refusal:?}");
        assert!(
            refusal.message.contains("view.show"),
            "got {:?}",
            refusal.message
        );
    }

    #[test]
    fn an_input_event_reaches_the_engine_of_the_view_it_names() {
        // Invariant 3's fast path from the window: the event names its view, the engine
        // takes it, and the core is not asked.  The order is the window's order, because
        // a key down that arrived after its text would be a different keystroke.
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.create().expect("the double can attach a view");
        let view = ViewId::new(1);
        let pointer = PointerEvent::moved(Point::new(12, 34));
        browser.input(&PageInput::new(view, PageEvent::Pointer(pointer)));
        browser.input(&PageInput::new(
            view,
            PageEvent::Key(KeyEvent::pressed("a")),
        ));
        browser.input(&PageInput::new(view, PageEvent::Text("a".to_owned())));
        let preedit = ImeEvent::preedit_at("こ", 1);
        let commit = ImeEvent::commit("こんにちは");
        browser.input(&PageInput::new(view, PageEvent::Ime(preedit.clone())));
        browser.input(&PageInput::new(view, PageEvent::Ime(commit.clone())));
        browser.input(&PageInput::new(view, PageEvent::Ime(ImeEvent::Cancelled)));
        let modified_wheel = WheelEvent::new(0, 1).with_modifiers(Modifiers::new().with_control());
        browser.input(&PageInput::new(view, PageEvent::Wheel(modified_wheel)));
        browser.input(&PageInput::new(
            view,
            PageEvent::Scroll(ScrollEvent::changed(0.0, 40.0)),
        ));
        let record = engine.record();
        let inputs: Vec<&Input> = record.inputs().collect();
        assert_eq!(
            inputs,
            vec![
                &Input::Pointer(pointer),
                &Input::Key(KeyEvent::pressed("a")),
                &Input::Text("a".to_owned()),
                &Input::Ime(preedit),
                &Input::Ime(commit),
                &Input::Ime(ImeEvent::Cancelled),
                &Input::Wheel(modified_wheel),
                &Input::Scroll(ScrollEvent::changed(0.0, 40.0)),
            ],
            "every event reached the view's engine, in the order it was sent"
        );
    }

    /// The scroll events the double has received, in arrival order.
    fn scroll_inputs(engine: &MockEngine) -> Vec<ScrollEvent> {
        engine
            .record()
            .inputs()
            .filter_map(|input| match input {
                Input::Scroll(event) => Some(*event),
                _ => None,
            })
            .collect()
    }

    #[test]
    fn an_unmodified_wheel_is_eased_over_the_frame_clock() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.create().expect("the double can attach a view");
        let view = ViewId::new(1);
        browser.input(&PageInput::new(
            view,
            PageEvent::Wheel(WheelEvent::new(0, 1)),
        ));
        assert!(
            scroll_inputs(&engine).is_empty(),
            "an unmodified notch waits for the frame clock instead of jumping"
        );
        browser.tick();
        assert_eq!(
            scroll_inputs(&engine),
            vec![ScrollEvent::changed(0.0, 22.0)],
            "the first frame takes the eased share of the eighty-point notch"
        );
        for _ in 0..64 {
            browser.tick();
        }
        let steps = scroll_inputs(&engine);
        assert!(steps.len() > 3, "the notch arrives in several eased steps");
        assert!(
            steps
                .iter()
                .all(|step| step.delta_y > 0.0 && step.delta_x == 0.0),
            "every step moves down only: {steps:?}"
        );
        let total: f64 = steps.iter().map(|step| step.delta_y).sum();
        assert_eq!(total, 80.0, "the eased steps add up to one whole notch");
        let count = steps.len();
        browser.tick();
        assert_eq!(
            scroll_inputs(&engine).len(),
            count,
            "once the notch has settled, the frame clock sends nothing more"
        );
    }

    #[test]
    fn a_scroll_command_is_accepted_then_eased_by_the_frame_clock() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.create().expect("the double can attach a view");
        let mut events = Vec::new();
        let answer = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "scroll",
                    "arguments": { "deltaX": 0, "deltaY": 720 }
                }),
                &mut events,
            )
            .expect("the scroll command is accepted");
        assert_eq!(answer, json!({}), "scroll answers with the empty object");
        assert!(events.is_empty(), "scroll produces no immediate event");
        assert!(
            scroll_inputs(&engine).is_empty(),
            "the command queues the move for the next frame"
        );
        browser.tick();
        assert_eq!(
            scroll_inputs(&engine),
            vec![ScrollEvent::changed(0.0, 72.0)],
            "a page step starts with the capped first frame"
        );
        for _ in 0..64 {
            browser.tick();
        }
        let steps = scroll_inputs(&engine);
        let total: f64 = steps.iter().map(|step| step.delta_y).sum();
        assert_eq!(
            total, 720.0,
            "the page step adds up to 90% of an 800px pane"
        );
        assert!(
            steps
                .iter()
                .all(|step| step.delta_y > 0.0 && step.delta_y <= 72.0),
            "no single frame moves more than the cap: {steps:?}"
        );
    }

    #[test]
    fn a_scroll_command_refuses_a_missing_or_out_of_range_axis() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.create().expect("the double can attach a view");
        let cases = [
            (json!({ "deltaX": 0 }), "deltaY"),
            (json!({ "deltaX": "left", "deltaY": 10 }), "deltaX"),
            (json!({ "deltaX": 0, "deltaY": 100_001 }), "deltaY"),
        ];
        for (arguments, field) in cases {
            let error = browser
                .command(
                    &json!({ "view": "v1", "command": "scroll", "arguments": arguments }),
                    &mut Vec::new(),
                )
                .expect_err("the malformed scroll is refused");
            assert_eq!(error.kind, ErrorKind::Malformed);
            assert_eq!(error.reason.as_deref(), Some(field));
            assert!(error.message.contains("scroll"), "got {error:?}");
        }
        for _ in 0..4 {
            browser.tick();
        }
        assert!(
            scroll_inputs(&engine).is_empty(),
            "a refused scroll queues no motion"
        );
    }

    #[test]
    fn a_navigation_drops_a_scroll_that_belonged_to_the_old_page() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.create().expect("the double can attach a view");
        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Wheel(WheelEvent::new(0, 1)),
        ));
        browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "navigate",
                    "arguments": { "url": "https://example.org/next" }
                }),
                &mut Vec::new(),
            )
            .expect("the mock navigates");
        for _ in 0..8 {
            browser.tick();
        }
        assert!(
            scroll_inputs(&engine).is_empty(),
            "the new page does not inherit the old page's scroll"
        );
    }

    #[test]
    fn the_frame_clock_delivers_a_title_the_core_has_not_asked_for() {
        // The ticker drains the engine as well as painting: a page that renames itself
        // while it is typed into must reach the mode line at once, and the event must wait
        // for the core instead of being dropped with the tick (ADR-045).  This is the bug
        // the end-to-end run found, which is why it has a test of its own.
        use std::cell::RefCell;
        use std::rc::Rc;

        let engine = double();
        let states: Rc<RefCell<Vec<anansi_chrome::WindowState>>> =
            Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(engine.clone()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        browser.create().expect("the double can attach a view");
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 1280, 800] }),
            )
            .expect("the core places the view it created");
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": true }),
            )
            .expect("a well-formed view.focus is applied");
        // A mode line is drawn from the three facts a view has, so the view has been
        // somewhere: a title is only a mode line once there is a page it belongs to.
        browser.views[0].url = Some("https://example.org/".to_owned());
        browser.views[0].load = Some(LoadState::Finished);
        let told = states.borrow().len();
        engine.emit(anansi_view::ViewEvent::TitleChanged {
            view: ViewId::new(1),
            title: "typed".to_owned(),
        });
        browser.tick();
        assert_eq!(
            browser.views[0].title, "typed",
            "the tick took the engine's title, not only its frames"
        );
        assert_eq!(
            states.borrow().len(),
            told + 1,
            "the window was told again, because the mode line changed"
        );
        let line = states.borrow().last().cloned().expect("a window was told");
        assert!(
            line.chrome()
                .mode_line_spans()
                .iter()
                .any(|span| span.text().contains("typed")),
            "the mode line the window draws says the new title"
        );

        let mut events = Vec::new();
        browser
            .collect("v1", &mut events)
            .expect("the view is open, so its events are collected");
        assert_eq!(
            events.len(),
            1,
            "the event the tick drained waited for the core"
        );
        assert_eq!(events[0].name, EventName::ViewTitleChanged);
        assert_eq!(events[0].payload["title"], "typed");
    }

    #[test]
    fn suspending_a_view_releases_its_surface_and_resume_rebuilds_the_same_handle() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.create().expect("the double can attach a view");
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 640, 400] }),
            )
            .expect("a well-formed view.show is applied");
        browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": true }),
            )
            .expect("a well-formed view.focus is applied");
        let rect = browser.view_rect("v1").expect("the view exists");

        browser
            .apply_event(EventName::ViewSuspend, &json!({ "view": "v1" }))
            .expect("the host releases the view");
        assert_eq!(browser.view_suspended("v1"), Some(true));
        assert_eq!(browser.view_visible("v1"), Some(false));
        assert_eq!(
            browser.view_rect("v1"),
            Some(rect),
            "the handle keeps the rectangle the core placed it at"
        );
        let refusal = browser
            .command(
                &json!({ "view": "v1", "command": "navigate", "arguments": { "url": "https://example.org/" } }),
                &mut Vec::new(),
            )
            .expect_err("a suspended view has no engine to command");
        assert_eq!(refusal.kind, ErrorKind::CapabilityMissing);
        assert_eq!(refusal.reason.as_deref(), Some("suspended"));
        let refusal = browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 640, 400] }),
            )
            .expect_err("a suspended view cannot be shown before it is resumed");
        assert_eq!(refusal.kind, ErrorKind::CapabilityMissing);
        assert_eq!(refusal.reason.as_deref(), Some("suspended"));
        assert!(refusal.message.contains("view.resume"), "got {refusal:?}");
        let refusal = browser
            .apply_event(
                EventName::ViewFocus,
                &json!({ "view": "v1", "focused": true }),
            )
            .expect_err("a suspended view has no engine to focus");
        assert_eq!(refusal.kind, ErrorKind::CapabilityMissing);
        assert_eq!(refusal.reason.as_deref(), Some("suspended"));

        browser
            .apply_event(EventName::ViewResume, &json!({ "view": "v1" }))
            .expect("the host rebuilds the view under its handle");
        assert_eq!(browser.view_suspended("v1"), Some(false));
        assert_eq!(browser.view_count(), 1, "resume did not mint a second view");
        browser
            .apply_event(
                EventName::ViewShow,
                &json!({ "view": "v1", "rect": [0, 0, 640, 400] }),
            )
            .expect("the resumed view is placed again");
        assert_eq!(browser.view_visible("v1"), Some(true));
        browser
            .command(
                &json!({ "view": "v1", "command": "navigate", "arguments": { "url": "https://example.org/" } }),
                &mut Vec::new(),
            )
            .expect("the rebuilt view takes commands");
        assert!(
            engine.record().entries().contains(&Received::Navigated {
                view: ViewId::new(1),
                url: "https://example.org/".to_owned(),
            }),
            "the navigation reached the rebuilt engine"
        );
    }

    #[test]
    fn input_for_a_view_that_is_gone_is_dropped_in_silence() {
        // A click can be in flight when its view closes: that is a lost race, not an
        // error a user should meet, so it reaches no engine and says nothing.
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.create().expect("the double can attach a view");
        browser.input(&PageInput::new(
            ViewId::new(99),
            PageEvent::Text("gone".to_owned()),
        ));
        assert_eq!(
            engine.record().inputs().count(),
            0,
            "an event for a view this host does not have reaches no engine"
        );
    }

    #[test]
    fn a_download_reaches_the_core_through_the_frame_clock_with_no_view_open() {
        // A download belongs to the session, not to a pane: this host has no view at
        // all, and the report still crosses on the tick the serving loop drains
        // (M4-09).  The name proves the page's suggestion was made safe on the way.
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        let id = engine.download(
            "https://example.org/report.pdf",
            "../../report.pdf",
            Some(100),
        );

        browser.tick();
        let started = browser.take_events();
        let progress = started
            .iter()
            .find(|event| event.name == EventName::DownloadProgress)
            .expect("the start of a download is a progress event");
        assert_eq!(progress.payload["download"], id);
        assert_eq!(progress.payload["name"], "report.pdf");
        assert_eq!(progress.payload["received"], 0);
        assert_eq!(progress.payload["total"], 100);
        assert_eq!(
            progress.payload["url"], "https://example.org/report.pdf",
            "the row says what the file is"
        );
        assert_eq!(
            progress.payload.get("event"),
            None,
            "the payload is the fields; the encoder writes the event name"
        );
        assert!(
            progress.payload["path"]
                .as_str()
                .is_some_and(|path| path.ends_with("report.pdf")),
            "the path is the safe name under the download directory"
        );

        engine
            .download_progress(&id, 40)
            .expect("the mock moves the download");
        browser.tick();
        let moved = browser.take_events();
        assert_eq!(
            moved.len(),
            1,
            "a progress report with nothing else to say is one event"
        );
        assert_eq!(moved[0].payload["received"], 40);

        engine
            .finish_download(&id)
            .expect("the mock ends the download");
        browser.tick();
        let ended = browser.take_events();
        assert_eq!(ended.len(), 1, "one download ends once");
        assert_eq!(ended[0].name, EventName::DownloadFinished);
        assert_eq!(ended[0].payload["status"], "completed");
        assert_eq!(
            browser.downloads().get(&id).map(|update| update.status()),
            Some(anansi_view::DownloadStatus::Completed),
            "the table holds the end it reported"
        );
    }

    #[test]
    fn cancelling_a_download_asks_the_engine_and_reports_the_end_it_gives() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        let id = engine.download("https://example.org/big.iso", "big.iso", None);
        browser.tick();
        let _ = browser.take_events();

        browser
            .download_cancel(&json!({ "download": id }))
            .expect("a running download can be cancelled");
        browser.tick();
        let ended = browser.take_events();
        assert_eq!(ended.len(), 1, "the cancellation produced one report");
        assert_eq!(ended[0].name, EventName::DownloadFinished);
        assert_eq!(ended[0].payload["status"], "cancelled");
        assert!(
            ended[0].payload["reason"]
                .as_str()
                .is_some_and(|reason| reason.contains("cancel")),
            "the report says who stopped it: {}",
            ended[0].payload["reason"]
        );

        // A second cancel of a download that ended is the same answer and no report,
        // and an id this host never saw is refused by name.
        browser
            .download_cancel(&json!({ "download": id }))
            .expect("cancelling a download that ended is still what the caller wanted");
        browser.tick();
        assert!(browser.take_events().is_empty());
        let unknown = browser
            .download_cancel(&json!({ "download": "d9" }))
            .expect_err("no download d9 exists");
        assert_eq!(unknown.kind, ErrorKind::Malformed);
        assert_eq!(unknown.reason.as_deref(), Some("download"));
        assert!(unknown.message.contains("no download called d9"));
    }

    #[test]
    fn opening_and_revealing_a_finished_download_run_the_opener_on_its_file() {
        // The mock's paths are under a fixed root and nothing writes them, so this test
        // writes the file: the browser's half is the check that a whole file is opened
        // and a missing one is named, and `/bin/true` is the desktop that says yes.
        let root = std::path::Path::new(anansi_engine_mock::MOCK_DOWNLOAD_ROOT).join("d1");
        let file = root.join("report.pdf");
        let _ = std::fs::remove_dir_all(anansi_engine_mock::MOCK_DOWNLOAD_ROOT);
        std::fs::create_dir_all(&root).expect("the test download directory is creatable");
        std::fs::write(&file, b"a whole file").expect("the test file is writable");

        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine.clone()), None, None);
        browser.set_download_opener("/bin/true");
        let id = engine.download("https://example.org/report.pdf", "report.pdf", Some(11));
        browser.tick();
        let _ = browser.take_events();

        let running = browser
            .download_open(&json!({ "download": id }))
            .expect_err("a running download has nothing to open");
        assert_eq!(running.kind, ErrorKind::Malformed);
        assert!(running.message.contains("still being written"));

        engine
            .finish_download(&id)
            .expect("the mock ends the download");
        browser.tick();
        let _ = browser.take_events();
        browser
            .download_open(&json!({ "download": id }))
            .expect("a whole file is opened");
        browser
            .download_reveal(&json!({ "download": id }))
            .expect("and its directory is shown");

        browser.set_download_opener("/bin/false");
        let refused = browser
            .download_open(&json!({ "download": id }))
            .expect_err("an opener that refuses is a named capability failure");
        assert_eq!(refused.kind, ErrorKind::CapabilityMissing);
        assert_eq!(refused.reason.as_deref(), Some("download.open"));

        let _ = std::fs::remove_dir_all(anansi_engine_mock::MOCK_DOWNLOAD_ROOT);
    }

    #[test]
    fn save_page_checks_the_format_and_suffix_before_it_asks_the_engine() {
        let engine = double();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        browser.create().expect("the double can attach a view");
        let mut events = Vec::new();

        let bad_kind = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "save-page",
                    "arguments": { "kind": "png", "path": "/tmp/page.png" }
                }),
                &mut events,
            )
            .expect_err("png is not one of the two writers");
        assert_eq!(bad_kind.kind, ErrorKind::Malformed);
        assert_eq!(bad_kind.reason.as_deref(), Some("kind"));

        let bad_path = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "save-page",
                    "arguments": { "kind": "pdf", "path": "/tmp/page.txt" }
                }),
                &mut events,
            )
            .expect_err("a PDF cannot be named .txt");
        assert_eq!(bad_path.kind, ErrorKind::Malformed);
        assert_eq!(bad_path.reason.as_deref(), Some("path"));

        let double = browser
            .command(
                &json!({
                    "view": "v1",
                    "command": "save-page",
                    "arguments": { "kind": "pdf", "path": "/tmp/page.pdf" }
                }),
                &mut events,
            )
            .expect_err("the scripted double has no page to write");
        assert_eq!(double.kind, ErrorKind::CapabilityMissing);
        assert_eq!(double.reason.as_deref(), Some("save-page"));
        assert!(
            double
                .message
                .contains("scripted double has no page to save"),
            "the refusal names the engine, got {double}"
        );
    }

    #[test]
    fn the_window_is_told_which_chords_the_core_claims_and_the_prefix_changes_them() {
        use std::cell::RefCell;
        use std::rc::Rc;

        use anansi_chrome::WindowState;

        let states: Rc<RefCell<Vec<WindowState>>> = Rc::new(RefCell::new(Vec::new()));
        let seen = Rc::clone(&states);
        let mut browser = Browser::with_sink(
            Engines::Mock(double()),
            Some(Box::new(move |state| seen.borrow_mut().push(state))),
            None,
        );
        browser.create().expect("the double attaches a view");
        let latest = |states: &Rc<RefCell<Vec<WindowState>>>| {
            states
                .borrow()
                .last()
                .cloned()
                .expect("the window has a state")
        };
        assert!(
            latest(&states).claims().is_empty(),
            "with no compiled keymap the core claims nothing and every key is the page's"
        );

        browser
            .apply_event(
                EventName::KeymapChanged,
                &json!({
                    "event": "keymap.changed",
                    "mode": "normal",
                    "bindings": {
                        "g": "reload",
                        "C-x C-c": "quit",
                        "C-x C-f": "open",
                        "C-x t o": "tab-next"
                    },
                    "prefixes": ["C-x", "C-x t"],
                    "passthrough": [],
                    "leader": "ESC",
                    "which-key": { "enabled": true, "delay-ms": 0 }
                }),
            )
            .expect("the keymap is applied");
        let claimed = latest(&states).claims().clone();
        assert!(claimed.claims("g"), "a bound letter is claimed");
        assert!(claimed.claims("C-x"), "a prefix's first chord is claimed");
        assert!(claimed.claims("ESC"), "the leader is claimed");
        assert!(!claimed.claims("t"), "an unbound letter is the page's");
        assert!(!claimed.is_all());

        let control_x = KeyEvent::pressed("x").with_modifiers(Modifiers::NONE.with_control());
        browser.input(&PageInput::new(ViewId::new(1), PageEvent::Key(control_x)));
        let pending = latest(&states).claims().clone();
        assert!(pending.claims("C-c") && pending.claims("C-f"));
        assert!(
            pending.claims("t"),
            "the next chord of a longer prefix is claimed"
        );
        assert!(pending.claims("ESC"));
        assert!(
            !pending.claims("g"),
            "with C-x pending g does not complete a sequence, so it is the page's"
        );

        browser.input(&PageInput::new(
            ViewId::new(1),
            PageEvent::Key(KeyEvent::pressed("ESC")),
        ));
        let cleared = latest(&states).claims().clone();
        assert!(cleared.claims("g") && !cleared.claims("t"));

        browser
            .apply_event(
                EventName::Prompt,
                &json!({
                    "event": "prompt",
                    "title": "Open URL",
                    "input": "",
                    "selected": 0,
                    "rows": []
                }),
            )
            .expect("a prompt opens");
        assert!(
            latest(&states).claims().is_all(),
            "a prompt owns every key, so the input method must compose none"
        );
        browser
            .apply_event(EventName::PromptClose, &json!({}))
            .expect("the prompt closes");
        assert!(!latest(&states).claims().is_all());
    }

    #[test]
    fn a_display_change_rescales_every_view_and_keeps_the_monitors() {
        use anansi_chrome::{DisplayInfo, Monitor};

        let engine = double();
        let control = engine.clone();
        let mut browser = Browser::with_sink(Engines::Mock(engine), None, None);
        browser.create().expect("the double attaches a view");
        assert_eq!(
            browser.display().effective_scale(),
            1.0,
            "a host with no window yet presents at one"
        );
        let left = Monitor {
            connector: "DP-1".to_owned(),
            model: String::new(),
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
            scale: 1.0,
            primary: true,
        };
        let right = Monitor {
            connector: "DP-2".to_owned(),
            model: String::new(),
            x: 1920,
            y: 0,
            width: 2560,
            height: 1440,
            scale: 1.5,
            primary: false,
        };
        let info = DisplayInfo::new(1.5, vec![left, right]);
        browser.display_changed(info.clone());
        assert_eq!(browser.display(), &info);
        let scales = |control: &MockEngine| -> Vec<f32> {
            control
                .record()
                .entries()
                .iter()
                .filter_map(|entry| match entry {
                    Received::RectChanged { view, scale, .. } if *view == ViewId::new(1) => {
                        Some(scale.get())
                    }
                    _ => None,
                })
                .collect()
        };
        assert_eq!(
            scales(&control).last().copied(),
            Some(1.5),
            "every view is told the surface's new scale"
        );
        assert_eq!(
            browser
                .display()
                .scale_for(Rect::new(2000, 100, Size::new(800, 600))),
            1.5,
            "a rectangle on the second monitor reads that monitor's scale"
        );
        assert_eq!(
            browser
                .display()
                .scale_for(Rect::new(100, 100, Size::new(800, 600))),
            1.0,
            "a rectangle on the first monitor reads its own"
        );

        let before = scales(&control).len();
        browser.display_changed(info);
        assert_eq!(
            scales(&control).len(),
            before,
            "the same display is not a rescale"
        );
        browser.display_changed(DisplayInfo::new(0.0, Vec::new()));
        assert_eq!(
            scales(&control).last().copied(),
            Some(1.0),
            "a scale that is not a display falls back to one"
        );
    }
}
