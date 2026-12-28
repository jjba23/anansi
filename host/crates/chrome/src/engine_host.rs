// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The window's half of the engine-control wire: the engine the window hosts (ADR-080).
//!
//! The window is the process that owns GTK 4 on its main thread, so it is the only place
//! a native `WebKitWebView` can be the pane a person looks at.  This module is what turns
//! that around: an [`EngineHost`] holds an `anansi_engine_webkit::WebKitEngine` whose
//! views are children of the page area's `gtk::Fixed` -- no off-screen windows, no
//! snapshots, no page surface -- and answers the host's calls ([`crate::engine_wire`]) on
//! the GTK main loop.
//!
//! # What turns the loop
//!
//! The window's own poll timer, and nothing else: the reader thread pushes each request
//! line into a queue the main loop drains, so a request is answered within one poll.  A
//! window that hosts an engine polls faster than one that only draws (the interval is the
//! caller's), because every call the host makes waits for the window to pick it up and a
//! keypress that waited sixteen milliseconds before it was even dispatched would be the
//! latency this shape exists to remove.
//!
//! # What it will not do twice
//!
//! The adapter's synchronous calls pump the default context themselves -- an `evaluate`
//! waits for the page's answer, a print waits for the operation -- so a call made from
//! inside the loop nests one iteration of it.  [`EngineHost::serve`] therefore refuses to
//! re-enter: the timer that fires during a nested pump finds the host busy and returns,
//! which is what keeps one engine call from starting another halfway through.
//!
//! # What crosses back
//!
//! Everything the engine queued: a view event as an `engine-event` line and a download
//! report as an `engine-download` line, pushed after every answer and on every poll.  A
//! page that finished loading while the host was not looking is still reported, and the
//! host's frame tick never has to ask.

use std::cell::Cell;
use std::collections::{HashMap, VecDeque};
use std::rc::Rc;
use std::sync::{Arc, Mutex, PoisonError};

use gtk4 as gtk;

#[cfg(feature = "webkit-runtime")]
use anansi_engine_webkit::WebKitEngine;
use anansi_view::{Cursor, ViewId};
#[cfg(feature = "webkit-runtime")]
use anansi_view::{Engine, EngineError};

#[cfg(feature = "webkit-runtime")]
use crate::engine_wire::{
    CURSOR_PREFIX, DOWNLOAD_PREFIX, EVENT_PREFIX, WireCursor, WireDownload, WireEvent, WireValue,
    find_request, scale_from_wire,
};
use crate::engine_wire::{
    ENGINE_PREFIX, EngineAnswer, EngineCall, EngineOutcome, WireError, parse_request_line,
};
use crate::input::Outbox;
#[cfg(feature = "webkit-runtime")]
use crate::page_input::PageEvent;

/// The requests the reader thread took off the pipe and the main loop has not answered.
///
/// It is a plain queue of lines: the reader is the only producer and the GTK loop the
/// only consumer, and a request is small.  A window that stopped answering grows this
/// queue only while the host keeps calling, and the host stops calling after
/// [`crate::engine_wire::ENGINE_CALL_DEADLINE`]: a host makes one call at a time, so the
/// queue holds that call and whatever a wedged window left behind.
pub(crate) type EngineQueue = Arc<Mutex<VecDeque<String>>>;

/// The window's engine, hosted in the chrome window's page area.
pub(crate) struct EngineHost {
    /// The adapter, with its views as children of the page area.  A build without the
    /// `webkit-runtime` feature has none and refuses to host an engine at all.
    #[cfg(feature = "webkit-runtime")]
    engine: WebKitEngine,
    /// Where the answers and the pushed events go.
    outbox: Rc<Outbox>,
    /// Whether one of the adapter's calls is on the stack: a nested pump must not start a
    /// second call (module documentation).  The window holds a handle to the same cell so
    /// its poll timer can check it without borrowing the host the call already owns.
    busy: Rc<Cell<bool>>,
    /// The views the host has attached, so the poll can ask each one's pointer shape.
    views: Vec<ViewId>,
    /// The last pointer shape pushed for each view, so an unchanged one costs no line.
    cursors: HashMap<ViewId, Cursor>,
}

impl EngineHost {
    /// A WebKit engine hosted in `area`, or the sentence why this machine has none.
    ///
    /// `busy` is the cell the window's own poll reads before it borrows the host: the
    /// adapter's synchronous calls pump the context, and a timer that fires inside that
    /// pump must skip the tick rather than borrow a host that is already in use.
    ///
    /// # Errors
    ///
    /// The adapter's own sentence: no display GTK could open, or a build without the
    /// WebKitGTK runtime.
    pub(crate) fn new(
        area: &gtk::Fixed,
        outbox: Rc<Outbox>,
        busy: Rc<Cell<bool>>,
    ) -> Result<Self, String> {
        #[cfg(feature = "webkit-runtime")]
        {
            let mut engine = WebKitEngine::new().map_err(str::to_owned)?;
            engine.host_in_panes(area);
            Ok(Self {
                engine,
                outbox,
                busy,
                views: Vec::new(),
                cursors: HashMap::new(),
            })
        }
        #[cfg(not(feature = "webkit-runtime"))]
        {
            let _ = (area, outbox, busy);
            Err(anansi_engine_webkit::UNAVAILABLE_REASON.to_owned())
        }
    }

    /// Answer every request the reader queued, in order, and push what the engine queued.
    ///
    /// A call already on the stack is a nested iteration of the loop the adapter pumped
    /// itself: the queue keeps its lines for the outer call's turn.
    pub(crate) fn serve(&mut self, queue: &EngineQueue) {
        if self.busy.get() {
            return;
        }
        self.busy.set(true);
        loop {
            let line = {
                let mut queue = queue.lock().unwrap_or_else(PoisonError::into_inner);
                queue.pop_front()
            };
            let Some(line) = line else {
                break;
            };
            self.answer(&line);
        }
        // Out of the call's turn before the push: a flush is not a call, and the guard
        // that keeps a nested pump from starting one would refuse it here.
        self.busy.set(false);
        self.flush();
    }

    /// Push the events and the download reports the engine queued since the last flush.
    ///
    /// It is called on every poll and after every call, so a page's title, its load state
    /// and a download's progress reach the host on the tick they happened.
    pub(crate) fn flush(&mut self) {
        #[cfg(feature = "webkit-runtime")]
        {
            if self.busy.get() {
                return;
            }
            let mut events = Vec::new();
            self.engine.take_events(&mut events);
            for event in events {
                let wire = WireEvent::from(&event);
                if let Ok(json) = serde_json::to_string(&wire) {
                    let _ = self.outbox.line(&format!("{EVENT_PREFIX}{json}"));
                }
            }
            for update in self.engine.take_downloads() {
                let wire = WireDownload::from(&update);
                if let Ok(json) = serde_json::to_string(&wire) {
                    let _ = self.outbox.line(&format!("{DOWNLOAD_PREFIX}{json}"));
                }
            }
            let views = self.views.clone();
            for view in views {
                let Some(cursor) = self.engine.cursor(view) else {
                    continue;
                };
                if self.cursors.get(&view) == Some(&cursor) {
                    continue;
                }
                let wire = WireCursor {
                    view: view.get(),
                    cursor: cursor.name().to_owned(),
                };
                if let Ok(json) = serde_json::to_string(&wire) {
                    let _ = self.outbox.line(&format!("{CURSOR_PREFIX}{json}"));
                    self.cursors.insert(view, cursor);
                }
            }
        }
        #[cfg(not(feature = "webkit-runtime"))]
        let _ = self;
    }

    /// Show the views in `views` in the pane area and hide the rest (`view.show`/`hide`).
    pub(crate) fn show_only(&mut self, views: &[ViewId]) {
        #[cfg(feature = "webkit-runtime")]
        self.engine.show_only(views);
        #[cfg(not(feature = "webkit-runtime"))]
        let _ = views;
    }

    /// Move the frame's origin inside the page area, so every pane's widget lands where
    /// the page area draws that pane's rectangle.
    pub(crate) fn set_origin(&mut self, x: i32, y: i32) {
        #[cfg(feature = "webkit-runtime")]
        self.engine.set_pane_origin(x, y);
        #[cfg(not(feature = "webkit-runtime"))]
        let _ = (x, y);
    }

    /// Remember the views the host attached or destroyed, so the poll knows whose
    /// pointer shape to ask for.
    fn track(&mut self, call: &EngineCall) {
        match call {
            EngineCall::Attach { view, .. } => {
                let view = ViewId::new(*view);
                if !self.views.contains(&view) {
                    self.views.push(view);
                }
            }
            EngineCall::Destroy { view } => {
                let view = ViewId::new(*view);
                self.views.retain(|known| *known != view);
                self.cursors.remove(&view);
            }
            _ => {}
        }
    }

    /// Answer one request line.
    fn answer(&mut self, line: &str) {
        let request = match parse_request_line(line) {
            Some(Ok(request)) => request,
            Some(Err(problem)) => {
                // A line this build cannot read has no id to answer under, so the host's
                // call ends at its deadline.  Saying so on stderr is what makes it a
                // sentence instead of a silence.
                eprintln!("anansi-window: dropped an engine request it could not read: {problem}");
                return;
            }
            None => return,
        };
        let outcome = self.perform(&request.call);
        self.track(&request.call);
        let answer = EngineAnswer {
            id: request.id,
            outcome,
        };
        if let Ok(json) = serde_json::to_string(&answer) {
            let _ = self.outbox.line(&format!("{ENGINE_PREFIX}{json}"));
        }
    }

    /// Do one call and turn what happened into its answer.
    #[cfg(feature = "webkit-runtime")]
    fn perform(&mut self, call: &EngineCall) -> EngineOutcome {
        match call {
            EngineCall::Attach {
                view, rect, scale, ..
            } => {
                let scale = match scale_from_wire(*scale) {
                    Ok(scale) => scale,
                    Err(reason) => return refused(reason),
                };
                nothing(
                    self.engine
                        .attach(ViewId::new(*view), (*rect).into(), scale),
                )
            }
            EngineCall::SetViewRect {
                view, rect, scale, ..
            } => {
                let scale = match scale_from_wire(*scale) {
                    Ok(scale) => scale,
                    Err(reason) => return refused(reason),
                };
                nothing(
                    self.engine
                        .set_view_rect(ViewId::new(*view), (*rect).into(), scale),
                )
            }
            EngineCall::Destroy { view } => nothing(self.engine.destroy(ViewId::new(*view))),
            EngineCall::Focus { view, focused } => {
                nothing(self.engine.focus(ViewId::new(*view), *focused))
            }
            EngineCall::Navigate { view, url } => {
                nothing(self.engine.navigate(ViewId::new(*view), url))
            }
            EngineCall::Reload { view } => nothing(self.engine.reload(ViewId::new(*view))),
            EngineCall::Stop { view } => nothing(self.engine.stop(ViewId::new(*view))),
            EngineCall::SetZoom { view, factor } => {
                nothing(self.engine.set_zoom(ViewId::new(*view), *factor))
            }
            EngineCall::Evaluate { view, script } => {
                let answer = self.engine.evaluate(ViewId::new(*view), script);
                settled(answer, |text| WireValue::Text { text })
            }
            EngineCall::EvaluateWithin {
                view,
                script,
                within_ms,
            } => {
                let within = std::time::Duration::from_millis(*within_ms);
                let answer = self
                    .engine
                    .evaluate_within(ViewId::new(*view), script, within);
                settled(answer, |text| WireValue::Text { text })
            }
            EngineCall::SetPreloadScripts { view, scripts } => {
                nothing(self.engine.set_preload_scripts(ViewId::new(*view), scripts))
            }
            EngineCall::Find {
                view,
                query,
                forward,
                match_case,
            } => {
                let request = find_request(query, *forward, *match_case);
                nothing(self.engine.find(ViewId::new(*view), &request))
            }
            EngineCall::SetInterceptRules { rules } => {
                let mut parsed = Vec::with_capacity(rules.len());
                for rule in rules {
                    match rule.to_rule() {
                        Ok(rule) => parsed.push(rule),
                        Err(reason) => return refused(reason),
                    }
                }
                nothing(self.engine.set_intercept_rules(&parsed))
            }
            EngineCall::SetProxy { view, proxy } => match proxy.to_proxy() {
                Ok(proxy) => nothing(self.engine.set_proxy(ViewId::new(*view), &proxy)),
                Err(reason) => refused(reason),
            },
            EngineCall::ClearStorage { view, origin } => {
                let answer = self.engine.clear_storage(ViewId::new(*view), origin);
                settled(answer, |report| WireValue::from(&report))
            }
            EngineCall::OpenDevtools { view } => {
                nothing(self.engine.open_devtools(ViewId::new(*view)))
            }
            EngineCall::AccessibilityTree { view } => {
                let answer = self.engine.accessibility_tree(ViewId::new(*view));
                settled(answer, |text| WireValue::Text { text })
            }
            EngineCall::ApplyPermission {
                view,
                origin,
                kind,
                allow,
            } => nothing(
                self.engine
                    .apply_permission(ViewId::new(*view), origin, kind, *allow),
            ),
            EngineCall::Input { input } => {
                let view = input.view();
                let outcome = match input.event() {
                    PageEvent::Pointer(event) => self.engine.pointer(view, event),
                    PageEvent::Wheel(event) => self.engine.wheel(view, event),
                    PageEvent::Key(event) => self.engine.key(view, event),
                    PageEvent::Text(text) => self.engine.text(view, text),
                    PageEvent::Ime(event) => self.engine.ime(view, event),
                    PageEvent::Scroll(event) => self.engine.scroll(view, event),
                };
                nothing(outcome)
            }
            EngineCall::TakeDownloads => {
                let updates = self.engine.take_downloads();
                EngineOutcome::Ok {
                    value: Some(WireValue::Downloads {
                        updates: updates.iter().map(WireDownload::from).collect(),
                    }),
                }
            }
            EngineCall::CancelDownload { download } => {
                nothing(self.engine.cancel_download(download))
            }
            EngineCall::SavePage { view, kind, path } => {
                let view = ViewId::new(*view);
                let path = std::path::Path::new(path);
                let outcome = match kind.as_str() {
                    "pdf" => self.engine.print_pdf(view, path),
                    "screenshot" => self.engine.save_screenshot(view, path),
                    other => Err(EngineError::Refused {
                        reason: format!(
                            "the WebKit adapter has no save format called {other}; use pdf or screenshot"
                        ),
                    }),
                };
                nothing(outcome)
            }
            EngineCall::TrackingPrevention { view } => {
                let answer = self.engine.tracking_prevention_enabled(ViewId::new(*view));
                settled(answer, |value| WireValue::Flag { value })
            }
        }
    }

    /// A build without the adapter answers every call by name.
    #[cfg(not(feature = "webkit-runtime"))]
    fn perform(&mut self, _call: &EngineCall) -> EngineOutcome {
        refused(anansi_engine_webkit::UNAVAILABLE_REASON.to_owned())
    }
}

/// One call's outcome as an answer, with the value a successful call answers with.
///
/// The value is built only on success: a refusal has none to build.
#[cfg(feature = "webkit-runtime")]
fn settled<T>(answer: Result<T, EngineError>, value: impl FnOnce(T) -> WireValue) -> EngineOutcome {
    match answer {
        Ok(answer) => EngineOutcome::Ok {
            value: Some(value(answer)),
        },
        Err(error) => EngineOutcome::Err {
            error: (&error).into(),
        },
    }
}

/// One call's outcome as an answer, for a call that answers nothing but success.
#[cfg(feature = "webkit-runtime")]
fn nothing(answer: Result<(), EngineError>) -> EngineOutcome {
    match answer {
        Ok(()) => EngineOutcome::Ok { value: None },
        Err(error) => EngineOutcome::Err {
            error: (&error).into(),
        },
    }
}

/// A refusal this window builds itself: a scale, a rule, a proxy or a call it cannot
/// perform at all.
fn refused(reason: String) -> EngineOutcome {
    EngineOutcome::Err {
        error: WireError::Refused { reason },
    }
}

#[cfg(all(test, feature = "webkit-runtime"))]
mod tests {
    //! What can be checked without a display: a scale the wire cannot rebuild is a
    //! refusal with a sentence, and a call's answer carries a value only on success.

    use super::{nothing, refused, settled};
    use crate::engine_wire::{EngineOutcome, WireValue};
    use anansi_view::{EngineError, ViewId};

    #[test]
    fn a_scale_that_is_not_a_scale_is_refused_with_a_sentence() {
        let outcome = refused("0 is not a scale".to_owned());
        match outcome {
            EngineOutcome::Err { error } => {
                assert!(error.is_refusal(), "it is the window's own refusal");
            }
            other => panic!("a refusal must be an error: {other:?}"),
        }
    }

    #[test]
    fn a_call_that_answers_nothing_says_so_on_success_and_names_the_engine_on_failure() {
        assert!(matches!(nothing(Ok(())), EngineOutcome::Ok { value: None }));
        match nothing(Err(EngineError::NoView {
            view: ViewId::new(4),
        })) {
            EngineOutcome::Err { error } => assert_eq!(
                error.to_error(),
                EngineError::NoView {
                    view: ViewId::new(4)
                }
            ),
            other => panic!("a refusal must be an error: {other:?}"),
        }
    }

    #[test]
    fn a_value_comes_back_only_when_the_call_succeeded() {
        let answered = settled(Ok::<_, EngineError>("anansi".to_owned()), |text| {
            WireValue::Text { text }
        });
        match answered {
            EngineOutcome::Ok {
                value: Some(WireValue::Text { text }),
            } => assert_eq!(text, "anansi"),
            other => panic!("the text must come back: {other:?}"),
        }
    }
}
