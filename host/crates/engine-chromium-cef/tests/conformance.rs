// anansi-engine-chromium-cef -- the conformance suite, against real Chromium.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! *"The core suite runs with no engine and the Chromium suite runs in CI"* -- the
//! second half of M1-06's *done when*.
//!
//! [`anansi_conformance::run`] drives a [`Driver`], and this file is Chromium's:
//! the same checks the scripted double passes, driven against a real browser.  It is
//! a `harness = false` binary because CEF must own the thread that called
//! [`bootstrap`] and libtest runs tests on threads it spawns.  It lives here, in the
//! adapter's crate, and not in the suite's, so the suite stays engine-neutral:
//! `anansi-conformance` depends on the engine contract and on nothing else, and an
//! adapter adds a driver rather than a case.
//!
//! # Waiting
//!
//! Chromium answers on its message loop; the suite calls an engine synchronously.
//! [`SettlingEngine`] is the seam: it waits *where the suite asks for the answer*
//! (inside `drain_events` and `take_frame`) and hands over what the engine reported.
//! It never reorders an event, invents a title or skips a state -- a harness that did
//! would be proving its own stub.  The one thing it discards is a frame painted at a
//! size the suite did not present at, which is the rectangle before the resize rather
//! than the presentation the check made.
//!
//! # Skip, not pass
//!
//! Run directly without `ANANSI_CEF`, this binary prints the named reason and
//! exits successfully, as README.md, the testing and CI chapter asks.  `maak conformance-chromium`
//! does not: it fails with a sentence naming the missing distribution, because the task
//! is what CI runs, and a green job that never started a browser would prove nothing.  The binary links `libcef`, though, so a machine without the
//! distribution's libraries cannot reach this `main` at all: the task looks for a
//! distribution before it builds or runs anything.

use std::io::{Read as _, Write as _};
use std::net::TcpListener;
use std::time::{Duration, Instant};

use anansi_conformance::{Driver, Scenario, run};
use anansi_engine_chromium_cef::{ChromiumEngine, bootstrap};
use anansi_view::{
    Engine, EngineCapabilities, EngineError, FindRequest, Frame, ImeEvent, KeyEvent, LoadState,
    PointerEvent, ProxyConfig, Rect, Scale, ScrollEvent, Size, ViewEvent, ViewId, WheelEvent,
    device_size,
};

/// The page the suite loads: a `data:` URL, so a run needs no network, no server and
/// no fixture file, and one whose title, URL and script answer are all known.
const URL: &str = "data:text/html,<title>anansi conformance</title><h1 id=answer>conformance</h1>";

/// The title [`URL`] gives its page.
const TITLE: &str = "anansi conformance";

/// The script the suite evaluates in that page.
const SCRIPT: &str = "document.getElementById('answer').textContent";

/// What [`SCRIPT`] answers on [`URL`].
const ANSWER: &str = "conformance";

/// A URL this engine cannot load: RFC 2606 reserves `.invalid`, so no resolver can
/// make it work, and the failure is the engine's own rather than the network's.
const UNLOADABLE: &str = "https://anansi.invalid/conformance";

/// A script that throws on any page: it reaches a missing element's property, so the
/// refusal is the page's own sentence and not a timeout.
const UNANSWERABLE: &str = "document.getElementById('anansi-conformance-missing').textContent";

/// The text the suite searches the page for, and the number of matches it must report.
///
/// The page's title holds the word and so does its heading, and the count is one: a find
/// searches the *rendered* text, and a document's title is not rendered.  That is exactly
/// why a find's count is the engine's answer rather than a count of characters in a
/// string (M2-04).
const FIND_QUERY: &str = "conformance";

/// How many matches [`FIND_QUERY`] has in [`URL`].
const FIND_MATCHES: u32 = 1;

/// A page whose own load finishes while a subframe in it fails.
const FRAMED: &str = "data:text/html,<title>anansi framed</title><h1>page</h1><iframe src='https://anansi.invalid/frame'></iframe>";

/// The page the storage check loads, on a real origin.
///
/// A site-data clear is per origin, and an engine can only reach the origin its view
/// is showing.  This page sets a cookie in its response and two kinds of storage in
/// the document, so the clear runs against a page that has something to remove.
const STORAGE_BODY: &str = "<title>storage</title><script>localStorage.setItem('one','1');caches.open('conformance').then(cache => cache.put('/entry', new Response('entry')));</script>";

/// A one-page HTTP origin for the storage check, and the URL to load.
fn storage_page() -> Result<String, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|error| format!("storage page: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("storage page: {error}"))?
        .port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut request = [0_u8; 1024];
            let _ = stream.read(&mut request);
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nSet-Cookie: conformance=1; Path=/\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                STORAGE_BODY.len(),
                STORAGE_BODY
            );
            let _ = stream.write_all(response.as_bytes());
        }
    });
    Ok(format!("http://127.0.0.1:{port}/"))
}

/// How long the harness waits for a load a check asked for.
const LOAD_DEADLINE: Duration = Duration::from_secs(30);

/// How long it waits for a view's first page to be created, and for a frame.
const SETTLE_DEADLINE: Duration = Duration::from_secs(2);
const FRAME_DEADLINE: Duration = Duration::from_secs(20);

/// Chromium, as the suite sees it.
struct ChromiumDriver {
    engine: ChromiumEngine,
    scenario: Scenario,
}

impl ChromiumDriver {
    /// The driver for a process [`bootstrap`] has initialised.
    fn new() -> Result<Self, String> {
        Ok(Self {
            engine: ChromiumEngine::new().map_err(str::to_owned)?,
            scenario: Scenario::new(URL, SCRIPT)
                .with_title(TITLE)
                .with_answer(ANSWER)
                .with_find(FIND_QUERY, FIND_MATCHES)
                .with_storage_url(storage_page()?),
        })
    }
}

impl Driver for ChromiumDriver {
    fn name(&self) -> &'static str {
        anansi_engine_chromium_cef::NAME
    }

    fn engine(&self) -> Box<dyn Engine> {
        // A handle to the one process-wide engine: the suite attaches its own views,
        // and a handle per check keeps one check's waiting from arming another's.
        Box::new(SettlingEngine::new(
            self.engine.clone(),
            self.scenario.clone(),
        ))
    }

    fn capabilities(&self) -> EngineCapabilities {
        self.engine.capabilities()
    }

    fn scenario(&self) -> Scenario {
        self.scenario.clone()
    }

    fn unloadable(&self) -> Option<String> {
        Some(UNLOADABLE.to_owned())
    }

    fn unanswerable(&self) -> Option<String> {
        Some(UNANSWERABLE.to_owned())
    }

    // `without` is left at its default: only a scripted double can be built without a
    // capability on purpose, and the suite skips that check with a named reason.
}

/// Chromium with the wait the suite's synchronous calls need.
///
/// Every call is forwarded unchanged except the two that hand something over:
/// `drain_events` waits for the load the driver was asked to start, and `take_frame`
/// waits for the frame the suite presented for.  Nothing is buffered across a drain
/// that the engine did not report: the wrapper's whole job is to let the engine's own
/// clock run before the suite reads the answer.
#[derive(Debug)]
struct SettlingEngine {
    inner: ChromiumEngine,
    /// The page the suite expects, so the wait can include the title the scenario
    /// names (an engine reports it when it has one, and it can arrive after the load's
    /// terminal state).
    scenario: Scenario,
    /// What the engine reported and the suite has not been handed yet.
    pending: Vec<ViewEvent>,
    /// The load the suite is waiting for: its view and its URL.
    load: Option<(ViewId, String)>,
    /// The frame the suite is waiting for: its view and the size it presented at.
    frame: Option<(ViewId, Size)>,
    /// A view that was just attached, whose first page is still being created.
    settle: Option<ViewId>,
    /// The page this handle last navigated a view to, so a reload can wait for the
    /// reload's own load.
    last_url: Option<(ViewId, String)>,
    /// The reload the suite is waiting for: its view and its URL.
    reload: Option<(ViewId, String)>,
    /// The find the suite is waiting for: its view and its query.
    find: Option<(ViewId, String)>,
}

impl SettlingEngine {
    /// A wrapper around one engine handle and the page the suite asked for.
    fn new(inner: ChromiumEngine, scenario: Scenario) -> Self {
        Self {
            inner,
            scenario,
            pending: Vec::new(),
            load: None,
            frame: None,
            settle: None,
            last_url: None,
            reload: None,
            find: None,
        }
    }

    /// Turn the engine's loop until `done`, or until `limit` passes.
    ///
    /// It returns whether `done` held, which is what the deadline reports: the call
    /// after it still hands over every event the engine produced, so a timeout is a
    /// slower check and not a lost report.
    fn pump_until(&mut self, mut done: impl FnMut(&[ViewEvent]) -> bool, limit: Duration) -> bool {
        let deadline = Instant::now() + limit;
        loop {
            self.inner.drain_events(&mut self.pending);
            if done(&self.pending) {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(2));
        }
    }
}

/// Whether `view` has reported the end of its first load.
fn settled(events: &[ViewEvent], view: ViewId) -> bool {
    events.iter().any(|event| {
        matches!(
            event,
            ViewEvent::LoadChanged {
                view: reported,
                state: LoadState::Finished | LoadState::Failed,
                ..
            } if *reported == view
        )
    })
}

/// Whether `view` has reported the load of `url` from start to terminal, and `title`
/// when the scenario names one.
///
/// A terminal state only counts after the navigation's `started` and, unless it is a
/// failure, after the URL arrived: CEF reports the end of the loading state for the
/// page the view was attached at too, and a `finished` before the navigation's own URL
/// is that older page, not this load.  The title is part of the wait because the
/// suite reads a load's events in one drain, and Chromium may report the page's title
/// after the load's terminal state -- a title the check needs, not a detail of this
/// harness.
fn loaded(events: &[ViewEvent], view: ViewId, url: &str, title: Option<&str>) -> bool {
    let mut started = false;
    let mut changed = false;
    let titled = |events: &[ViewEvent]| {
        title.is_none_or(|title| {
            events
                .iter()
                .any(|event| matches!(event, ViewEvent::TitleChanged { title: reported, .. } if reported == title))
        })
    };
    for event in events.iter().filter(|event| event.view() == view) {
        match event {
            ViewEvent::LoadChanged {
                state: LoadState::Started,
                url: reported,
                ..
            } if reported == url => started = true,
            ViewEvent::UrlChanged { url: reported, .. } if reported == url => changed = true,
            ViewEvent::LoadChanged {
                state: state @ (LoadState::Finished | LoadState::Failed),
                url: reported,
                ..
            } if reported == url && started && (changed || *state == LoadState::Failed) => {
                return titled(events);
            }
            ViewEvent::LoadChanged { .. }
            | ViewEvent::UrlChanged { .. }
            | ViewEvent::TitleChanged { .. }
            | ViewEvent::Crashed { .. }
            | ViewEvent::NewTabRequest { .. }
            | ViewEvent::PermissionRequest { .. }
            | ViewEvent::FindChanged { .. } => {}
        }
    }
    false
}

/// Whether `view` has reported a settled find of `query`.
///
/// A find is accepted, not answered, so the count arrives through the find handler: the
/// wait is for the report whose `final_update` is set and whose echoed query is the one
/// the suite sent.  A partial count is a real report and is kept in the journal; it is
/// simply not the answer yet.
fn found(events: &[ViewEvent], view: ViewId, query: &str) -> bool {
    events.iter().any(|event| {
        matches!(
            event,
            ViewEvent::FindChanged {
                view: reported,
                query: reported_query,
                final_update: true,
                ..
            } if *reported == view && reported_query == query
        )
    })
}

/// Whether `view` has reported a reload of `url` from start to terminal.
///
/// A reload changes no address, so there is no URL-changed report to wait for -- the
/// Started and the terminal for the same URL are the whole load.  A failure is also
/// terminal: the check reports it now rather than waiting for the deadline.
fn reloaded(events: &[ViewEvent], view: ViewId, url: &str) -> bool {
    let mut started = false;
    for event in events.iter().filter(|event| event.view() == view) {
        match event {
            ViewEvent::LoadChanged {
                state: LoadState::Started,
                url: reported,
                ..
            } if reported == url => started = true,
            ViewEvent::LoadChanged {
                state: LoadState::Finished | LoadState::Failed,
                url: reported,
                ..
            } if reported == url && started => return true,
            _ => {}
        }
    }
    false
}

impl Engine for SettlingEngine {
    fn name(&self) -> &'static str {
        self.inner.name()
    }

    fn capabilities(&self) -> EngineCapabilities {
        self.inner.capabilities()
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        self.inner.attach(view, rect, scale)?;
        // The first page of a windowless browser is created asynchronously; a drain
        // after this attach waits for it, so the page's own events cannot be read as
        // the navigation the next check makes.
        self.settle = Some(view);
        self.frame = Some((view, device_size(rect, scale)));
        Ok(())
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.inner.destroy(view)?;
        if self.frame.is_some_and(|(known, _)| known == view) {
            self.frame = None;
        }
        if self.load.as_ref().is_some_and(|(known, _)| *known == view) {
            self.load = None;
        }
        if self.settle == Some(view) {
            self.settle = None;
        }
        if self
            .last_url
            .as_ref()
            .is_some_and(|(known, _)| *known == view)
        {
            self.last_url = None;
        }
        if self
            .reload
            .as_ref()
            .is_some_and(|(known, _)| *known == view)
        {
            self.reload = None;
        }
        if self.find.as_ref().is_some_and(|(known, _)| *known == view) {
            self.find = None;
        }
        Ok(())
    }

    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), EngineError> {
        self.inner.focus(view, focused)
    }

    fn set_view_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        self.inner.set_view_rect(view, rect, scale)?;
        self.frame = Some((view, device_size(rect, scale)));
        Ok(())
    }

    fn navigate(&mut self, view: ViewId, url: &str) -> Result<(), EngineError> {
        self.inner.navigate(view, url)?;
        self.load = Some((view, url.to_owned()));
        self.reload = None;
        self.last_url = Some((view, url.to_owned()));
        Ok(())
    }

    fn reload(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.inner.reload(view)?;
        // A reload does not change the address, so it has no URL-changed report of
        // its own: waiting for the same URL's terminal state is what makes the drain
        // hand the suite the reload's reports instead of the page's earlier ones.
        if let Some((known, url)) = self.last_url.clone()
            && known == view
        {
            self.reload = Some((view, url));
        }
        Ok(())
    }

    fn stop(&mut self, view: ViewId) -> Result<(), EngineError> {
        self.inner.stop(view)
    }

    fn set_zoom(&mut self, view: ViewId, factor: f64) -> Result<(), EngineError> {
        self.inner.set_zoom(view, factor)
    }

    fn set_proxy(&mut self, view: ViewId, proxy: &ProxyConfig) -> Result<(), EngineError> {
        self.inner.set_proxy(view, proxy)
    }

    fn clear_storage(
        &mut self,
        view: ViewId,
        origin: &str,
    ) -> Result<anansi_view::StorageReport, EngineError> {
        self.inner.clear_storage(view, origin)
    }

    fn evaluate(&mut self, view: ViewId, script: &str) -> Result<String, EngineError> {
        self.inner.evaluate(view, script)
    }

    fn find(&mut self, view: ViewId, request: &FindRequest) -> Result<(), EngineError> {
        self.inner.find(view, request)?;
        // A find that carries text is answered later, through the find handler, so the
        // next drain waits for its settled report.  The stop (the empty query) is
        // answered at once by the adapter and needs no wait.
        if !request.is_clear() {
            self.find = Some((view, request.query().to_owned()));
        }
        Ok(())
    }

    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError> {
        let Some((wanted, size)) = self.frame else {
            return self.inner.take_frame(view);
        };
        if wanted != view {
            return self.inner.take_frame(view);
        }
        let deadline = Instant::now() + FRAME_DEADLINE;
        loop {
            match self.inner.take_frame(view)? {
                Some(frame) if frame.size() == size => {
                    self.frame = None;
                    return Ok(Some(frame));
                }
                // A paint of the rectangle before the resize: it was in flight when
                // the suite presented at the new one, and it is not that presentation.
                Some(_) => {}
                None if Instant::now() >= deadline => {
                    self.frame = None;
                    return Ok(None);
                }
                None => std::thread::sleep(Duration::from_millis(2)),
            }
        }
    }

    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), EngineError> {
        self.inner.pointer(view, event)
    }

    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), EngineError> {
        self.inner.wheel(view, event)
    }

    fn key(&mut self, view: ViewId, event: &KeyEvent) -> Result<(), EngineError> {
        self.inner.key(view, event)
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError> {
        self.inner.text(view, text)
    }

    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), EngineError> {
        self.inner.ime(view, event)
    }

    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), EngineError> {
        self.inner.scroll(view, event)
    }

    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        if let Some(view) = self.settle.take() {
            self.pump_until(|events| settled(events, view), SETTLE_DEADLINE);
        }
        if let Some((view, url)) = self.reload.clone() {
            self.pump_until(|events| reloaded(events, view, &url), LOAD_DEADLINE);
            self.reload = None;
        }
        if let Some((view, query)) = self.find.clone() {
            self.pump_until(|events| found(events, view, &query), LOAD_DEADLINE);
            self.find = None;
        }
        if let Some((view, url)) = self.load.clone() {
            // The scenario's title is worth waiting for; a URL the driver named as
            // unloadable has a browser error page whose title nobody wrote down.
            let title = (url == self.scenario.url)
                .then(|| self.scenario.title.clone())
                .flatten();
            self.pump_until(
                |events| loaded(events, view, &url, title.as_deref()),
                LOAD_DEADLINE,
            );
            self.load = None;
        }
        self.inner.drain_events(&mut self.pending);
        let count = self.pending.len();
        out.append(&mut self.pending);
        count
    }
}

/// A failing subframe is not the page failing.
///
/// CEF reports an iframe's load error through the same handler as the page's; the
/// adapter must not turn it into the view's `failed` state, because the loading state
/// CEF sends afterwards ends the iframe's load and would suppress the page's own
/// terminal `finished`.  This check is Chromium's, not the suite's: a scripted double
/// has no frames to fail, so a page with a failing iframe is something only a real
/// browser can be asked for.
fn iframe_failure_is_not_the_page_failing(driver: &ChromiumDriver) -> Result<(), String> {
    let mut engine = driver.engine.clone();
    let id = ViewId::new(9);
    engine
        .attach(id, Rect::from_size(Size::new(320, 240)), Scale::ONE)
        .map_err(|error| format!("attaching {id} failed: {error}"))?;
    engine
        .navigate(id, FRAMED)
        .map_err(|error| format!("navigating to the framed page failed: {error}"))?;
    let deadline = Instant::now() + LOAD_DEADLINE;
    let mut events = Vec::new();
    let finished = |events: &[ViewEvent]| {
        events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished,
                    url,
                    ..
                } if url.as_str() == FRAMED
            )
        })
    };
    loop {
        engine.drain_events(&mut events);
        if finished(&events) || Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    // The iframe's error can arrive after the page's finished; one second is the bound
    // in which this CEF reports it, and the price of the contract having no subframe
    // signal of its own.  A later report would be missed rather than waited for.
    let late = Instant::now() + Duration::from_secs(1);
    while Instant::now() < late {
        std::thread::sleep(Duration::from_millis(20));
        engine.drain_events(&mut events);
    }
    engine
        .destroy(id)
        .map_err(|error| format!("destroying {id} failed: {error}"))?;
    let events: Vec<&ViewEvent> = events.iter().filter(|event| event.view() == id).collect();
    if let Some(failed) = events.iter().find(|event| {
        matches!(
            event,
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                ..
            }
        )
    }) {
        return Err(format!(
            "the page with a failing iframe reported a failed load: {failed:?}"
        ));
    }
    match events
        .iter()
        .rev()
        .find(|event| matches!(event, ViewEvent::LoadChanged { url, .. } if url.as_str() == FRAMED))
    {
        Some(ViewEvent::LoadChanged {
            state: LoadState::Finished,
            ..
        }) => Ok(()),
        other => Err(format!(
            "the page with a failing iframe ended in {other:?}; its own load finished"
        )),
    }
}

/// The renderer processes of this test binary that no longer have children.
///
/// CEF starts a renderer by forking its zygote, so a renderer keeps the zygote's
/// command line instead of saying `--type=renderer`; a process is one when it has
/// the zygote command line and is a leaf.  The sandbox launcher's zygote and the
/// browser's own network and GPU processes are exec'd with other command lines
/// and are not matched.  This is Linux-only; the check prints a named skip
/// elsewhere.
#[cfg(target_os = "linux")]
fn renderer_leaves() -> Vec<u32> {
    fn children(pid: u32) -> Vec<u32> {
        std::fs::read_to_string(format!("/proc/{pid}/task/{pid}/children"))
            .unwrap_or_default()
            .split_whitespace()
            .filter_map(|pid| pid.parse().ok())
            .collect()
    }
    fn descendants(pid: u32, out: &mut Vec<u32>) {
        for child in children(pid) {
            out.push(child);
            descendants(child, out);
        }
    }

    let mut all = Vec::new();
    descendants(std::process::id(), &mut all);
    all.into_iter()
        .filter(|pid| {
            let cmdline = std::fs::read(format!("/proc/{pid}/cmdline")).unwrap_or_default();
            let has = |needle: &[u8]| cmdline.windows(needle.len()).any(|window| window == needle);
            has(b"--type=zygote") && !has(b"--no-zygote-sandbox") && children(*pid).is_empty()
        })
        .collect()
}

/// A renderer's death is the view's crash, and the same view can load again.
///
/// This is M1-07's *done when* against a real browser: the check kills the
/// renderer process (SIGKILL), the adapter reports it as `ViewEvent::Crashed`
/// with the termination reason, and a navigation on the same view, with the
/// journal cleared first, creates a new renderer and finishes normally.  The
/// suite's scripted double reports the same
/// event, but only Chromium can prove the process really died and that the handle
/// survived it.  `chrome://crash` is not used here: on this CEF/OSR build the
/// navigation's own recovery settles as `about:blank` without a termination
/// callback, so the check kills the process the browser is drawing instead.
#[cfg(target_os = "linux")]
fn crash_and_restart(driver: &ChromiumDriver) -> Result<(), String> {
    let mut engine = driver.engine.clone();
    let id = ViewId::new(10);
    engine
        .attach(id, Rect::from_size(Size::new(320, 240)), Scale::ONE)
        .map_err(|error| format!("attaching {id} failed: {error}"))?;
    engine
        .navigate(id, URL)
        .map_err(|error| format!("navigating {id} to the page failed: {error}"))?;
    let mut events = Vec::new();
    let loaded = |events: &[ViewEvent]| {
        events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished,
                    url,
                    ..
                } if url.as_str() == URL
            )
        })
    };
    let deadline = Instant::now() + LOAD_DEADLINE;
    loop {
        engine.drain_events(&mut events);
        if loaded(&events) || Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    if !loaded(&events) {
        return Err(format!(
            "the page did not load before the crash check: {events:?}"
        ));
    }
    let renderers = renderer_leaves();
    if renderers.is_empty() {
        return Err("the page loaded but this process has no renderer to kill".to_owned());
    }
    for pid in &renderers {
        let status = std::process::Command::new("kill")
            .arg("-9")
            .arg(pid.to_string())
            .status()
            .map_err(|error| format!("sending SIGKILL to renderer {pid} failed: {error}"))?;
        if !status.success() {
            return Err(format!("the kill of renderer {pid} failed: {status}"));
        }
    }
    let deadline = Instant::now() + LOAD_DEADLINE;
    loop {
        engine.drain_events(&mut events);
        let crashed = events
            .iter()
            .any(|event| matches!(event, ViewEvent::Crashed { view, .. } if *view == id));
        if crashed || Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let reason = events
        .iter()
        .find_map(|event| match event {
            ViewEvent::Crashed { view, reason } if *view == id => Some(reason.clone()),
            _ => None,
        })
        .ok_or_else(|| {
            format!(
                "killing renderer {renderers:?} did not report a crash within {LOAD_DEADLINE:?}: {events:?}"
            )
        })?;
    if reason
        .as_deref()
        .is_none_or(|reason| !reason.contains("killed"))
    {
        return Err(format!(
            "the crash event did not name the kill it reported: {reason:?}"
        ));
    }
    if events.iter().any(|event| {
        matches!(
            event,
            ViewEvent::LoadChanged {
                state: LoadState::Failed,
                ..
            } if event.view() == id
        )
    }) {
        return Err(format!(
            "a live view's failure followed the crash event: {events:?}"
        ));
    }
    // The restart has to be proven by a load that arrives after it, not by the
    // Finished the first load left in the journal: drop that history first, or this
    // check would pass even if the navigation after the crash never loaded.
    events.clear();
    engine
        .navigate(id, URL)
        .map_err(|error| format!("restarting {id} after the crash failed: {error}"))?;
    let deadline = Instant::now() + LOAD_DEADLINE;
    loop {
        engine.drain_events(&mut events);
        if loaded(&events) || Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    engine
        .destroy(id)
        .map_err(|error| format!("destroying {id} failed: {error}"))?;
    if loaded(&events) {
        Ok(())
    } else {
        Err(format!(
            "the navigation after the crash did not finish {URL}: {events:?}"
        ))
    }
}

fn main() {
    if std::env::var_os("ANANSI_CEF").is_none() {
        println!(
            "skipped: ANANSI_CEF is not set, so this machine has no pinned CEF distribution to drive (ADR-041; the Chromium conformance run is not on this machine's menu)"
        );
        return;
    }
    // A child process CEF spawned to be its renderer, GPU or utility process:
    // `bootstrap` answers with the exit code this process owes CEF.
    match bootstrap() {
        Ok(Some(exit)) => std::process::exit(exit),
        Ok(None) => {}
        Err(reason) => {
            eprintln!("FAIL: CEF did not start -- {reason}");
            std::process::exit(1);
        }
    }
    let driver = match ChromiumDriver::new() {
        Ok(driver) => driver,
        Err(reason) => {
            eprintln!("FAIL: the Chromium engine did not start -- {reason}");
            std::process::exit(1);
        }
    };
    let report = run(&driver);
    println!("{}", report.summary());
    let mut unexpected = Vec::new();
    if report.engine() != anansi_engine_chromium_cef::NAME {
        unexpected.push(format!(
            "the report names the {:?} engine and this run drove Chromium",
            report.engine()
        ));
    }
    for check in report.skips() {
        // The one variation Chromium cannot supply is an engine built without a
        // capability: a real browser is not a stub, and the testing and CI chapter says so.  Any other
        // skip is a gap this run did not fill, and the job is meant to notice it.
        if check.name != "a capability the engine lacks is refused with the capability's name" {
            unexpected.push(format!("{}: {:?}", check.name, check.outcome));
        }
    }
    let mut failed = report.failures().len() + unexpected.len();
    match iframe_failure_is_not_the_page_failing(&driver) {
        Ok(()) => println!("the page with a failing iframe kept its own terminal state"),
        Err(reason) => {
            eprintln!("FAIL: {reason}");
            failed += 1;
        }
    }
    #[cfg(target_os = "linux")]
    match crash_and_restart(&driver) {
        Ok(()) => println!("a renderer crash was reported and the same view loaded again"),
        Err(reason) => {
            eprintln!("FAIL: {reason}");
            failed += 1;
        }
    }
    #[cfg(not(target_os = "linux"))]
    println!(
        "skipped: the renderer-crash check kills a process through /proc, which this run does not implement"
    );
    if failed > 0 {
        for line in &unexpected {
            eprintln!("unexpected skip: {line}");
        }
        eprintln!("{failed} conformance check(s) did not pass");
        std::process::exit(1);
    }
    println!(
        "the Chromium engine passed {} conformance check(s), {} skipped for a named reason",
        report.passed(),
        report.skips().len()
    );
}
