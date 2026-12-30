// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host's handle to the engine the window process hosts (ADR-080).
//!
//! A windowed session whose engine is WebKit has its `WebKitWebView` widgets inside the
//! chrome window: the window is the process that owns GTK 4 and its main thread, and a
//! native widget is only a pane a person looks at where that thread is.  The host still
//! decides everything -- the core asks the host and the host answers -- so this module is
//! the host's half of the engine-control wire: a [`WindowEngine`] is an
//! [`anansi_view::Engine`] whose every call is one line to the window and one line back
//! ([`engine_wire`](crate::engine_wire)).
//!
//! # What the host's loop sees
//!
//! Three things, and all of them are the contract's:
//!
//! - a **call** returns when the window's engine accepted it, or the engine's own
//!   refusal.  The window answers one line per call, matched by the call's id, so a
//!   window that stopped answering is a sentence after the deadline and never a hang;
//! - **events** the engine queued arrive pushed, on the reader thread, and
//!   [`Engine::drain_events`](anansi_view::Engine::drain_events) takes what has arrived
//!   without asking for it -- a page that finished loading while the host was busy is
//!   reported on the next tick;
//! - **frames** are none.  The widget paints itself into the pane, so there is no
//!   snapshot, no page surface and no bitmap: `take_frame` answers `None` and the host
//!   draws no page-sourced pixels for the view (ADR-080).
//!
//! # One write end
//!
//! The window's stdin carries two kinds of line now -- the states the host draws and the
//! calls it makes -- and a line is a line: two writers sharing a pipe would eventually
//! put one line's bytes inside another's.  [`SharedStdin`] is the one writer, holding the
//! lock for a whole line and a flush, and both the state pipe's thread and this proxy go
//! through it (ADR-045's rule, applied to the other direction).

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::io::Write;
use std::path::Path;
use std::process::ChildStdin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Mutex, PoisonError};

use anansi_view::KeyEvent as ViewKeyEvent;
use anansi_view::{
    Cursor, DownloadUpdate, Engine, EngineCapabilities, EngineCapabilities as Capabilities,
    EngineError, FindRequest, Frame, ImeEvent, KeyEvent, PointerEvent, ProxyConfig, Rect,
    RequestRule, Scale, ScrollEvent, StorageReport, ViewEvent, ViewId, WheelEvent,
};

use crate::engine_wire::{
    ENGINE_CALL_DEADLINE, ENGINE_PREFIX, ENGINE_WIRE_VERSION, EngineAnswer, EngineCall,
    EngineOutcome, EngineRequest, WireProxy, WireRect, WireRule, WireValue, input_call,
};
use crate::page_input::PageEvent;

/// The name the window is told to host: the only engine that can live in it today.
pub const HOSTED_ENGINE_NAME: &str = "webkit";

/// The engine a window is asked to host.
///
/// It names the engine and what that engine declares it can do.  The capability table is
/// the adapter's own declaration and the host's to hand over: `anansi-chrome` links no
/// engine (invariant 1: the chrome draws chrome), so the one crate that already knows the
/// table passes it at open time instead of the window teaching this one a second copy.
#[derive(Clone, Copy, Debug)]
pub struct HostedEngine {
    /// The engine's name, as `--engine` spells it and as `--engines` reports it.
    pub name: &'static str,
    /// What the engine declares it can do.
    pub capabilities: Capabilities,
}

impl HostedEngine {
    /// WebKit, with the capabilities the adapter declares.
    #[must_use]
    pub const fn webkit(capabilities: Capabilities) -> Self {
        Self {
            name: HOSTED_ENGINE_NAME,
            capabilities,
        }
    }
}

/// The window's stdin, shared by the state pipe and the engine-control wire.
///
/// One lock per line: [`SharedStdin::write_line`] holds it across the whole line and the
/// flush, so a state and a call can never interleave (ADR-045).
pub(crate) struct SharedStdin {
    /// The pipe's write end, or `None` once it has been closed.
    inner: Mutex<Option<ChildStdin>>,
}

impl fmt::Debug for SharedStdin {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter
            .debug_struct("SharedStdin")
            .field("closed", &self.is_closed())
            .finish()
    }
}

impl SharedStdin {
    /// The shared writer around a window's stdin.
    pub(crate) fn new(stdin: ChildStdin) -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(Some(stdin)),
        })
    }

    /// Whether the write end has been closed.
    fn is_closed(&self) -> bool {
        self.inner
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .is_none()
    }

    /// Write `line` and a newline, flushed, holding the lock for both.
    ///
    /// # Errors
    ///
    /// The pipe's own error: a window that is gone.
    pub(crate) fn write_line(&self, line: &str) -> std::io::Result<()> {
        let mut inner = self.inner.lock().unwrap_or_else(PoisonError::into_inner);
        let Some(stdin) = inner.as_mut() else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::BrokenPipe,
                "the window's pipe has been closed",
            ));
        };
        stdin.write_all(line.as_bytes())?;
        stdin.write_all(b"\n")?;
        stdin.flush()
    }
}

/// Where the window's reader thread leaves an engine's answers and events.
///
/// The reader thread is the only thread that reads the window's output, so it is the one
/// that routes an `engine` line to the call waiting for it and an `engine-event` line to
/// the queue the host drains.  Nothing here waits: an answer nobody is waiting for is
/// dropped, and the events queue is bounded by the engine's own queue (the adapter holds
/// the events until they are taken, and the tick takes them every sixteen milliseconds).
#[derive(Clone, Debug, Default)]
pub(crate) struct EngineWire {
    /// The senders of the calls in flight, by id.
    waiting: Arc<Mutex<HashMap<u64, SyncSender<EngineAnswer>>>>,
    /// The view events the engine queued, oldest first.
    events: Arc<Mutex<VecDeque<ViewEvent>>>,
    /// The download reports the engine queued, oldest first.
    downloads: Arc<Mutex<VecDeque<DownloadUpdate>>>,
    /// Each view's newest pointer shape, as the window pushed it.
    cursors: Arc<Mutex<HashMap<u64, Cursor>>>,
}

impl EngineWire {
    /// Register `sender` as the one call `id` waits on.
    fn wait(&self, id: u64, sender: SyncSender<EngineAnswer>) {
        self.waiting
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(id, sender);
    }

    /// Stop waiting on call `id`.
    fn forget(&self, id: u64) {
        self.waiting
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&id);
    }

    /// Hand one answer to the call waiting for it, if there still is one.
    fn answer(&self, answer: EngineAnswer) {
        let sender = self
            .waiting
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&answer.id);
        if let Some(sender) = sender {
            let _ = sender.try_send(answer);
        }
    }

    /// Queue one event for the host's next drain.
    fn event(&self, event: ViewEvent) {
        self.events
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push_back(event);
    }

    /// Queue one download report for the host's next drain.
    fn download(&self, update: DownloadUpdate) {
        self.downloads
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push_back(update);
    }

    /// Every download report queued since the last take.
    fn take_downloads(&self, out: &mut Vec<DownloadUpdate>) {
        let mut downloads = self
            .downloads
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        out.extend(downloads.drain(..));
    }

    /// Store a view's newest pointer shape.
    fn set_cursor(&self, view: u64, cursor: Cursor) {
        self.cursors
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .insert(view, cursor);
    }

    /// The newest pointer shape reported for `view`, if the window has sent one.
    fn cursor(&self, view: u64) -> Option<Cursor> {
        self.cursors
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&view)
            .copied()
    }

    /// Every event queued since the last take.
    fn take_events(&self, out: &mut Vec<ViewEvent>) -> usize {
        let mut events = self.events.lock().unwrap_or_else(PoisonError::into_inner);
        let count = events.len();
        out.extend(events.drain(..));
        count
    }

    /// The window is gone: every call in flight is answered by the disconnection.
    pub(crate) fn gone(&self) {
        self.waiting
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        // The senders are dropped with the map, so a call waiting on its receiver wakes
        // with `Disconnected` instead of waiting for its deadline.
    }

    /// Read one line of the window's output as engine traffic.
    ///
    /// `false` is `line` is not engine traffic; `true` is it was handled (or reported).
    /// A line this build cannot read is a wire that disagrees with itself, and the reader
    /// says so on stderr rather than letting a call time out with no reason.
    pub(crate) fn route(&self, line: &str) -> bool {
        let Some(parsed) = crate::engine_wire::parse_engine_line(line) else {
            return false;
        };
        match parsed {
            Ok(crate::engine_wire::EngineLine::Answer(answer)) => self.answer(answer),
            Ok(crate::engine_wire::EngineLine::Event(event)) => self.event(event),
            Ok(crate::engine_wire::EngineLine::Download(wire)) => match wire.to_update() {
                Ok(update) => self.download(update),
                Err(problem) => {
                    eprintln!(
                        "anansi-host: dropped a download report it could not read: {problem}"
                    );
                }
            },
            Ok(crate::engine_wire::EngineLine::Cursor(cursor)) => {
                self.set_cursor(cursor.view, Cursor::from_name(&cursor.cursor));
            }
            Err(problem) => {
                eprintln!("anansi-host: dropped an engine line it could not read: {problem}");
            }
        }
        true
    }
}

/// The host's handle to the engine the window process hosts.
///
/// Cloning shares the one connection: the host's engine and every view's handle are the
/// same engine, as they are for an in-process adapter (ADR-045).  Every call writes one
/// request line and waits for the answer with [`ENGINE_CALL_DEADLINE`], so a window that
/// stopped answering is a sentence and not a stuck session.
#[derive(Clone, Debug)]
pub struct WindowEngine {
    /// The engine's name, as the window was asked for it.
    name: &'static str,
    /// What the engine declares it can do.
    capabilities: Capabilities,
    /// The window's one write end.
    writer: Arc<SharedStdin>,
    /// Where the reader thread leaves answers and events.
    wire: EngineWire,
    /// The next call's id.
    next: Arc<AtomicU64>,
}

impl WindowEngine {
    /// The proxy over `writer` and `wire`, for the engine `engine` names.
    pub(crate) fn new(engine: HostedEngine, writer: Arc<SharedStdin>, wire: EngineWire) -> Self {
        Self {
            name: engine.name,
            capabilities: engine.capabilities,
            writer,
            wire,
            next: Arc::new(AtomicU64::new(0)),
        }
    }

    /// Make one call and wait for its answer.
    fn call(&self, call: EngineCall) -> Result<Option<WireValue>, EngineError> {
        let id = self.next.fetch_add(1, Ordering::SeqCst) + 1;
        let (sender, receiver): (SyncSender<EngineAnswer>, Receiver<EngineAnswer>) =
            mpsc::sync_channel(1);
        self.wire.wait(id, sender);
        let request = EngineRequest {
            version: ENGINE_WIRE_VERSION,
            id,
            call,
        };
        let line = match serde_json::to_string(&request) {
            Ok(line) => line,
            Err(error) => {
                self.wire.forget(id);
                return Err(refused(format!(
                    "the engine call could not be written as a line: {error}"
                )));
            }
        };
        if let Err(error) = self.writer.write_line(&format!("{ENGINE_PREFIX}{line}")) {
            self.wire.forget(id);
            return Err(refused(format!(
                "the window hosting the engine could not be asked: {error}"
            )));
        }
        match receiver.recv_timeout(ENGINE_CALL_DEADLINE) {
            Ok(answer) => Self::settle(answer),
            Err(RecvTimeoutError::Timeout) => {
                self.wire.forget(id);
                Err(refused(format!(
                    "the window hosting the engine did not answer within {ENGINE_CALL_DEADLINE:?}"
                )))
            }
            Err(RecvTimeoutError::Disconnected) => Err(refused(
                "the window hosting the engine stopped before it answered",
            )),
        }
    }

    /// One answer, as the contract's result.
    fn settle(answer: EngineAnswer) -> Result<Option<WireValue>, EngineError> {
        match answer.outcome {
            EngineOutcome::Ok { value } => Ok(value),
            EngineOutcome::Err { error } => Err(error.to_error()),
        }
    }

    /// One call that answers with nothing but success.
    fn accepted(&self, call: EngineCall) -> Result<(), EngineError> {
        self.call(call).map(|_| ())
    }

    /// One call that answers with text.
    fn text_answer(&self, call: EngineCall) -> Result<String, EngineError> {
        let value = self.call(call)?;
        match value.as_ref().and_then(WireValue::text) {
            Some(text) => Ok(text.to_owned()),
            None => Err(refused(
                "the window answered the call without the text it asked for",
            )),
        }
    }

    /// Every download report the engine has queued since the last call.
    ///
    /// The window pushes each report as the adapter produces it, so this is a drain of
    /// what has arrived and never a call: the host's frame tick asks every sixteen
    /// milliseconds, and a round trip per tick for an empty queue would be the tick's
    /// whole cost (ADR-080).
    pub fn take_downloads(&mut self) -> Vec<DownloadUpdate> {
        let mut out = Vec::new();
        self.wire.take_downloads(&mut out);
        out
    }

    /// Ask the window's engine to cancel download `id`.
    ///
    /// # Errors
    ///
    /// The engine's own refusal.
    pub fn cancel_download(&mut self, id: &str) -> Result<(), EngineError> {
        self.accepted(EngineCall::CancelDownload {
            download: id.to_owned(),
        })
    }

    /// Save `view` as a PDF or a screenshot.
    ///
    /// # Errors
    ///
    /// The engine's own refusal: a page it cannot snapshot, or a write that failed.
    pub fn save_page(&mut self, view: ViewId, kind: &str, path: &Path) -> Result<(), EngineError> {
        self.accepted(EngineCall::SavePage {
            view: view.get(),
            kind: kind.to_owned(),
            path: path.to_string_lossy().into_owned(),
        })
    }

    /// Whether `view`'s session has Intelligent Tracking Prevention on.
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] for a view the engine does not have.
    pub fn tracking_prevention_enabled(&mut self, view: ViewId) -> Result<bool, EngineError> {
        let value = self.call(EngineCall::TrackingPrevention { view: view.get() })?;
        value
            .as_ref()
            .and_then(WireValue::flag)
            .ok_or_else(|| refused("the window answered without the flag it asked for"))
    }
}

/// A refusal in the engine's own name.
fn refused(reason: impl Into<String>) -> EngineError {
    EngineError::Refused {
        reason: reason.into(),
    }
}

impl Engine for WindowEngine {
    fn name(&self) -> &'static str {
        self.name
    }

    fn capabilities(&self) -> EngineCapabilities {
        self.capabilities
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        self.accepted(EngineCall::Attach {
            view: view.get(),
            rect: WireRect::from(rect),
            scale: f64::from(scale.get()),
        })
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.accepted(EngineCall::Destroy { view: view.get() })
    }

    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), EngineError> {
        self.accepted(EngineCall::Focus {
            view: view.get(),
            focused,
        })
    }

    fn set_view_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        self.accepted(EngineCall::SetViewRect {
            view: view.get(),
            rect: WireRect::from(rect),
            scale: f64::from(scale.get()),
        })
    }

    fn navigate(&mut self, view: ViewId, url: &str) -> Result<(), EngineError> {
        self.accepted(EngineCall::Navigate {
            view: view.get(),
            url: url.to_owned(),
        })
    }

    fn reload(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.accepted(EngineCall::Reload { view: view.get() })
    }

    fn stop(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.accepted(EngineCall::Stop { view: view.get() })
    }

    fn set_zoom(&mut self, view: ViewId, factor: f64) -> Result<(), EngineError> {
        self.accepted(EngineCall::SetZoom {
            view: view.get(),
            factor,
        })
    }

    fn evaluate(&mut self, view: ViewId, script: &str) -> Result<String, EngineError> {
        self.text_answer(EngineCall::Evaluate {
            view: view.get(),
            script: script.to_owned(),
        })
    }

    fn evaluate_within(
        &mut self,
        view: ViewId,
        script: &str,
        within: std::time::Duration,
    ) -> Result<String, EngineError> {
        self.text_answer(EngineCall::EvaluateWithin {
            view: view.get(),
            script: script.to_owned(),
            within_ms: u64::try_from(within.as_millis()).unwrap_or(u64::MAX),
        })
    }

    fn set_preload_scripts(&mut self, view: ViewId, scripts: &[String]) -> Result<(), EngineError> {
        self.accepted(EngineCall::SetPreloadScripts {
            view: view.get(),
            scripts: scripts.to_vec(),
        })
    }

    fn find(&mut self, view: ViewId, request: &FindRequest) -> Result<(), EngineError> {
        self.accepted(EngineCall::Find {
            view: view.get(),
            query: request.query().to_owned(),
            forward: request.is_forward(),
            match_case: request.is_match_case(),
        })
    }

    fn set_intercept_rules(&mut self, rules: &[RequestRule]) -> Result<(), EngineError> {
        self.accepted(EngineCall::SetInterceptRules {
            rules: rules.iter().map(WireRule::from).collect(),
        })
    }

    fn set_proxy(&mut self, view: ViewId, proxy: &ProxyConfig) -> Result<(), EngineError> {
        self.accepted(EngineCall::SetProxy {
            view: view.get(),
            proxy: WireProxy::from(proxy),
        })
    }

    fn clear_storage(&mut self, view: ViewId, origin: &str) -> Result<StorageReport, EngineError> {
        let value = self.call(EngineCall::ClearStorage {
            view: view.get(),
            origin: origin.to_owned(),
        })?;
        value
            .as_ref()
            .and_then(WireValue::storage)
            .ok_or_else(|| refused("the window answered the clear without the counts it asked for"))
    }

    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError> {
        // The widget in the pane paints the page itself: no snapshot, no page surface and
        // no bitmap crosses a file in this shape (ADR-080).
        let _ = view;
        Ok(None)
    }

    fn open_devtools(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.accepted(EngineCall::OpenDevtools { view: view.get() })
    }

    fn accessibility_tree(&mut self, view: ViewId) -> Result<String, EngineError> {
        self.text_answer(EngineCall::AccessibilityTree { view: view.get() })
    }

    fn apply_permission(
        &mut self,
        view: ViewId,
        origin: &str,
        kind: &str,
        allow: bool,
    ) -> Result<(), EngineError> {
        self.accepted(EngineCall::ApplyPermission {
            view: view.get(),
            origin: origin.to_owned(),
            kind: kind.to_owned(),
            allow,
        })
    }

    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), EngineError> {
        self.accepted(input_call(view, PageEvent::Pointer(*event)))
    }

    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), EngineError> {
        self.accepted(input_call(view, PageEvent::Wheel(*event)))
    }

    fn key(&mut self, view: ViewId, event: &ViewKeyEvent) -> Result<(), EngineError> {
        let event: KeyEvent = event.clone();
        self.accepted(input_call(view, PageEvent::Key(event)))
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError> {
        self.accepted(input_call(view, PageEvent::Text(text.to_owned())))
    }

    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), EngineError> {
        self.accepted(input_call(view, PageEvent::Ime(event.clone())))
    }

    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), EngineError> {
        self.accepted(input_call(view, PageEvent::Scroll(*event)))
    }

    fn cursor(&mut self, view: ViewId) -> Option<Cursor> {
        self.wire.cursor(view.get())
    }

    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        self.wire.take_events(out)
    }
}

/// One call made without waiting for its answer, for a test that wants the line.
///
/// It is here so the wire's own tests can check the request a call writes without a
/// window: the proxy's `call` is private and blocking.
#[cfg(test)]
fn request_line(call: EngineCall, id: u64) -> String {
    let request = EngineRequest {
        version: ENGINE_WIRE_VERSION,
        id,
        call,
    };
    format!(
        "{}{}",
        ENGINE_PREFIX,
        serde_json::to_string(&request).expect("a request is serializable")
    )
}

#[cfg(test)]
mod tests {
    //! The proxy's own tests with a stand-in for the window: the answer the reader thread
    //! delivers is what the call returns, a refusal comes back as the engine's own, and a
    //! call nobody answers ends at its deadline with a sentence.

    use std::thread;

    use anansi_view::{DownloadStatus, DownloadUpdate, EngineError, LoadState, ViewEvent, ViewId};

    use super::{EngineWire, WindowEngine, request_line};
    use crate::engine_wire::{
        ENGINE_PREFIX, EngineAnswer, EngineCall, EngineOutcome, EngineRequest, WireError, WireValue,
    };
    use std::sync::mpsc;

    #[test]
    fn a_call_is_one_request_line_with_an_id_and_a_version() {
        let line = request_line(
            EngineCall::Navigate {
                view: 7,
                url: "https://example.org/".to_owned(),
            },
            5,
        );
        let json = line
            .strip_prefix(ENGINE_PREFIX)
            .expect("the line has a prefix");
        let parsed: EngineRequest = serde_json::from_str(json).expect("the line is a request");
        assert_eq!(parsed.id, 5);
        assert_eq!(parsed.version, crate::engine_wire::ENGINE_WIRE_VERSION);
        assert_eq!(
            parsed.call,
            EngineCall::Navigate {
                view: 7,
                url: "https://example.org/".to_owned()
            }
        );
    }

    #[test]
    fn an_answer_the_wire_delivers_is_what_the_call_returns() {
        let wire = EngineWire::default();
        let answer = wire.clone();
        let (sender, receiver) = mpsc::sync_channel::<EngineAnswer>(4);
        wire.wait(1, sender);
        thread::spawn(move || {
            answer.answer(EngineAnswer {
                id: 1,
                outcome: EngineOutcome::Ok {
                    value: Some(WireValue::Text {
                        text: "anansi".to_owned(),
                    }),
                },
            });
        });
        let delivered = receiver.recv_timeout(std::time::Duration::from_secs(2));
        assert_eq!(
            delivered.expect("the answer arrives").id,
            1,
            "the answer is matched by id"
        );
    }

    #[test]
    fn a_refusal_comes_back_as_the_engines_own_error() {
        let answer = EngineAnswer {
            id: 2,
            outcome: EngineOutcome::Err {
                error: WireError::NoView { view: 9 },
            },
        };
        let error = WindowEngine::settle(answer.clone()).expect_err("a refusal is an error");
        assert_eq!(
            error,
            EngineError::NoView {
                view: ViewId::new(9)
            },
            "the contract's own refusal, not a sentence about a wire"
        );
    }

    #[test]
    fn a_window_that_went_away_answers_with_a_disconnection() {
        let wire = EngineWire::default();
        let (sender, receiver) = mpsc::sync_channel::<EngineAnswer>(1);
        wire.wait(3, sender);
        wire.gone();
        assert!(
            receiver.recv().is_err(),
            "a call in flight wakes with a disconnection instead of waiting for its deadline"
        );
    }

    #[test]
    fn events_the_window_pushed_are_drained_without_asking() {
        let wire = EngineWire::default();
        assert!(wire.route(r#"engine-event {"event":"title-changed","view":7,"title":"Example"}"#));
        assert!(wire.route(r#"engine-event {"event":"load-changed","view":7,"state":"finished","url":"https://example.org/"}"#));
        let mut events = Vec::new();
        assert_eq!(wire.take_events(&mut events), 2);
        assert_eq!(
            events,
            vec![
                ViewEvent::TitleChanged {
                    view: ViewId::new(7),
                    title: "Example".to_owned()
                },
                ViewEvent::LoadChanged {
                    view: ViewId::new(7),
                    state: LoadState::Finished,
                    url: "https://example.org/".to_owned(),
                    error: None,
                },
            ],
            "a pushed event is the engine's own event"
        );
        let mut none = Vec::new();
        assert_eq!(
            wire.take_events(&mut none),
            0,
            "a second drain finds nothing it has already given"
        );
    }

    #[test]
    fn a_pushed_download_report_is_drained_without_asking() {
        let wire = EngineWire::default();
        assert!(wire.route(
            r#"engine-download {"id":"d1","url":"https://example.org/manual.pdf","name":"manual.pdf","path":"/tmp/manual.pdf","received":7,"total":7,"status":"completed"}"#
        ));
        let mut downloads = Vec::new();
        wire.take_downloads(&mut downloads);
        assert_eq!(
            downloads,
            vec![
                DownloadUpdate::new("d1", "manual.pdf", "/tmp/manual.pdf")
                    .with_url("https://example.org/manual.pdf")
                    .with_received(7)
                    .with_total(7)
                    .with_status(DownloadStatus::Completed)
            ],
            "an engine-download line is a report the host drains without calling TakeDownloads"
        );
    }

    #[test]
    fn a_line_that_is_not_engine_traffic_is_left_for_the_windows_own_reader() {
        let wire = EngineWire::default();
        assert!(!wire.route("ready"));
        assert!(!wire.route("input {\"kind\":\"text\",\"view\":1,\"text\":\"g\"}"));
    }
}
