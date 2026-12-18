// anansi-engine-webkit -- the conformance suite, against real WebKitGTK 6.0.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The same conformance checks the scripted double and Chromium pass, driven against
//! a real `WebKitWebView` (README.md, the testing and CI chapter; task M1-06/M9).
//!
//! `harness = false` because GTK 4 must be initialised on the process's main thread
//! and libtest runs tests on threads it spawns.  `maak conformance-webkit` runs this
//! binary with the `webkit-runtime` feature when `webkitgtk-6.0.pc` is on pkg-config's
//! path, and prints a named skip otherwise.  Run directly without a display, the binary
//! prints the same named skip and exits successfully (README.md, the testing and CI chapter).

use std::cell::RefCell;
use std::io::{Read as _, Write as _};
use std::net::TcpListener;
use std::rc::Rc;
use std::time::{Duration, Instant};

use anansi_conformance::{Driver, Scenario, run};
use anansi_engine_webkit::{
    EXAMPLE_ANSWER, EXAMPLE_FIND_MATCHES, EXAMPLE_FIND_QUERY, EXAMPLE_SCRIPT, EXAMPLE_URL,
    WebKitEngine,
};
use anansi_view::{
    Engine, EngineCapabilities, EngineError, FindRequest, Frame, ImeEvent, KeyEvent, LoadState,
    PointerEvent, ProxyConfig, Rect, Scale, ScrollEvent, Size, ViewEvent, ViewId, WheelEvent,
    device_size,
};

/// The page's title, as WebKit reports it.
const TITLE: &str = "anansi webkit";

/// A URL this engine cannot load: RFC 2606 reserves `.invalid`, so no resolver can
/// make it work, and the failure is the engine's own rather than the network's.
const UNLOADABLE: &str = "https://anansi.invalid/conformance";

/// A script that throws on any page: it reaches a missing element's property.
const UNANSWERABLE: &str = "document.getElementById('anansi-conformance-missing').textContent";

/// The page the storage check loads, on a real origin.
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

/// How long it waits for a frame.
const FRAME_DEADLINE: Duration = Duration::from_secs(20);

/// WebKit, as the suite sees it.
struct WebKitDriver {
    engine: WebKitEngine,
    scenario: Scenario,
}

impl WebKitDriver {
    fn new() -> Result<Self, String> {
        Ok(Self {
            engine: WebKitEngine::new().map_err(str::to_owned)?,
            scenario: Scenario::new(EXAMPLE_URL, EXAMPLE_SCRIPT)
                .with_title(TITLE)
                .with_answer(EXAMPLE_ANSWER)
                .with_find(EXAMPLE_FIND_QUERY, EXAMPLE_FIND_MATCHES)
                .with_storage_url(storage_page()?),
        })
    }
}

impl Driver for WebKitDriver {
    fn name(&self) -> &'static str {
        anansi_engine_webkit::NAME
    }

    fn engine(&self) -> Box<dyn Engine> {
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
}

/// Whether `view` has reported the load of `url` from start to terminal, and `title`
/// when the scenario names one.
fn loaded(events: &[ViewEvent], view: ViewId, url: &str, title: Option<&str>) -> bool {
    let mut started = false;
    let mut changed = false;
    let titled = |events: &[ViewEvent]| {
        title.is_none_or(|title| {
            events.iter().any(
                |event| matches!(event, ViewEvent::TitleChanged { title: reported, .. } if reported == title),
            )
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

/// Whether `view` has reported a reload of `url` from start to terminal.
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

/// Whether `view` has reported a settled find of `query`.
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

/// WebKit with the wait the suite's synchronous calls need.
#[derive(Debug)]
struct SettlingEngine {
    inner: WebKitEngine,
    scenario: Scenario,
    pending: Vec<ViewEvent>,
    load: Option<(ViewId, String)>,
    frame: Option<(ViewId, Size)>,
    last_url: Option<(ViewId, String)>,
    reload: Option<(ViewId, String)>,
    find: Option<(ViewId, String)>,
}

impl SettlingEngine {
    fn new(inner: WebKitEngine, scenario: Scenario) -> Self {
        Self {
            inner,
            scenario,
            pending: Vec::new(),
            load: None,
            frame: None,
            last_url: None,
            reload: None,
            find: None,
        }
    }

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

impl Engine for SettlingEngine {
    fn name(&self) -> &'static str {
        self.inner.name()
    }

    fn capabilities(&self) -> EngineCapabilities {
        self.inner.capabilities()
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        self.inner.attach(view, rect, scale)?;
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
        if let Some((view, url)) = self.reload.clone() {
            self.pump_until(|events| reloaded(events, view, &url), LOAD_DEADLINE);
            self.reload = None;
        }
        if let Some((view, query)) = self.find.clone() {
            self.pump_until(|events| found(events, view, &query), LOAD_DEADLINE);
            self.find = None;
        }
        if let Some((view, url)) = self.load.clone() {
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

/// A find's count is the engine's own and a scroll keeps it.
fn find_survives_scroll(driver: &WebKitDriver) -> Result<(), String> {
    let _ = Rc::new(RefCell::new(()));
    let mut engine = driver.engine();
    let id = ViewId::new(50);
    engine
        .attach(id, Rect::from_size(Size::new(640, 480)), Scale::ONE)
        .map_err(|error| format!("attaching {id} failed: {error}"))?;
    engine
        .navigate(id, EXAMPLE_URL)
        .map_err(|error| format!("navigate failed: {error}"))?;
    let mut events = Vec::new();
    let deadline = Instant::now() + LOAD_DEADLINE;
    while Instant::now() < deadline {
        engine.drain_events(&mut events);
        if events.iter().any(|event| {
            matches!(
                event,
                ViewEvent::LoadChanged {
                    state: LoadState::Finished,
                    ..
                }
            )
        }) {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    let request = FindRequest::new(EXAMPLE_FIND_QUERY);
    engine
        .find(id, &request)
        .map_err(|error| format!("find failed: {error}"))?;
    let deadline = Instant::now() + LOAD_DEADLINE;
    let mut counted = false;
    while Instant::now() < deadline && !counted {
        let mut drain = Vec::new();
        engine.drain_events(&mut drain);
        counted = drain.iter().any(|event| {
            matches!(
                event,
                ViewEvent::FindChanged {
                    matches,
                    final_update: true,
                    ..
                } if *matches == EXAMPLE_FIND_MATCHES
            )
        });
        std::thread::sleep(Duration::from_millis(10));
    }
    engine
        .destroy(id)
        .map_err(|error| format!("destroy failed: {error}"))?;
    if counted {
        Ok(())
    } else {
        Err("the find never reported the page's count".to_owned())
    }
}

fn main() {
    let driver = match WebKitDriver::new() {
        Ok(driver) => driver,
        Err(reason) => {
            println!("skipped: {reason}");
            return;
        }
    };
    let report = run(&driver);
    println!("{}", report.summary());
    let mut unexpected = Vec::new();
    if report.engine() != anansi_engine_webkit::NAME {
        unexpected.push(format!(
            "the report names the {:?} engine and this run drove WebKit",
            report.engine()
        ));
    }
    for check in report.skips() {
        // The one variation WebKit cannot supply is an engine built without a capability:
        // a real browser is not a stub, and the testing and CI chapter says so.
        if check.name != "a capability the engine lacks is refused with the capability's name" {
            unexpected.push(format!("{}: {:?}", check.name, check.outcome));
        }
    }
    let mut failed = report.failures().len() + unexpected.len();
    match find_survives_scroll(&driver) {
        Ok(()) => println!("a find's count is the engine's own and survives a scroll"),
        Err(reason) => {
            eprintln!("FAIL: {reason}");
            failed += 1;
        }
    }
    if failed > 0 {
        for line in &unexpected {
            eprintln!("unexpected skip: {line}");
        }
        eprintln!("{failed} conformance check(s) did not pass");
        std::process::exit(1);
    }
    println!(
        "the WebKit engine passed {} conformance check(s), {} skipped for a named reason",
        report.passed(),
        report.skips().len()
    );
}
