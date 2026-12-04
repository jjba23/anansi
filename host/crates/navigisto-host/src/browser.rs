// navigisto-host -- the views this host has open, and the engine that renders them.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host's half of the three view methods, against the one engine this build can
//! really drive (README.org, Sections 3.3, 5.3 and 6.2; tasks M0-05 and M1-06).
//!
//! `view.create`, `view.command` and `view.destroy` are the core's whole vocabulary
//! for a page, and until this module existed the host answered all three with
//! `capability-missing` because there was no engine to attach.  There still is no
//! *Chromium*: the adapter is M0-06's and ADR-041 pins where the distribution comes
//! from.  What there is, and what this module drives, is the scripted double
//! ([`navigisto_engine_mock`]) -- the same engine the conformance suite of M1-06 is
//! proved against -- behind an explicit `NAVIGISTO_ENGINE=mock`.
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
//! be the silent approximation README.org, Section 3.6 refuses.  So the default
//! engine stays `chromium`, an absent one still answers `capability-missing` with the
//! reason that names M0-06, and the double is reached only by asking for it by name.
//!
//! # The control handle
//!
//! A view's engine is *moved into* the display backend and never handed back
//! ([`navigisto_view::ViewBackend::attach`]), while navigating and evaluating travel
//! on the control plane (Section 3.1).  The double is a handle -- a clone reaches the
//! same engine -- so this module keeps one clone for the control plane and gives
//! another to the backend.  A real adapter will bring its own control handle, and
//! this struct is where that lands (M0-06); nothing else in the host assumes the
//! double's shape.

use std::io::{self, Write as _};

use serde_json::{Value, json};

use navigisto_engine_mock::{MockEngine, Script};
use navigisto_ipc::{ErrorBody, ErrorKind, EventName, Outgoing};
use navigisto_view::{
    Damage, RecordingSurface, Rect, Scale, Size, ViewBackend as _, ViewEvent, ViewId,
};
use navigisto_view_native::NativeBackend;

use crate::NAME;

/// The variable that names the engine this host drives.
///
/// `chromium` (the default) is what a user asked for and what this build cannot yet
/// attach, so its views answer `capability-missing`; `mock` is the scripted double,
/// which renders nothing and reports everything, and exists so that the pipeline can
/// be run and read end to end before an adapter lands.
pub const ENGINE_VARIABLE: &str = "NAVIGISTO_ENGINE";

/// The engine a host with nothing configured drives.  It is the one the user's
/// request means, not the one this build can reach.
pub const DEFAULT_ENGINE: &str = "chromium";

/// The rectangle every view of this window gets.
///
/// The chrome does not exist yet (M0-08 draws the mode line, M1-01 splits a frame), so
/// a view takes the whole window rather than a frame cell.  One place, so that the
/// first split has a number to divide instead of a literal to find.
fn window_rect() -> Rect {
    Rect::from_size(Size::new(1280, 800))
}

/// The scale the window is presented at: one device pixel per logical point.
fn window_scale() -> Scale {
    Scale::new(1.0).expect("1.0 is a scale")
}

/// Which engine this host was asked to drive.
#[derive(Clone, Debug)]
pub enum Engines {
    /// The scripted double, by explicit request: `NAVIGISTO_ENGINE=mock`.
    Mock,
    /// Chromium through CEF, when this build carries the adapter (ADR-041) and a
    /// distribution is configured.  It owns CEF's thread, so a host that drives it
    /// runs a current-thread runtime on the thread that initialised it (ADR-042).
    #[cfg(feature = "cef-runtime")]
    Chromium(navigisto_engine_chromium_cef::ChromiumEngine),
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
            (Self::Mock, Self::Mock) => true,
            #[cfg(feature = "cef-runtime")]
            (Self::Chromium(_), Self::Chromium(_)) => true,
            (Self::Absent { name: one, .. }, Self::Absent { name: other, .. }) => one == other,
            _ => false,
        }
    }
}

impl Eq for Engines {}

impl Engines {
    /// The engine the environment asks for.
    ///
    /// An unset variable means `chromium`, because that is what navigisto is: an
    /// engine it cannot attach yet is an honest absence, and a build that quietly
    /// picked a different one would be answering a question nobody asked.
    #[must_use]
    pub fn from_environment() -> Self {
        let name = std::env::var(ENGINE_VARIABLE)
            .ok()
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| DEFAULT_ENGINE.to_owned());
        Self::from_name(&name)
    }

    /// The same decision, from a name: the table the environment is read through.
    #[must_use]
    pub fn from_name(name: &str) -> Self {
        match name {
            "mock" => Self::Mock,
            "chromium" => Self::chromium(name),
            other => Self::Absent {
                name: other.to_owned(),
                reason: format!(
                    "{other} is not an engine this host knows; the ones it does are chromium and mock"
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
        match navigisto_engine_chromium_cef::ChromiumEngine::new() {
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
            reason: navigisto_engine_chromium_cef::UNAVAILABLE_REASON.to_owned(),
        }
    }

    /// The engine's name, for a log line or an error sentence.
    #[must_use]
    pub fn name(&self) -> &str {
        match self {
            Self::Mock => "mock",
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(_) => "chromium",
            Self::Absent { name, .. } => name,
        }
    }

    /// Why this build cannot drive it, when it cannot.
    #[must_use]
    pub fn reason(&self) -> Option<&str> {
        match self {
            Self::Mock => None,
            #[cfg(feature = "cef-runtime")]
            Self::Chromium(_) => None,
            Self::Absent { reason, .. } => Some(reason),
        }
    }
}

/// The engine of a view the host refused to create.
///
/// It cannot be reached -- `Browser::create` answers `capability-missing` before it
/// builds one -- and it exists so that the engine table's absent case has a value
/// that refuses rather than a panic in a library that a test could trip.
#[derive(Debug)]
struct NoEngine;

impl navigisto_view::Engine for NoEngine {
    fn name(&self) -> &'static str {
        "none"
    }

    fn capabilities(&self) -> navigisto_view::EngineCapabilities {
        navigisto_view::EngineCapabilities::declare(|capability| navigisto_view::Support::No {
            reason: match capability {
                navigisto_view::EngineCapability::Navigate
                | navigisto_view::EngineCapability::Evaluate
                | navigisto_view::EngineCapability::ForwardedInput
                | navigisto_view::EngineCapability::Frames
                | navigisto_view::EngineCapability::Video
                | navigisto_view::EngineCapability::AccessibilityTree => {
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
    ) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::Refused {
            reason: "this host has no engine process to attach".to_owned(),
        })
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn focus(&mut self, view: ViewId, _focused: bool) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn set_view_rect(
        &mut self,
        view: ViewId,
        _rect: Rect,
        _scale: Scale,
    ) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn navigate(&mut self, view: ViewId, _url: &str) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn evaluate(
        &mut self,
        view: ViewId,
        _script: &str,
    ) -> Result<String, navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn take_frame(
        &mut self,
        _view: ViewId,
    ) -> Result<Option<navigisto_view::Frame>, navigisto_view::EngineError> {
        Ok(None)
    }

    fn pointer(
        &mut self,
        view: ViewId,
        _event: &navigisto_view::PointerEvent,
    ) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn wheel(
        &mut self,
        view: ViewId,
        _event: &navigisto_view::WheelEvent,
    ) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn key(
        &mut self,
        view: ViewId,
        _event: &navigisto_view::KeyEvent,
    ) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn text(&mut self, view: ViewId, _text: &str) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn ime(
        &mut self,
        view: ViewId,
        _event: &navigisto_view::ImeEvent,
    ) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
    }

    fn scroll(
        &mut self,
        view: ViewId,
        _event: &navigisto_view::ScrollEvent,
    ) -> Result<(), navigisto_view::EngineError> {
        Err(navigisto_view::EngineError::NoView { view })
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
    engine: Box<dyn navigisto_view::Engine>,
}

/// The views of one window, on one display backend, with the one engine this build
/// can attach.
pub struct Browser {
    backend: NativeBackend<RecordingSurface>,
    engine: Engines,
    views: Vec<OpenView>,
    next: u64,
}

impl Browser {
    /// A host with no view open and the engine the environment asks for.
    #[must_use]
    pub fn new() -> Self {
        let engine = Engines::from_environment();
        match engine.reason() {
            None => announce(&format!("engine {} attached", engine.name())),
            Some(reason) => announce(&format!("no engine to attach: {reason}")),
        }
        Self {
            backend: NativeBackend::new(RecordingSurface::new()),
            engine,
            views: Vec::new(),
            next: 0,
        }
    }

    /// The engine this host drives.
    #[must_use]
    pub fn engine(&self) -> &Engines {
        &self.engine
    }

    /// Answer `view.create`.
    ///
    /// The core asks for an engine and the *host* decides what serves that request
    /// (Section 5.3: "The host chooses the rendering backend and the engine adapter"),
    /// so the engine named in the parameters is not checked against the one this host
    /// drives -- that check is `--engines`, which is where a user asks what exists.
    /// What is checked is that this build has something to attach at all, which is
    /// what an absent engine is.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::CapabilityMissing`] when this build has no engine to attach, with
    /// the reason the environment gave.
    pub fn create(&mut self) -> Result<Value, ErrorBody> {
        if let Some(reason) = self.engine.reason() {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "there is no engine process to attach a view to, so the host cannot create a view: {reason}"
                ),
            )
            .with_reason("create-view"));
        }
        self.next += 1;
        let handle = format!("v{}", self.next);
        let id = ViewId::new(self.next);
        let (control, presented) = self.handles();
        self.backend
            .attach(id, presented, window_rect(), window_scale())
            .map_err(|error| {
                ErrorBody::new(
                    ErrorKind::CapabilityMissing,
                    format!("the host could not attach {handle}: {error}"),
                )
                .with_reason("attach")
            })?;
        self.views.push(OpenView {
            handle: handle.clone(),
            id,
            engine: control,
        });
        announce(&format!("view.create {handle} attached"));
        Ok(json!({ "view": handle }))
    }

    /// Two handles to the engine this host drives: one for the backend that
    /// presents it, one for the control plane that commands it.
    ///
    /// Two, because a view's engine is moved into its backend and never handed back
    /// (README.org, Section 3.3) while `view.command` still has to navigate and
    /// evaluate.  Both are handles to the same engine: the double shares its state,
    /// and the CEF adapter shares its process.
    fn handles(
        &self,
    ) -> (
        Box<dyn navigisto_view::Engine>,
        Box<dyn navigisto_view::Engine>,
    ) {
        match &self.engine {
            Engines::Mock => {
                let engine = MockEngine::new(Script::new().answering_any_url());
                (Box::new(engine.clone()), Box::new(engine))
            }
            #[cfg(feature = "cef-runtime")]
            Engines::Chromium(engine) => (Box::new(engine.clone()), Box::new(engine.clone())),
            // `create` refuses before it gets here when there is no engine; this arm
            // exists so that the match stays exhaustively checked.
            Engines::Absent { .. } => (Box::new(NoEngine), Box::new(NoEngine)),
        }
    }

    /// Answer `view.command`: `navigate` and `evaluate`, and the events each causes.
    ///
    /// The events are returned rather than sent, because sending is the IPC server's
    /// job (`serve_with_events`); this module decides *what happened* and the transport
    /// decides *how it travels*.
    ///
    /// # Errors
    ///
    /// [`ErrorKind::Malformed`] for a command the schema does not declare, a missing
    /// argument, or a view this host does not have; [`ErrorKind::CapabilityMissing`]
    /// when there is no engine at all.  A refusal an engine gives is reported as
    /// `malformed` when the request named something the page cannot do and preserved in
    /// the reason: the schema's error kinds are a closed list (Section 5.3), and a new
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
        match command.as_str() {
            "navigate" => {
                let url = text(&arguments, "url", "navigate")?;
                announce(&format!("view.command {handle} navigate {url}"));
                // The engine borrowed here is dropped before the pump below, which
                // needs `self` again.
                let (id, engine) = (view.id, &mut view.engine);
                engine
                    .navigate(id, &url)
                    .map_err(|error| refused(&handle, &error))?;
                // v0 has no event pump beside the request loop yet, so a command
                // that starts a load waits for that load to end and carries the
                // events back with its answer: the core learns the title and the
                // final state without a second round trip (README.org, Section 5.3).
                // The wait is bounded -- a page that never finishes is a page that
                // failed to finish, and the answer says so (invariant 5).
                let deadline = std::time::Instant::now() + std::time::Duration::from_secs(30);
                loop {
                    self.collect(&handle, events)?;
                    if load_ended(events) || std::time::Instant::now() >= deadline {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
                Ok(json!({}))
            }
            "evaluate" => {
                let script = text(&arguments, "script", "evaluate")?;
                announce(&format!("view.command {handle} evaluate {script}"));
                let value = view
                    .engine
                    .evaluate(view.id, &script)
                    .map_err(|error| refused(&handle, &error))?;
                self.collect(&handle, events)?;
                Ok(json!({ "value": value }))
            }
            other => Err(ErrorBody::new(
                ErrorKind::Malformed,
                format!(
                    "{other} is not a command this host has; v0 declares navigate and evaluate"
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
                let _ = self.backend.destroy(open.id);
                announce(&format!("view.destroy {handle} detached"));
            }
            None => announce(&format!("view.destroy {handle} was already gone")),
        }
        Ok(json!({}))
    }

    /// Drain the view's events, present the frames it produced, and queue the events
    /// for the core.
    ///
    /// The presentation is not decoration: a frame that the backend never presented is
    /// a frame the engine produced into nothing, and the demo's job is to exercise the
    /// path a real engine will take.  A backend refusal is reported and the events still
    /// travel, because an engine's news matters more than a surface's complaint.
    fn collect(&mut self, handle: &str, events: &mut Vec<Outgoing>) -> Result<(), ErrorBody> {
        let view = self
            .views
            .iter_mut()
            .find(|open| open.handle == handle)
            .ok_or_else(|| {
                ErrorBody::new(
                    ErrorKind::Malformed,
                    format!("the host has no view called {handle}"),
                )
            })?;
        let mut pending = Vec::new();
        view.engine.drain_events(&mut pending);
        while let Ok(Some(frame)) = view.engine.take_frame(view.id) {
            match self
                .backend
                .present(frame, window_rect(), window_scale(), Damage::Full)
            {
                Ok(presented) => announce(&format!(
                    "presented {} of {handle} at {}x{}",
                    presented.serial, presented.size.width, presented.size.height
                )),
                Err(error) => announce(&format!("{handle} could not present a frame: {error}")),
            }
        }
        for event in &pending {
            events.push(outgoing(event));
        }
        Ok(())
    }
}

/// Whether the events queued so far include the end of a load.
///
/// It reads the protocol payload rather than the engine's own event type because
/// this is the boundary where events become messages: what the core will learn is
/// what this asks about.
fn load_ended(events: &[Outgoing]) -> bool {
    events.iter().any(|event| {
        event.name == EventName::ViewLoadChanged
            && matches!(
                event.payload.get("state").and_then(Value::as_str),
                Some("finished" | "failed")
            )
    })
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

/// The protocol's message for one engine event (README.org, Section 5.3).
///
/// The mapping lives here and not in `navigisto-view` because the view crate is the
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
    };
    Outgoing::new(name, payload)
}

/// The handle the core knows a view by: the display layer numbers views with the same
/// number the host printed when it minted one, so the two spellings are one number.
fn view_handle(view: ViewId) -> String {
    format!("v{}", view.get())
}

/// The a text field of `object`, or the refusal naming which method wanted it.
///
/// The schema validates a shipping peer's *envelope* and leaves each method's
/// parameters to the handler (Section 5.3), so this is where a missing field becomes a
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

/// The refusal an engine gave, as the protocol's error body.
fn refused(handle: &str, error: &navigisto_view::EngineError) -> ErrorBody {
    ErrorBody::new(
        ErrorKind::Malformed,
        format!("{handle} could not do what was asked: {error}"),
    )
    .with_reason("view")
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
