// anansi-engine-mock -- the scripted engine test double.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The scripted engine: a test double, and only that (README.md, the testing and CI chapter; task M0-05).
//!
//! anansi's display contract ([`anansi_view`]) has an engine half, and a display
//! backend is untestable without an engine.  This crate is that engine, in process, in
//! memory, with no browser behind it: it implements [`Engine`] by replaying a [`Script`]
//! (URL/title/load events keyed by URL, answers keyed by expression), it records every
//! call it receives ([`Record`]), and it advertises its own [`EngineCapabilities`] so that
//! a test can compare what a *backend* claims with what an *engine* claims.
//!
//! # What it must never become
//!
//! README.md, the testing and CI chapter: *"The fake renderer is a test double with scripted
//! URL/title/events; it never grows an HTML parser."*  So: no HTML, no CSS, no layout, no
//! rendering, no network, no DNS, no clock, no thread, no filesystem, no environment, no
//! `unsafe`.  A URL the script does not know is not fetched -- it fails, with the sentence
//! that says the script had nothing to say.  Its frames carry no pixels because it draws
//! nothing (see [`Frame`]): a frame is a size and a serial, which is what a backend's
//! frame path actually consumes.  Every one of those is also why the protocol calls the
//! mock an engine rather than a test switch (README.md, the engine portfolio): a test drives the
//! same messages a real engine drives.
//!
//! # Two handles, one engine
//!
//! A view's engine is moved into a backend and never handed back, while the *host's*
//! control plane still has to navigate and reload it (README.md, the three planes: engine
//! commands travel on the control plane, not the render/input plane).  So a [`MockEngine`] is a
//! handle: cloning it gives a second handle to the same engine, one goes into the backend
//! and one stays with the test, which navigates and then reads [`MockEngine::record`] to
//! see what arrived.  The shared state is an `Rc<RefCell<…>>` and not an `Arc<Mutex<…>>`
//! because nothing in this tree puts a view backend on another thread (README.md,
//! The concurrency puts engine control on tasks, not the backend).
//!
//! # Its capability set
//!
//! The double navigates, reloads, stops, zooms, evaluates, finds text in its page,
//! accepts forwarded input, produces frames, gives a view its own proxy context and
//! clears a view's site data, so those are `yes`.  It plays no video and
//! exports no accessibility tree, because it renders nothing and has no page to describe:
//! reporting those as `yes` would let a test believe
//! a negotiation had happened when it had not.  [`without`] takes one capability away, so
//! a test can drive the "the engine cannot do X" path a real engine adapter will also have.
//!
//! # What it can search, and what that costs
//!
//! A find is a property of a page (M2-04), and the double's page is the *title* its script
//! gave the URL: it has no body, no DOM and no HTML parser (README.md, the testing and CI chapter), so the
//! count is the number of non-overlapping occurrences of the query in that title,
//! ASCII-case-insensitively unless the search distinguishes case.  A test that wants
//! seventeen matches scripts a title with seventeen in it, and a test that wants a real
//! page's count runs a real engine.  That is a test double's honest limit and not a hidden
//! behaviour: a count from anywhere else would be the double pretending to have a page.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

mod record;
mod script;

use std::cell::RefCell;
use std::path::PathBuf;
use std::rc::Rc;

use anansi_view::{
    DownloadStatus, DownloadUpdate, Engine, EngineCapabilities, EngineCapability, EngineError,
    FindRequest, Frame, FrameSerial, ImeEvent, KeyEvent, LoadState, PointerEvent, ProxyConfig,
    Rect, RequestRule, Scale, ScrollEvent, StorageReport, Support, ViewEvent, ViewId, WheelEvent,
    device_size, safe_file_name,
};

pub use record::{Input, Received, Record};
pub use script::{LoadOutcome, Page, Script, load_state};

/// The engine's name as [`Engine::name`] and a report spell it, which is also the
/// protocol's `engine` field value for the double (README.md, the engine portfolio).
pub const NAME: &str = "mock";

/// The mock engine: a handle to one scripted double.
#[derive(Clone, Debug)]
pub struct MockEngine {
    state: Rc<RefCell<State>>,
}

/// One view the double has attached, and what it was last told about it.
#[derive(Debug)]
struct KnownView {
    id: ViewId,
    rect: Rect,
    scale: Scale,
    focused: bool,
    /// The URL of the page the view is on, or `None` before it has navigated.
    url: Option<String>,
    /// Whether a scripted load is still in progress.  A normal scripted load finishes
    /// at once; [`MockEngine::hold_load`] leaves one running so a test can stop it.
    loading: bool,
    /// Whether the next load should be held instead of finished at once.
    hold: bool,
    serial: FrameSerial,
    /// The view's current search, or `None` when no find is running.  It is the whole of
    /// what a repeated search needs: the query it belongs to, whether it distinguished
    /// case, and the ordinal the double moved to, which is where the next search of the
    /// same text advances from (M2-04).
    ///
    /// A scroll does not touch it: an engine keeps one match state per page, so a view
    /// that is scrolled keeps the count and the active match it reported
    /// ([`ViewEvent::FindChanged`]).
    find: Option<Search>,
    /// The network route this view would use, which [`Engine::set_proxy`] changes.  It
    /// starts direct, as a real engine's request context does, and the double records
    /// every change so a test can prove the host asked for the route it meant (M5-04).
    proxy: ProxyConfig,
    /// The site data this view's profile holds for any origin, which
    /// [`Engine::clear_storage`] empties and answers (M5-05).  The double has no cookie
    /// jar, so this is a scripted number a test seeds with
    /// [`MockEngine::with_site_data`]; zero is an honest answer for a double that never
    /// stored anything.
    storage: StorageReport,
}

/// One view's current find, as the double remembers it.
///
/// The count is not kept: it is a property of the page, and the double recomputes it from
/// the title the script gave the current URL every time, so a page whose title changed
/// under a search reports its new count instead of a number nothing on the page supports.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Search {
    /// The text the find was for, exactly as the request spelled it.
    query: String,
    /// Whether the find distinguished upper and lower case.
    match_case: bool,
    /// The one-based ordinal of the match the double is on, or 0 for none.
    active: u32,
}

/// Everything a handle shares.
#[derive(Debug)]
struct State {
    script: Script,
    capabilities: EngineCapabilities,
    views: Vec<KnownView>,
    events: Vec<ViewEvent>,
    frames: Vec<Frame>,
    record: Vec<Received>,
    /// The latest state of every download this double has been asked to simulate, by
    /// id, in the order they started (M4-09).  It is what a progress report is
    /// applied to: the double has no file and no transfer, so the state a test
    /// scripts here is the whole of "the download".
    downloads: Vec<(String, DownloadUpdate)>,
    /// The download reports waiting to be drained, oldest first.  They are a separate
    /// list from [`State::downloads`] because one download produces many reports and
    /// a caller drains each exactly once.
    download_reports: Vec<DownloadUpdate>,
    /// The number the next download id is minted from.
    next_download: u64,
    /// The site data a newly attached view starts with.  A real engine's profile is
    /// shared by its views; the double copies this count into each view so that a clear
    /// is observable per view without a shared profile the test cannot see.
    site_data: StorageReport,
    /// The request rules the host installed.  The double has no network, so it stores
    /// them for a test to read rather than applying them to a request it never makes.
    intercept_rules: Vec<RequestRule>,
}

impl State {
    /// Queue the events a load of `url` produces, then the frame that follows it.
    ///
    /// `url_changed` is false for a reload: the page is the one the view was already
    /// on, so there is no new URL to report even though the page is loaded again.
    fn replay(&mut self, view: ViewId, url: &str, url_changed: bool) -> Result<(), EngineError> {
        let page = self
            .script
            .page(url)
            .map(|page| (page.title().to_owned(), page.load().clone()));
        let held = self
            .views
            .iter()
            .find(|known| known.id == view)
            .is_some_and(|known| known.hold);
        match page {
            Some((title, outcome)) => {
                if url_changed {
                    self.events.push(ViewEvent::UrlChanged {
                        view,
                        url: url.to_owned(),
                    });
                }
                self.events.push(ViewEvent::TitleChanged { view, title });
                if held && matches!(outcome, LoadOutcome::Finished) {
                    let known = self.view_mut(view)?;
                    known.hold = false;
                    known.loading = true;
                    return Ok(());
                }
                self.events.push(ViewEvent::LoadChanged {
                    view,
                    state: load_state(&outcome),
                    url: url.to_owned(),
                    error: match outcome {
                        LoadOutcome::Finished => None,
                        LoadOutcome::Failed { reason } => Some(reason),
                    },
                });
                self.view_mut(view)?.hold = false;
                self.view_mut(view)?.loading = false;
            }
            None => {
                self.view_mut(view)?.hold = false;
                self.view_mut(view)?.loading = false;
                self.events.push(ViewEvent::LoadChanged {
                    view,
                    state: LoadState::Failed,
                    url: url.to_owned(),
                    error: Some(unscripted(url)),
                });
            }
        }
        self.queue_frame(view)
    }

    /// Whether `view` is attached, as a refusal rather than a `bool`.
    fn require(&self, view: ViewId) -> Result<(), EngineError> {
        if self.views.iter().any(|known| known.id == view) {
            Ok(())
        } else {
            Err(EngineError::NoView { view })
        }
    }

    /// The state for `view`, as a refusal rather than a `bool`.
    fn view_mut(&mut self, view: ViewId) -> Result<&mut KnownView, EngineError> {
        self.views
            .iter_mut()
            .find(|known| known.id == view)
            .ok_or(EngineError::NoView { view })
    }

    /// Refuse if the double was built without `capability`.
    fn require_capability(&self, capability: EngineCapability) -> Result<(), EngineError> {
        match self.capabilities.support(capability) {
            Support::Yes => Ok(()),
            Support::Negotiated { reason } | Support::No { reason } => {
                Err(EngineError::Unsupported { capability, reason })
            }
        }
    }

    /// Refuse if the double was built without forwarded input.
    fn require_input(&self) -> Result<(), EngineError> {
        self.require_capability(EngineCapability::ForwardedInput)
    }

    /// Queue the next frame for `view`: the view's rectangle, at the view's scale.
    ///
    /// A real engine renders at the display's resolution, so the frame's size is the
    /// rectangle in device pixels; the double has no other notion of a size, and reusing
    /// [`device_size`] means a test cannot disagree with a backend about rounding.
    fn queue_frame(&mut self, view: ViewId) -> Result<(), EngineError> {
        let (serial, size) = {
            let known = self.view_mut(view)?;
            known.serial = known.serial.next();
            (known.serial, device_size(known.rect, known.scale))
        };
        self.frames.push(Frame::new(view, serial, size));
        Ok(())
    }

    /// Record one input event, after the view and the capability check.
    fn receive(&mut self, view: ViewId, input: Input) -> Result<(), EngineError> {
        self.require_input()?;
        self.require(view)?;
        self.record.push(Received::Input { view, input });
        Ok(())
    }

    /// The text of the page `view` is on: the double's whole page, which is its title.
    ///
    /// A view that has not navigated is on no page, so it has no text and a find in it
    /// matches nothing.  A scripted failure is a page with an empty title, which is the
    /// same answer for the same reason: the double has nothing else to offer (README.md,
    /// the testing and CI chapter).
    fn page_title(&self, view: ViewId) -> String {
        self.views
            .iter()
            .find(|known| known.id == view)
            .and_then(|known| known.url.as_deref())
            .and_then(|url| self.script.page(url))
            .map(|page| page.title().to_owned())
            .unwrap_or_default()
    }
}

impl MockEngine {
    /// A double that replays `script` with the default capability set.
    #[must_use]
    pub fn new(script: Script) -> Self {
        Self::with_capabilities(script, capabilities())
    }

    /// A double that replays `script` and advertises `capabilities`.
    ///
    /// It exists so that a test can drive the degradation path: an engine built with
    /// [`without`] says it cannot do a thing, and the backend's refusal is then the same
    /// shape a real engine's would be.
    #[must_use]
    pub fn with_capabilities(script: Script, capabilities: EngineCapabilities) -> Self {
        Self {
            state: Rc::new(RefCell::new(State {
                script,
                capabilities,
                views: Vec::new(),
                events: Vec::new(),
                frames: Vec::new(),
                record: Vec::new(),
                downloads: Vec::new(),
                download_reports: Vec::new(),
                next_download: 0,
                site_data: StorageReport::empty(),
                intercept_rules: Vec::new(),
            })),
        }
    }

    /// A double that claims the permission handler and records each decision.
    ///
    /// The default double refuses `apply_permission` by name, which is what a
    /// degradation test wants; a test that drives the core's decision through the
    /// host asks for this instead, so the decision is observed on the requesting
    /// view alone (M6-01c).
    #[must_use]
    pub fn with_permission_handler(self) -> Self {
        self.state.borrow_mut().capabilities = EngineCapabilities::declare(|each| {
            if each == EngineCapability::Permissions {
                Support::Yes
            } else {
                capability(each)
            }
        });
        self
    }

    /// A double whose views start with `site_data` for every origin.
    ///
    /// It is the scripted stand-in for an engine profile that has something to clear:
    /// a real adapter reads its cookie jar and local storage, and the double cannot, so
    /// a test names the counts it wants the clear to answer (M5-05).
    #[must_use]
    pub fn with_site_data(self, site_data: StorageReport) -> Self {
        self.state.borrow_mut().site_data = site_data;
        self
    }

    /// Everything the double has been asked to do, in order, as a snapshot.
    #[must_use]
    pub fn record(&self) -> Record {
        Record::from_entries(self.state.borrow().record.clone())
    }

    /// The script the double was built with.
    #[must_use]
    pub fn script(&self) -> Script {
        self.state.borrow().script.clone()
    }

    /// The request rules the host last installed, in the order it sent them.
    #[must_use]
    pub fn intercept_rules(&self) -> Vec<RequestRule> {
        self.state.borrow().intercept_rules.clone()
    }

    /// Make the next load of `view` stay in progress after its title.
    ///
    /// A scripted load normally finishes as it starts: the double has no network and no
    /// wall clock, so replaying a page is one queue of events.  A test that needs the
    /// one state a real page spends its time in -- loading -- asks for it here, stops it
    /// with [`Engine::stop`], or lets it finish with [`MockEngine::finish_load`].
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] when `view` was never attached.
    pub fn hold_load(&self, view: ViewId) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.view_mut(view)?.hold = true;
        Ok(())
    }

    /// Finish the load [`MockEngine::hold_load`] held, as the page would have.
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] when `view` is not attached, and
    /// [`EngineError::Refused`] when its load is not in progress.
    pub fn finish_load(&self, view: ViewId) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        let url = {
            let known = state.view_mut(view)?;
            if !known.loading {
                return Err(EngineError::Refused {
                    reason: "the view is not loading, so there is no held load to finish"
                        .to_owned(),
                });
            }
            known.loading = false;
            known.url.clone().unwrap_or_default()
        };
        state.events.push(ViewEvent::LoadChanged {
            view,
            state: LoadState::Finished,
            url,
            error: None,
        });
        state.queue_frame(view)?;
        Ok(())
    }

    /// End `view`'s renderer, as a real engine does when its process dies.
    ///
    /// The double has no renderer to kill, so this is the one event a harness asks
    /// it to produce instead of a page doing so.  The view stays attached and keeps
    /// its URL: asking it for the same document again is the recovery the core's
    /// restart command performs, and the double replays the page it was scripted
    /// with exactly as it would after any other wait.
    ///
    /// # Errors
    ///
    /// [`EngineError::NoView`] when `view` was never attached.
    pub fn crash(&self, view: ViewId, reason: impl Into<String>) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        {
            let known = state.view_mut(view)?;
            known.loading = false;
            known.hold = false;
        }
        state.events.push(ViewEvent::Crashed {
            view,
            reason: Some(reason.into()),
        });
        Ok(())
    }

    /// Queue `event` as if the page had produced it.
    ///
    /// A scripted navigation is what a page's load does; this is what a page does
    /// *after* its script -- a title that changes while the page is typed into, a URL a
    /// history push wrote -- and it is what a harness drives the host's event pump with,
    /// where the real engine's events arrive on the frame clock (ADR-045).
    /// Queue a new-tab request, as a `target=_blank` link or a popup would.
    ///
    /// The scripted double has no page DOM to click, so this is how a test asks it
    /// for the one event a page's link would produce: the request names the view
    /// whose page asked, the URL, and whether the engine wanted the tab in front.
    pub fn request_new_tab(
        &self,
        view: ViewId,
        url: &str,
        disposition: anansi_view::TabDisposition,
    ) {
        self.emit(ViewEvent::NewTabRequest {
            view,
            url: url.to_owned(),
            disposition,
        });
    }

    /// Queue EVENT for the display layer, as an adapter's callback would.
    ///
    /// The double has no page process to call it, so a test uses this to make
    /// the one event a click, a redirect or a popup would produce and watch it
    /// cross the host's translation to the protocol.
    pub fn emit(&self, event: ViewEvent) {
        let mut state = self.state.borrow_mut();
        // A URL event is a redirect or a history push: the page the view is on has
        // changed, so a later reload must start from that URL, not the one the double
        // was first told to navigate to.
        if let ViewEvent::UrlChanged { view, url } = &event
            && let Some(known) = state.views.iter_mut().find(|known| known.id == *view)
        {
            known.url = Some(url.clone());
        }
        state.events.push(event);
    }

    // ====== Downloads (M4-09) ======
    //
    // A download is not a view event: it belongs to the session and can outlive the
    // page that started it.  The double has no transfer, no file and no filesystem
    // (see the module documentation), so a test scripts one: `download` starts it,
    // `download_progress` moves it, and `finish_download` or `fail_download` ends it.
    // The path it reports is a placeholder under a fixed root, because nothing here
    // writes a file; a test that wants `download.open` to find one creates it itself.

    /// Start a simulated download and answer the id the host will know it by.
    ///
    /// The name is rewritten through [`safe_file_name`] exactly as an adapter does,
    /// and the path is a placeholder under [`MOCK_DOWNLOAD_ROOT`]: the double has no
    /// filesystem, so it reports where a real engine *would* write rather than
    /// pretending to have written it.  `total` is the size the simulated transfer
    /// claims; `None` is a response with no length, which is the case a progress bar
    /// has to survive.
    pub fn download(&self, url: &str, name: &str, total: Option<u64>) -> String {
        let mut state = self.state.borrow_mut();
        state.next_download += 1;
        let id = format!("d{}", state.next_download);
        let name = safe_file_name(name);
        let path = mock_download_path(&id, &name);
        let mut update = DownloadUpdate::new(id.clone(), name, path);
        if !url.is_empty() {
            update = update.with_url(url);
        }
        if let Some(total) = total {
            update = update.with_total(total);
        }
        state.download_reports.push(update.clone());
        state.downloads.push((id.clone(), update));
        id
    }

    /// Move a simulated download to `received` bytes and queue the report.
    ///
    /// # Errors
    ///
    /// [`EngineError::Refused`] when no download has that id, or when it has already
    /// ended: a progress report for a finished download describes work nobody is
    /// waiting for, and the double refuses it the way a real adapter would drop a late
    /// callback.
    pub fn download_progress(&self, id: &str, received: u64) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        let report = state.change_download(id, |update| update.with_received(received))?;
        state.download_reports.push(report);
        Ok(())
    }

    /// End a simulated download as completed, and queue the report.
    ///
    /// The reported byte counts settle on the total when the double was told one, and
    /// on the bytes received otherwise: a completed download whose received count is
    /// below its total would be a contradiction the host would have to believe.
    ///
    /// # Errors
    ///
    /// [`EngineError::Refused`] when no download has that id, or when it has already
    /// ended.
    pub fn finish_download(&self, id: &str) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        let report = state.change_download(id, |update| {
            let size = update.total().unwrap_or_else(|| update.received());
            update
                .with_received(size)
                .with_total(size)
                .with_status(DownloadStatus::Completed)
        })?;
        state.download_reports.push(report);
        Ok(())
    }

    /// End a simulated download as failed, with the engine's own sentence.
    ///
    /// # Errors
    ///
    /// [`EngineError::Refused`] when no download has that id, or when it has already
    /// ended.
    pub fn fail_download(&self, id: &str, reason: impl Into<String>) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        let report = state.change_download(id, |update| {
            update
                .with_status(DownloadStatus::Failed)
                .with_reason(reason)
        })?;
        state.download_reports.push(report);
        Ok(())
    }

    /// Cancel a simulated download, as [`Engine::stop`] would stop a load.
    ///
    /// A download that already ended is not an error: the answer means it is over,
    /// which is what the caller wanted either way.  A download this double never
    /// started is refused by name.
    ///
    /// # Errors
    ///
    /// [`EngineError::Refused`] when no download has that id.
    pub fn cancel_download(&self, id: &str) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        let update = state.download_mut(id)?;
        if update.status().is_terminal() {
            return Ok(());
        }
        let ended = update
            .clone()
            .with_status(DownloadStatus::Cancelled)
            .with_reason("the browser asked the engine to cancel the download");
        *update = ended.clone();
        state.download_reports.push(ended);
        Ok(())
    }

    /// Every download report the double has queued since the last call, oldest first.
    pub fn take_downloads(&self) -> Vec<DownloadUpdate> {
        std::mem::take(&mut self.state.borrow_mut().download_reports)
    }

    /// Whether this double can simulate a download.  It can: that is what a test
    /// double is for, and the answer is stated as a method rather than a capability
    /// bit because [`EngineCapability`] is the view contract's list and a download is
    /// the control plane's (M4-09).
    #[must_use]
    pub const fn supports_downloads(&self) -> bool {
        true
    }
}

/// One download's mutable state, and the one place a report is applied to it.
impl State {
    fn download_mut(&mut self, id: &str) -> Result<&mut DownloadUpdate, EngineError> {
        self.downloads
            .iter_mut()
            .find(|(known, _)| known == id)
            .map(|(_, update)| update)
            .ok_or_else(|| EngineError::Refused {
                reason: format!("the mock engine has no download called {id}"),
            })
    }

    /// Apply `change` to the running download `id` and answer the report it produced.
    ///
    /// It refuses a download that has already ended, because a late progress report
    /// describes work nobody is waiting for: a real adapter drops such a callback, and
    /// the double makes that a test's visible refusal instead of a silent no-op.
    fn change_download(
        &mut self,
        id: &str,
        change: impl FnOnce(DownloadUpdate) -> DownloadUpdate,
    ) -> Result<DownloadUpdate, EngineError> {
        let update = self.download_mut(id)?;
        if update.status().is_terminal() {
            return Err(EngineError::Refused {
                reason: format!("the download {id} has already ended"),
            });
        }
        let changed = change(update.clone());
        *update = changed.clone();
        Ok(changed)
    }
}

/// Where the double says a download would be written.
///
/// It is a constant root and not the platform's download directory: the double reads
/// no environment and touches no filesystem (see the module documentation), so this
/// is a value a test can predict, and a test that wants a real file creates one here.
pub const MOCK_DOWNLOAD_ROOT: &str = "/tmp/anansi-mock-downloads";

/// The placeholder path a simulated download reports.
fn mock_download_path(id: &str, name: &str) -> PathBuf {
    PathBuf::from(MOCK_DOWNLOAD_ROOT).join(id).join(name)
}

impl Engine for MockEngine {
    fn name(&self) -> &'static str {
        NAME
    }

    fn capabilities(&self) -> EngineCapabilities {
        self.state.borrow().capabilities
    }

    fn attach(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        if state.views.iter().any(|known| known.id == view) {
            return Err(EngineError::AlreadyAttached { view });
        }
        let site_data = state.site_data;
        state.views.push(KnownView {
            id: view,
            rect,
            scale,
            focused: false,
            url: None,
            loading: false,
            hold: false,
            serial: FrameSerial::new(0),
            find: None,
            proxy: ProxyConfig::direct(),
            storage: site_data,
        });
        state.record.push(Received::Attached { view, rect, scale });
        // A view that is attached has a surface, so it has a first frame even before
        // anything is loaded: that is what a host presents while the page is blank.
        state.queue_frame(view)
    }

    fn destroy(&mut self, view: ViewId) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require(view)?;
        state.record.push(Received::Detached { view });
        state.views.retain(|known| known.id != view);
        state.frames.retain(|frame| frame.view() != view);
        Ok(())
    }

    fn focus(&mut self, view: ViewId, focused: bool) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.view_mut(view)?.focused = focused;
        state.record.push(Received::Focused { view, focused });
        Ok(())
    }

    fn set_view_rect(&mut self, view: ViewId, rect: Rect, scale: Scale) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        let known = state.view_mut(view)?;
        known.rect = rect;
        known.scale = scale;
        state
            .record
            .push(Received::RectChanged { view, rect, scale });
        Ok(())
    }

    fn navigate(&mut self, view: ViewId, url: &str) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Navigate)?;
        state.require(view)?;
        state.record.push(Received::Navigated {
            view,
            url: url.to_owned(),
        });
        state.view_mut(view)?.url = Some(url.to_owned());
        state.events.push(ViewEvent::LoadChanged {
            view,
            state: LoadState::Started,
            url: url.to_owned(),
            error: None,
        });
        state.replay(view, url, true)
    }

    fn reload(&mut self, view: ViewId) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Reload)?;
        state.require(view)?;
        let url = state
            .view_mut(view)?
            .url
            .clone()
            .ok_or_else(|| EngineError::Refused {
                reason: "the view has not loaded a page yet, so the double has nothing to reload"
                    .to_owned(),
            })?;
        state.record.push(Received::Reloaded { view });
        state.events.push(ViewEvent::LoadChanged {
            view,
            state: LoadState::Started,
            url: url.clone(),
            error: None,
        });
        state.replay(view, &url, false)
    }

    fn stop(&mut self, view: ViewId) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Stop)?;
        let url = {
            let known = state.view_mut(view)?;
            let loading = known.loading;
            let url = known.url.clone();
            known.loading = false;
            if loading { url } else { None }
        };
        state.record.push(Received::Stopped { view });
        // Stopping a page that is loading ends that load.  Stopping one that already
        // finished (or failed) cancels nothing, so it reports nothing: a second
        // `finished` would tell the core a load ended twice.
        if let Some(url) = url {
            state.events.push(ViewEvent::LoadChanged {
                view,
                state: LoadState::Finished,
                url,
                error: None,
            });
            state.queue_frame(view)?;
        }
        Ok(())
    }

    fn set_zoom(&mut self, view: ViewId, factor: f64) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Zoom)?;
        state.require(view)?;
        if !factor.is_finite() || factor <= 0.0 {
            return Err(EngineError::Refused {
                reason: format!(
                    "the mock refuses the zoom factor {factor}: it must be finite and greater than zero"
                ),
            });
        }
        state.record.push(Received::Zoomed { view, factor });
        Ok(())
    }

    fn evaluate(&mut self, view: ViewId, script: &str) -> Result<String, EngineError> {
        let mut state = self.state.borrow_mut();
        state.require(view)?;
        state.record.push(Received::Evaluated {
            view,
            script: script.to_owned(),
        });
        match state.script.answer(script) {
            Some(answer) => Ok(answer.to_owned()),
            None => Err(EngineError::Refused {
                reason: format!(
                    "the mock's script has no answer for {script:?}: it is a test double and answers only what it was scripted to (README.md, the testing and CI chapter)"
                ),
            }),
        }
    }

    fn set_preload_scripts(&mut self, view: ViewId, scripts: &[String]) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require(view)?;
        if !scripts.is_empty() {
            state.require_capability(EngineCapability::Preload)?;
        }
        state.record.push(Received::PreloadScripts {
            view,
            scripts: scripts.to_vec(),
        });
        Ok(())
    }

    fn find(&mut self, view: ViewId, request: &FindRequest) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Find)?;
        state.require(view)?;
        state.record.push(Received::Found {
            view,
            query: request.query().to_owned(),
            forward: request.is_forward(),
            match_case: request.is_match_case(),
        });
        let title = state.page_title(view);
        let (matches, active) = search(state.view_mut(view)?, request, &title);
        // The double knows its whole page at once -- a title is not a document it has to
        // walk -- so its first report for a query is already final.
        state.events.push(ViewEvent::FindChanged {
            view,
            query: request.query().to_owned(),
            matches,
            active,
            final_update: true,
        });
        // A find paints nothing: the page is the same page, and what a find moves is the
        // selection inside it, which is not a frame.
        Ok(())
    }

    fn set_intercept_rules(&mut self, rules: &[RequestRule]) -> Result<(), EngineError> {
        self.state.borrow_mut().intercept_rules = rules.to_vec();
        Ok(())
    }

    fn set_proxy(&mut self, view: ViewId, proxy: &ProxyConfig) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Proxy)?;
        state.require(view)?;
        state.view_mut(view)?.proxy = proxy.clone();
        state.record.push(Received::Proxied {
            view,
            proxy: proxy.clone(),
        });
        Ok(())
    }

    fn clear_storage(&mut self, view: ViewId, origin: &str) -> Result<StorageReport, EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Storage)?;
        state.require(view)?;
        if origin.is_empty() {
            return Err(EngineError::Refused {
                reason: "the double needs an origin to clear, and this request named none"
                    .to_owned(),
            });
        }
        let known = state.view_mut(view)?;
        let cleared = known.storage;
        known.storage = StorageReport::empty();
        state.record.push(Received::ClearedStorage {
            view,
            origin: origin.to_owned(),
            cleared,
        });
        Ok(cleared)
    }

    fn apply_permission(
        &mut self,
        view: ViewId,
        origin: &str,
        kind: &str,
        allow: bool,
    ) -> Result<(), EngineError> {
        let mut state = self.state.borrow_mut();
        state.require_capability(EngineCapability::Permissions)?;
        state.require(view)?;
        state.record.push(Received::PermissionApplied {
            view,
            origin: origin.to_owned(),
            kind: kind.to_owned(),
            allow,
        });
        Ok(())
    }

    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError> {
        let mut state = self.state.borrow_mut();
        state.require(view)?;
        let next = state.frames.iter().position(|frame| frame.view() == view);
        Ok(next.map(|index| state.frames.remove(index)))
    }

    fn pointer(&mut self, view: ViewId, event: &PointerEvent) -> Result<(), EngineError> {
        self.state
            .borrow_mut()
            .receive(view, Input::Pointer(*event))
    }

    fn wheel(&mut self, view: ViewId, event: &WheelEvent) -> Result<(), EngineError> {
        self.state.borrow_mut().receive(view, Input::Wheel(*event))
    }

    fn key(&mut self, view: ViewId, event: &KeyEvent) -> Result<(), EngineError> {
        self.state
            .borrow_mut()
            .receive(view, Input::Key(event.clone()))
    }

    fn text(&mut self, view: ViewId, text: &str) -> Result<(), EngineError> {
        self.state
            .borrow_mut()
            .receive(view, Input::Text(text.to_owned()))
    }

    fn ime(&mut self, view: ViewId, event: &ImeEvent) -> Result<(), EngineError> {
        self.state
            .borrow_mut()
            .receive(view, Input::Ime(event.clone()))
    }

    fn scroll(&mut self, view: ViewId, event: &ScrollEvent) -> Result<(), EngineError> {
        self.state.borrow_mut().receive(view, Input::Scroll(*event))
    }

    fn drain_events(&mut self, out: &mut Vec<ViewEvent>) -> usize {
        let mut state = self.state.borrow_mut();
        let drained = state.events.len();
        out.append(&mut state.events);
        drained
    }
}

/// The double's default capability set.
#[must_use]
pub fn capabilities() -> EngineCapabilities {
    EngineCapabilities::declare(capability)
}

/// One default capability answer.
///
/// The `match` has no wildcard arm, exactly as the backends' tables do: a capability added
/// to [`EngineCapability`] is a compile error here until the double answers it, so a
/// negotiation test can never be reading a stale default.
#[must_use]
pub fn capability(capability: EngineCapability) -> Support {
    match capability {
        EngineCapability::Navigate => Support::Yes,
        EngineCapability::Reload => Support::Yes,
        EngineCapability::Stop => Support::Yes,
        EngineCapability::Zoom => Support::Yes,
        EngineCapability::Evaluate => Support::Yes,
        EngineCapability::Preload => Support::Yes,
        EngineCapability::Find => Support::Yes,
        EngineCapability::ForwardedInput => Support::Yes,
        EngineCapability::Frames => Support::Yes,
        EngineCapability::Video => Support::No { reason: VIDEO },
        EngineCapability::AccessibilityTree => Support::No {
            reason: ACCESSIBILITY_TREE,
        },
        EngineCapability::Permissions => Support::No {
            reason: "this double installs no permission handler",
        },
        EngineCapability::Devtools => Support::No {
            reason: "this double opens no inspector",
        },
        EngineCapability::Proxy => Support::Yes,
        EngineCapability::Storage => Support::Yes,
    }
}

/// The default set with `removed` answered `no`.
///
/// A test's way to say "an engine that cannot do this": the refusal carries a sentence
/// that names the double's own construction, so a backend's `EngineCannot` for it reads
/// like the same refusal a real adapter would give.
#[must_use]
pub fn without(removed: EngineCapability) -> EngineCapabilities {
    EngineCapabilities::declare(move |each| {
        if each == removed {
            Support::No { reason: REMOVED }
        } else {
            capability(each)
        }
    })
}

/// Search `known`'s page for `request`'s text: the count, the ordinal the search moves to,
/// and the state a later search of the same text advances from.
///
/// The rules are the contract's, written once here so that the double and its tests cannot
/// disagree about them: a first search starts at the first match forward and at the last
/// one backwards, a repeated search of the same text moves one match and wraps, and a
/// search for different text starts again.  A page with no match is on no match whatever
/// the direction, because there is no match to be on.
fn search(known: &mut KnownView, request: &FindRequest, title: &str) -> (u32, u32) {
    // An empty query stops the find: that is how a cancelled search is told apart from
    // one that found nothing ([`FindRequest::is_clear`]), so it leaves no state behind
    // for a later search of the same text to advance from.
    if request.is_clear() {
        known.find = None;
        return (0, 0);
    }
    let matches = occurrences(title, request.query(), request.is_match_case());
    // The same text searched with a different case rule is a different search: a find
    // bar that switches match-case asks a new question, and a new question starts at the
    // beginning (or, backwards, at the end).
    let previous = known.find.as_ref().filter(|search| {
        search.query == request.query() && search.match_case == request.is_match_case()
    });
    let active = match previous {
        _ if matches == 0 => 0,
        None if request.is_forward() => 1,
        None => matches,
        Some(search) if request.is_forward() => search.active % matches + 1,
        Some(search) if search.active <= 1 => matches,
        // A page that lost matches since the last search can leave the ordinal past the
        // count, and a report never names a match the page does not have.
        Some(search) => (search.active - 1).min(matches),
    };
    known.find = Some(Search {
        query: request.query().to_owned(),
        match_case: request.is_match_case(),
        active,
    });
    (matches, active)
}

/// How many non-overlapping occurrences of `needle` `haystack` has, ASCII-case-insensitively
/// unless `match_case` is on.
///
/// ASCII folding and not Unicode's: the double is a test double, and a test that needs a
/// page's real casing rules runs a real engine (README.md, the testing and CI chapter).  Folding ASCII is
/// also what keeps the byte offsets of the scan valid, since it maps one ASCII byte to one
/// ASCII byte and leaves every other byte alone.
fn occurrences(haystack: &str, needle: &str, match_case: bool) -> u32 {
    if needle.is_empty() {
        return 0;
    }
    let (haystack, needle) = if match_case {
        (haystack.to_owned(), needle.to_owned())
    } else {
        (haystack.to_ascii_lowercase(), needle.to_ascii_lowercase())
    };
    let mut count = 0;
    let mut from = 0;
    while let Some(found) = haystack[from..].find(needle.as_str()) {
        count += 1;
        from += found + needle.len();
    }
    count
}

/// The sentence a navigation to an unknown URL fails with.
///
/// It says *why* the double cannot answer -- no scenario, no network -- because a test
/// that reads it is testing the failure path and a reader who meets it in a log should
/// not wonder whether the browser tried to reach the network.
fn unscripted(url: &str) -> String {
    format!(
        "the mock's script has no page for {url}: it replays a scenario and has no network (README.md, the testing and CI chapter)"
    )
}

/// Why the double plays no video.
const VIDEO: &str = concat!(
    "the scripted double renders nothing, so it plays no video: it replays URL, title and ",
    "load events (README.md, the testing and CI chapter), and claiming video would let a negotiation test ",
    "believe a video path had been proved"
);

/// Why the double exports no accessibility tree.
const ACCESSIBILITY_TREE: &str = concat!(
    "the scripted double has no page, so it has no tree to describe: an accessibility tree ",
    "comes from a real renderer (README.md, the engine capability matrix), and a scripted one would be a ",
    "test double describing its own script"
);

/// Why a capability taken away by [`without`] is absent.
const REMOVED: &str = concat!(
    "the double was built without this capability on purpose, so that a test can drive the ",
    "path where an engine cannot do what a view was asked for (README.md, invariant 6)"
);
