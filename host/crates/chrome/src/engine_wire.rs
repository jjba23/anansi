// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The engine-control wire: the calls the host makes into the engine the window hosts.
//!
//! In a windowed session the WebKit adapter lives in the *window's* process (ADR-080):
//! the window is the process that owns GTK 4 and its main thread, and a native
//! `WebKitWebView` is the pane a person looks at only where that thread is.  Page
//! control stays on the control plane -- the core asks the host, the host decides -- so
//! every call the host makes into the engine has to cross the pipe the window already
//! shares with it, exactly as the state crosses in the other direction (ADR-043).
//!
//! # Why a wire and not the view types
//!
//! For the reason [`page_input`](crate::page_input) has one: the engine contract's
//! values are not serializable and should not be.  A contract that grew serde derives
//! would be a contract whose shape is a pipe format, and `anansi-view` has no
//! dependencies on purpose.  This module owns the encoding both ends use -- one JSON
//! object per line -- and converts at each end.
//!
//! # The lines
//!
//! - `engine {"id":1,"call":"navigate","view":7,"url":"…"}` -- the host asks the window
//!   to do one thing with the engine it hosts;
//! - `engine {"id":1,"result":"ok","value":…}` -- the window answers that call, and the
//!   host's [`Engine`](anansi_view::Engine) call returns it;
//! - `engine-event {"event":"title-changed","view":7,"title":"…"}` -- the window pushes
//!   one [`ViewEvent`] the engine queued, without waiting to be asked.  A load that
//!   finished while the host was not looking is still reported, and the host's frame
//!   tick does not have to ask.
//!
//! No `unsafe`, no OS conditional and no engine type: this module is data, and
//! `anansi_chrome` can be built, linted and tested with no WebKitGTK on the machine.

use std::path::PathBuf;
use std::time::Duration;

use serde::{Deserialize, Serialize};

use anansi_view::{
    DownloadStatus, DownloadUpdate, EngineCapability, EngineError, FindRequest, LoadState,
    ProxyConfig, Rect, RequestAction, RequestParty, RequestResource, RequestRule, Scale, Size,
    StorageReport, TabDisposition, ViewEvent, ViewId,
};

use crate::page_input::{PageEvent, PageInput};

/// The prefix that makes a line a request or an answer on the engine-control wire.
///
/// The state lines have no prefix (they are one JSON object with a `version`), so a
/// line a person reads at the other end of a stuck session starts with a word: `engine`
/// here, `input` for the page's input (ADR-045) and `ready`/`closed` for the window's
/// life.
pub const ENGINE_PREFIX: &str = "engine ";

/// The prefix that makes a line one view event the window's engine queued.
pub const EVENT_PREFIX: &str = "engine-event ";

/// The prefix that makes a line one download report the window's engine queued.
///
/// A download is not a view event -- it outlives the page that started it -- so it is a
/// line of its own, pushed when the adapter reports one instead of being asked for on
/// every frame tick (ADR-080).
pub const DOWNLOAD_PREFIX: &str = "engine-download ";

/// The prefix that makes a line a view's pointer shape the window's engine reported.
///
/// The pointer shape is a property of the page, not of the core's policy, so it does not
/// travel as a view event (ADR-092): the window pushes it when the adapter's cursor
/// changes, and the host reads the newest value when it shows a state.
pub const CURSOR_PREFIX: &str = "engine-cursor ";

/// The version of the engine-control wire this tree speaks.
///
/// A request carries it so a window and a host built from different commits refuse by
/// name instead of half-working: the engine-control wire is younger than the state
/// pipe and its calls are the ones a mismatch would get most badly wrong.
pub const ENGINE_WIRE_VERSION: u32 = 2;

/// One call the host makes into the engine, with the id its answer carries.
#[derive(Clone, Debug, PartialEq, Deserialize, Serialize)]
pub struct EngineRequest {
    /// The wire version, [`ENGINE_WIRE_VERSION`].
    pub version: u32,
    /// The call's own id, unique for the session and answered once.
    pub id: u64,
    /// What to do.
    #[serde(flatten)]
    pub call: EngineCall,
}

/// One rectangle as the wire spells it: the frame's own logical points.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct WireRect {
    /// The left edge.
    pub x: i32,
    /// The top edge.
    pub y: i32,
    /// The width.
    pub width: u32,
    /// The height.
    pub height: u32,
}

impl From<Rect> for WireRect {
    fn from(rect: Rect) -> Self {
        Self {
            x: rect.x,
            y: rect.y,
            width: rect.width(),
            height: rect.height(),
        }
    }
}

impl From<WireRect> for Rect {
    fn from(wire: WireRect) -> Self {
        Self::new(wire.x, wire.y, Size::new(wire.width, wire.height))
    }
}

/// One request rule as the wire spells it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct WireRule {
    /// The action's name: `block`, `allow`, `upgrade`, `redirect` or `headers`.
    pub action: String,
    /// The host pattern the rule matches.
    pub pattern: String,
    /// A redirect's address, when the action carries one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to: Option<String>,
    /// A headers rule's name/value pairs, in order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub headers: Vec<(String, String)>,
    /// A literal path-and-query prefix, when the rule has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    /// The page domains the rule includes.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub domains: Vec<String>,
    /// The page domains the rule excludes.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exclude_domains: Vec<String>,
    /// The party matcher's name, when the rule has one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub party: Option<String>,
    /// The resource types the rule matches, by name.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub types: Vec<String>,
}

impl From<&RequestRule> for WireRule {
    fn from(rule: &RequestRule) -> Self {
        Self {
            action: rule.action().name().to_owned(),
            pattern: rule.pattern().to_owned(),
            to: rule.to().map(str::to_owned),
            headers: rule.headers().to_vec(),
            path: rule.path().map(str::to_owned),
            domains: rule.domains().to_vec(),
            exclude_domains: rule.exclude_domains().to_vec(),
            party: rule.party().map(|party| party.name().to_owned()),
            types: rule
                .types()
                .iter()
                .map(|kind| kind.name().to_owned())
                .collect(),
        }
    }
}

impl WireRule {
    /// The rule as the engine contract's value, or the sentence why it is not one.
    ///
    /// # Errors
    ///
    /// A rule whose action is not one of the five, whose party or resource type
    /// is not a known name, or a redirect with no address.
    pub fn to_rule(&self) -> Result<RequestRule, String> {
        let action = match self.action.as_str() {
            "block" => RequestAction::Block,
            "allow" => RequestAction::Allow,
            "upgrade" => RequestAction::Upgrade,
            "redirect" => RequestAction::Redirect,
            "headers" => RequestAction::Headers,
            other => {
                return Err(format!(
                    "{other} is not a request action this wire knows \
                     (block, allow, upgrade, redirect or headers)"
                ));
            }
        };
        let party = match &self.party {
            None => None,
            Some(name) => Some(RequestParty::from_name(name).ok_or_else(|| {
                format!("{name} is not a request party; they are first-party and third-party")
            })?),
        };
        let mut types = Vec::with_capacity(self.types.len());
        for name in &self.types {
            types.push(RequestResource::from_name(name).ok_or_else(|| {
                format!(
                    "{name} is not a request resource type this wire knows \
                     (script, image, stylesheet, font, media, subdocument, \
                     xmlhttprequest or ping)"
                )
            })?);
        }
        let mut rule = if action == RequestAction::Headers {
            RequestRule::rewriting_headers(self.pattern.clone(), self.headers.clone())
        } else {
            RequestRule::new(action, self.pattern.clone(), self.to.clone())
        };
        if let Some(path) = &self.path {
            rule = rule.with_path(path.clone());
        }
        if !self.domains.is_empty() {
            rule = rule.with_domains(self.domains.clone());
        }
        if !self.exclude_domains.is_empty() {
            rule = rule.with_exclude_domains(self.exclude_domains.clone());
        }
        if let Some(party) = party {
            rule = rule.with_party(party);
        }
        if !types.is_empty() {
            rule = rule.with_types(types);
        }
        Ok(rule)
    }
}

/// One proxy context as the wire spells it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct WireProxy {
    /// `direct`, `http`, `https` or `socks5`.
    pub kind: String,
    /// The proxy's host, absent for a direct route.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    /// The proxy's port, absent for a direct route.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub port: Option<u16>,
}

impl From<&ProxyConfig> for WireProxy {
    fn from(proxy: &ProxyConfig) -> Self {
        Self {
            kind: proxy.kind().to_owned(),
            host: proxy.host().map(str::to_owned),
            port: proxy.port(),
        }
    }
}

impl WireProxy {
    /// The proxy as the engine contract's value, or the sentence why it is not one.
    ///
    /// # Errors
    ///
    /// A kind that is not one of the four, or one that needs a host and a port it does
    /// not carry.
    pub fn to_proxy(&self) -> Result<ProxyConfig, String> {
        if self.kind == "direct" {
            return Ok(ProxyConfig::Direct);
        }
        let (Some(host), Some(port)) = (self.host.clone(), self.port) else {
            return Err(format!(
                "a {} proxy needs a host and a port, and the line carried neither both",
                self.kind
            ));
        };
        match self.kind.as_str() {
            "http" => Ok(ProxyConfig::Http { host, port }),
            "https" => Ok(ProxyConfig::Https { host, port }),
            "socks5" => Ok(ProxyConfig::Socks5 { host, port }),
            other => Err(format!(
                "{other} is not a proxy kind this wire knows (direct, http, https or socks5)"
            )),
        }
    }
}

/// Every call the host can make into the engine the window hosts.
///
/// The list is [`anansi_view::Engine`]'s methods plus the adapter's own calls (a
/// download report, a saved page, a tracking-prevention question), because a windowed
/// session drives all of them through the window's engine.  One call per variant, one
/// verb per call, and no call carries a callback: a wire that could ask the host for
/// something mid-call would be a second control plane.
#[derive(Clone, Debug, PartialEq, Deserialize, Serialize)]
#[serde(tag = "call", rename_all = "kebab-case")]
pub enum EngineCall {
    /// Attach a view with its pane's rectangle and the display's scale.
    Attach {
        /// The view to attach.
        view: u64,
        /// The pane's rectangle in the frame's points.
        rect: WireRect,
        /// The scale, in device pixels per logical point.
        scale: f64,
    },
    /// Destroy a view.
    Destroy {
        /// The view to destroy.
        view: u64,
    },
    /// Tell the engine which view the core focused.
    Focus {
        /// The view.
        view: u64,
        /// Whether it has the keyboard.
        focused: bool,
    },
    /// Move or resize a pane.
    SetViewRect {
        /// The view.
        view: u64,
        /// The pane's new rectangle.
        rect: WireRect,
        /// The scale.
        scale: f64,
    },
    /// Load a URL in a view.
    Navigate {
        /// The view.
        view: u64,
        /// The address.
        url: String,
    },
    /// Reload a view.
    Reload {
        /// The view.
        view: u64,
    },
    /// Stop a view's load.
    Stop {
        /// The view.
        view: u64,
    },
    /// Set a view's zoom factor.
    SetZoom {
        /// The view.
        view: u64,
        /// The factor.
        factor: f64,
    },
    /// Evaluate a script in a view's page.
    Evaluate {
        /// The view.
        view: u64,
        /// The script.
        script: String,
    },
    /// Evaluate a script with a deadline of `within_ms` milliseconds.
    EvaluateWithin {
        /// The view.
        view: u64,
        /// The script.
        script: String,
        /// The deadline, in milliseconds.
        within_ms: u64,
    },
    /// Install the document-start preload scripts on a view.
    SetPreloadScripts {
        /// The view.
        view: u64,
        /// The scripts, in order.
        scripts: Vec<String>,
    },
    /// Search a view's page.
    Find {
        /// The view.
        view: u64,
        /// What to search for; empty stops the search.
        query: String,
        /// Whether the search runs forward.
        forward: bool,
        /// Whether it distinguishes case.
        match_case: bool,
    },
    /// Install the request rules every view's requests pass.
    SetInterceptRules {
        /// The rules, in the core's order.
        rules: Vec<WireRule>,
    },
    /// Give a view its own proxy context.
    SetProxy {
        /// The view.
        view: u64,
        /// The proxy.
        proxy: WireProxy,
    },
    /// Clear one origin's site data for a view.
    ClearStorage {
        /// The view.
        view: u64,
        /// The origin.
        origin: String,
    },
    /// Open a view's inspector.
    OpenDevtools {
        /// The view.
        view: u64,
    },
    /// Export a view's accessibility tree.
    AccessibilityTree {
        /// The view.
        view: u64,
    },
    /// Answer a view's queued permission request.
    ApplyPermission {
        /// The view.
        view: u64,
        /// The requesting origin.
        origin: String,
        /// The permission kind.
        kind: String,
        /// Whether it is allowed.
        allow: bool,
    },
    /// Forward one page input event.
    Input {
        /// The event, in the page input wire's own spelling (ADR-045).
        input: PageInput,
    },
    /// Every download report the engine has queued.
    TakeDownloads,
    /// Cancel one download by its id.
    CancelDownload {
        /// The download's id.
        download: String,
    },
    /// Save a view as a PDF or a screenshot.
    SavePage {
        /// The view.
        view: u64,
        /// `pdf` or `screenshot`.
        kind: String,
        /// Where to write it.
        path: String,
    },
    /// Ask whether a view's session has Intelligent Tracking Prevention on.
    TrackingPrevention {
        /// The view.
        view: u64,
    },
}

/// One download report as the wire spells it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct WireDownload {
    /// The id the adapter's host minted.
    pub id: String,
    /// The address the file came from, when the engine had one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    /// The file's name.
    pub name: String,
    /// Where the engine is writing.
    pub path: String,
    /// How many bytes are written.
    pub received: u64,
    /// The whole file's size, when the engine knows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total: Option<u64>,
    /// The status's name: `in-progress`, `completed`, `cancelled` or `failed`.
    pub status: String,
    /// The engine's sentence about the end, when it gave one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

/// The download status named `name`, when it is one this tree knows.
#[must_use]
pub fn download_status_from_name(name: &str) -> Option<DownloadStatus> {
    DownloadStatus::ALL
        .into_iter()
        .find(|status| status.name() == name)
}

impl From<&DownloadUpdate> for WireDownload {
    fn from(update: &DownloadUpdate) -> Self {
        Self {
            id: update.id().to_owned(),
            url: update.url().map(str::to_owned),
            name: update.name().to_owned(),
            path: update.path().to_string_lossy().into_owned(),
            received: update.received(),
            total: update.total(),
            status: update.status().name().to_owned(),
            reason: update.reason().map(str::to_owned),
        }
    }
}

impl WireDownload {
    /// The report as the engine contract's value, or the sentence why it is not one.
    ///
    /// # Errors
    ///
    /// A status that is not one of the four.
    pub fn to_update(&self) -> Result<DownloadUpdate, String> {
        let status = download_status_from_name(&self.status)
            .ok_or_else(|| format!("{} is not a download status this wire knows", self.status))?;
        let mut update = DownloadUpdate::new(
            self.id.clone(),
            self.name.clone(),
            PathBuf::from(&self.path),
        )
        .with_received(self.received)
        .with_status(status);
        if let Some(url) = self.url.clone() {
            update = update.with_url(url);
        }
        if let Some(total) = self.total {
            update = update.with_total(total);
        }
        if let Some(reason) = self.reason.clone() {
            update = update.with_reason(reason);
        }
        Ok(update)
    }
}

/// The one value a call answers with, when it answers with anything.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum WireValue {
    /// A string: a script's answer, or an accessibility tree.
    Text {
        /// The text.
        text: String,
    },
    /// What a clear removed, as the four counts.
    Storage {
        /// Cookies removed.
        cookies: u64,
        /// Local-storage keys removed.
        local_storage: u64,
        /// Cache entries removed.
        cache: u64,
        /// Service-worker registrations removed.
        service_workers: u64,
    },
    /// Every download report the engine had queued, oldest first.
    Downloads {
        /// The reports.
        updates: Vec<WireDownload>,
    },
    /// A yes or a no: whether a session has tracking prevention on.
    Flag {
        /// The answer.
        value: bool,
    },
}

impl From<&StorageReport> for WireValue {
    fn from(report: &StorageReport) -> Self {
        Self::Storage {
            cookies: report.cookies(),
            local_storage: report.local_storage(),
            cache: report.cache(),
            service_workers: report.service_workers(),
        }
    }
}

impl WireValue {
    /// The report a `Storage` answer carries, or `None` for another kind.
    #[must_use]
    pub fn storage(&self) -> Option<StorageReport> {
        match self {
            Self::Storage {
                cookies,
                local_storage,
                cache,
                service_workers,
            } => Some(StorageReport::new(
                *cookies,
                *local_storage,
                *cache,
                *service_workers,
            )),
            _ => None,
        }
    }

    /// The text a `Text` answer carries, or `None` for another kind.
    #[must_use]
    pub fn text(&self) -> Option<&str> {
        match self {
            Self::Text { text } => Some(text),
            _ => None,
        }
    }

    /// The flag a `Flag` answer carries, or `None` for another kind.
    #[must_use]
    pub fn flag(&self) -> Option<bool> {
        match self {
            Self::Flag { value } => Some(*value),
            _ => None,
        }
    }

    /// The download reports a `Downloads` answer carries, or the sentence why they are
    /// not reports.
    ///
    /// # Errors
    ///
    /// A report whose status the wire does not know.
    pub fn downloads(&self) -> Result<Vec<DownloadUpdate>, String> {
        match self {
            Self::Downloads { updates } => updates.iter().map(WireDownload::to_update).collect(),
            _ => Ok(Vec::new()),
        }
    }
}

/// Why a call failed, as the wire spells it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "kebab-case")]
pub enum WireError {
    /// The engine does not have the capability the call needed.
    Unsupported {
        /// Which capability, by its name.
        capability: String,
        /// Why it is missing.
        reason: String,
    },
    /// The engine has no view with this id.
    NoView {
        /// The view.
        view: u64,
    },
    /// The engine already has this view attached.
    AlreadyAttached {
        /// The view.
        view: u64,
    },
    /// The engine refused in its own words.
    Refused {
        /// The engine's sentence.
        reason: String,
    },
}

/// The capability named `name`, when it is one of the fifteen.
#[must_use]
pub fn capability_from_name(name: &str) -> Option<EngineCapability> {
    EngineCapability::ALL
        .into_iter()
        .find(|capability| capability.name() == name)
}

impl From<&EngineError> for WireError {
    fn from(error: &EngineError) -> Self {
        match error {
            EngineError::Unsupported { capability, reason } => Self::Unsupported {
                capability: capability.name().to_owned(),
                reason: (*reason).to_owned(),
            },
            EngineError::NoView { view } => Self::NoView { view: view.get() },
            EngineError::AlreadyAttached { view } => Self::AlreadyAttached { view: view.get() },
            EngineError::Refused { reason } => Self::Refused {
                reason: reason.clone(),
            },
        }
    }
}

impl WireError {
    /// The refusal as the engine contract's error.
    ///
    /// A capability name this build does not know becomes a `Refused` with the line's own
    /// sentence: the host then reports what the window said instead of losing it.
    #[must_use]
    pub fn to_error(&self) -> EngineError {
        match self {
            Self::Unsupported { capability, reason } => match capability_from_name(capability) {
                Some(capability) => EngineError::Unsupported {
                    capability,
                    reason: interned_reason(reason),
                },
                None => EngineError::Refused {
                    reason: format!("the engine does not support {capability}: {reason}"),
                },
            },
            Self::NoView { view } => EngineError::NoView {
                view: ViewId::new(*view),
            },
            Self::AlreadyAttached { view } => EngineError::AlreadyAttached {
                view: ViewId::new(*view),
            },
            Self::Refused { reason } => EngineError::Refused {
                reason: reason.clone(),
            },
        }
    }

    /// Whether this refusal is the engine's own sentence rather than a structural refusal.
    #[must_use]
    pub fn is_refusal(&self) -> bool {
        matches!(self, Self::Refused { .. })
    }
}

/// The one `&'static str` for a reason sentence that arrived on a pipe.
///
/// [`EngineError::Unsupported`] carries a `&'static str` because an adapter's reasons are
/// compiled in; a reason that crossed a wire is the window's `String`.  The set of
/// sentences an adapter can say is small and closed, so they are interned here: the first
/// time one arrives it is kept, and every later copy is the same pointer.  The cost is one
/// allocation per distinct sentence for the life of the process, and the alternative is a
/// second error type every caller would have to learn.
fn interned_reason(reason: &str) -> &'static str {
    static REASONS: std::sync::OnceLock<std::sync::Mutex<Vec<&'static str>>> =
        std::sync::OnceLock::new();
    let reasons = REASONS.get_or_init(|| std::sync::Mutex::new(Vec::new()));
    let mut reasons = reasons.lock().unwrap_or_else(|error| error.into_inner());
    if let Some(known) = reasons.iter().find(|known| **known == reason) {
        return known;
    }
    let kept: &'static str = Box::leak(reason.to_owned().into_boxed_str());
    reasons.push(kept);
    kept
}

/// What one call answered.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "result", rename_all = "kebab-case")]
pub enum EngineOutcome {
    /// The call succeeded, with the value it answers, when it answers one.
    Ok {
        /// The value.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        value: Option<WireValue>,
    },
    /// The call failed.
    Err {
        /// The refusal.
        error: WireError,
    },
}

/// The window's answer to one call.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct EngineAnswer {
    /// The call's id, as the request carried it.
    pub id: u64,
    /// What the call answered.
    #[serde(flatten)]
    pub outcome: EngineOutcome,
}

/// One view event as the wire spells it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(tag = "event", rename_all = "kebab-case")]
pub enum WireEvent {
    /// The view's URL changed.
    UrlChanged {
        /// The view.
        view: u64,
        /// The new URL.
        url: String,
    },
    /// The page reported a title.
    TitleChanged {
        /// The view.
        view: u64,
        /// The title.
        title: String,
    },
    /// The view's load state changed.
    LoadChanged {
        /// The view.
        view: u64,
        /// `started`, `finished` or `failed`.
        state: String,
        /// The URL the load is about.
        url: String,
        /// The engine's own reason when it failed.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    /// The renderer behind the view ended.
    Crashed {
        /// The view.
        view: u64,
        /// The engine's sentence about the end, when it gave one.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    /// The engine counted a find's matches.
    FindChanged {
        /// The view.
        view: u64,
        /// The query the counts belong to.
        query: String,
        /// How many matches the page has.
        matches: u32,
        /// Which match the engine is on, one-based, or 0 for none.
        active: u32,
        /// Whether the engine has finished counting.
        final_update: bool,
    },
    /// The page asked for a new tab.
    NewTabRequest {
        /// The view whose page asked.
        view: u64,
        /// The URL to open.
        url: String,
        /// `foreground` or `background`.
        disposition: String,
    },
    /// The engine is holding a page's permission request.
    PermissionRequest {
        /// The view whose page asked.
        view: u64,
        /// The canonical origin that asked.
        origin: String,
        /// The permission kind in the core's vocabulary.
        kind: String,
    },
}

/// The load state named `name`, when it is one of the three.
#[must_use]
pub fn load_state_from_name(name: &str) -> Option<LoadState> {
    LoadState::ALL
        .into_iter()
        .find(|state| state.name() == name)
}

/// The tab disposition named `name`, when it is one of the two.
#[must_use]
pub fn tab_disposition_from_name(name: &str) -> Option<TabDisposition> {
    match name {
        "foreground" => Some(TabDisposition::Foreground),
        "background" => Some(TabDisposition::Background),
        _ => None,
    }
}

impl From<&ViewEvent> for WireEvent {
    fn from(event: &ViewEvent) -> Self {
        match event {
            ViewEvent::UrlChanged { view, url } => Self::UrlChanged {
                view: view.get(),
                url: url.clone(),
            },
            ViewEvent::TitleChanged { view, title } => Self::TitleChanged {
                view: view.get(),
                title: title.clone(),
            },
            ViewEvent::LoadChanged {
                view,
                state,
                url,
                error,
            } => Self::LoadChanged {
                view: view.get(),
                state: state.name().to_owned(),
                url: url.clone(),
                error: error.clone(),
            },
            ViewEvent::Crashed { view, reason } => Self::Crashed {
                view: view.get(),
                reason: reason.clone(),
            },
            ViewEvent::FindChanged {
                view,
                query,
                matches,
                active,
                final_update,
            } => Self::FindChanged {
                view: view.get(),
                query: query.clone(),
                matches: *matches,
                active: *active,
                final_update: *final_update,
            },
            ViewEvent::NewTabRequest {
                view,
                url,
                disposition,
            } => Self::NewTabRequest {
                view: view.get(),
                url: url.clone(),
                disposition: disposition.name().to_owned(),
            },
            ViewEvent::PermissionRequest { view, origin, kind } => Self::PermissionRequest {
                view: view.get(),
                origin: origin.clone(),
                kind: kind.clone(),
            },
        }
    }
}

impl WireEvent {
    /// The event as the engine contract's value, or the sentence why it is not one.
    ///
    /// # Errors
    ///
    /// A load state or a disposition this build does not know.
    pub fn to_event(&self) -> Result<ViewEvent, String> {
        Ok(match self {
            Self::UrlChanged { view, url } => ViewEvent::UrlChanged {
                view: ViewId::new(*view),
                url: url.clone(),
            },
            Self::TitleChanged { view, title } => ViewEvent::TitleChanged {
                view: ViewId::new(*view),
                title: title.clone(),
            },
            Self::LoadChanged {
                view,
                state,
                url,
                error,
            } => ViewEvent::LoadChanged {
                view: ViewId::new(*view),
                state: load_state_from_name(state)
                    .ok_or_else(|| format!("{state} is not a load state this wire knows"))?,
                url: url.clone(),
                error: error.clone(),
            },
            Self::Crashed { view, reason } => ViewEvent::Crashed {
                view: ViewId::new(*view),
                reason: reason.clone(),
            },
            Self::FindChanged {
                view,
                query,
                matches,
                active,
                final_update,
            } => ViewEvent::FindChanged {
                view: ViewId::new(*view),
                query: query.clone(),
                matches: *matches,
                active: *active,
                final_update: *final_update,
            },
            Self::NewTabRequest {
                view,
                url,
                disposition,
            } => ViewEvent::NewTabRequest {
                view: ViewId::new(*view),
                url: url.clone(),
                disposition: tab_disposition_from_name(disposition).ok_or_else(|| {
                    format!("{disposition} is not a tab disposition this wire knows")
                })?,
            },
            Self::PermissionRequest { view, origin, kind } => ViewEvent::PermissionRequest {
                view: ViewId::new(*view),
                origin: origin.clone(),
                kind: kind.clone(),
            },
        })
    }
}

/// The pointer shape a view's page asked for, as the wire spells it.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
pub struct WireCursor {
    /// The view whose pointer shape changed.
    pub view: u64,
    /// The cursor's name, a CSS keyword and cursor-theme name.
    pub cursor: String,
}

/// One line the window wrote back: an answer to a call, an event, a cursor or a
/// download report.
#[derive(Clone, Debug, PartialEq)]
pub enum EngineLine {
    /// The window answered a call.
    Answer(EngineAnswer),
    /// The window's engine queued a view event.
    Event(ViewEvent),
    /// The window's engine queued a download report.
    Download(WireDownload),
    /// The window's engine reported a view's pointer shape.
    Cursor(WireCursor),
}

/// Read one line of the window's output that is engine traffic.
///
/// `None` is a line that is not engine traffic at all (the host has other prefixes and
/// the state pipe answers nothing).  `Some(Err(_))` is an `engine` or `engine-event`
/// line this host cannot read: a wire that disagrees with itself, which the reader
/// reports rather than dropping silently.
#[must_use]
pub fn parse_engine_line(line: &str) -> Option<Result<EngineLine, String>> {
    if let Some(json) = line.strip_prefix(ENGINE_PREFIX) {
        return Some(
            serde_json::from_str::<EngineAnswer>(json)
                .map(EngineLine::Answer)
                .map_err(|error| format!("{error}: {json}")),
        );
    }
    if let Some(json) = line.strip_prefix(EVENT_PREFIX) {
        return Some(
            serde_json::from_str::<WireEvent>(json)
                .map_err(|error| format!("{error}: {json}"))
                .and_then(|event| event.to_event())
                .map(EngineLine::Event),
        );
    }
    if let Some(json) = line.strip_prefix(DOWNLOAD_PREFIX) {
        return Some(
            serde_json::from_str::<WireDownload>(json)
                .map(EngineLine::Download)
                .map_err(|error| format!("{error}: {json}")),
        );
    }
    line.strip_prefix(CURSOR_PREFIX).map(|json| {
        serde_json::from_str::<WireCursor>(json)
            .map(EngineLine::Cursor)
            .map_err(|error| format!("{error}: {json}"))
    })
}

/// A request line, as the window reads it: the whole line including its prefix.
///
/// `None` is `line` is not a request at all; `Some(Err(_))` is a request this window
/// cannot read, which it answers by name rather than ignoring -- a host waiting for an
/// answer to a call nobody ran would wait for its deadline.
#[must_use]
pub fn parse_request_line(line: &str) -> Option<Result<EngineRequest, String>> {
    line.strip_prefix(ENGINE_PREFIX).map(|json| {
        let request = serde_json::from_str::<EngineRequest>(json)
            .map_err(|error| format!("{error}: {json}"))?;
        if request.version != ENGINE_WIRE_VERSION {
            return Err(format!(
                "the engine-control wire is version {ENGINE_WIRE_VERSION} and the line says {}",
                request.version
            ));
        }
        Ok(request)
    })
}

/// The call as the page input it carries, when it is an `Input` call.
impl EngineCall {
    /// The page input this call forwards, when it is an `Input` call.
    #[must_use]
    pub fn input(&self) -> Option<&PageInput> {
        match self {
            Self::Input { input } => Some(input),
            _ => None,
        }
    }

    /// The pane's rectangle and scale, when this call carries them.
    #[must_use]
    pub fn rect_scale(&self) -> Option<(Rect, Result<Scale, String>)> {
        match self {
            Self::Attach { rect, scale, .. } | Self::SetViewRect { rect, scale, .. } => {
                Some((Rect::from(*rect), scale_from_wire(*scale)))
            }
            _ => None,
        }
    }
}

/// A scale as the wire spells it: a positive finite number, or the sentence why not.
///
/// # Errors
///
/// A number that is not a scale: zero, negative, infinite or not a number.
pub fn scale_from_wire(factor: f64) -> Result<Scale, String> {
    let factor = factor as f32;
    Scale::new(factor).map_err(|error| error.to_string())
}

/// The find request a `Find` call carries, or the sentence why it is not one.
#[must_use]
pub fn find_request(query: &str, forward: bool, match_case: bool) -> FindRequest {
    FindRequest::new(query.to_owned())
        .forward(forward)
        .with_match_case(match_case)
}

/// The page input one input call forwards, from a contract value.
///
/// The proxy builds the same value the window's controllers build (ADR-045) and puts it
/// in an `Input` call, so one encoder serves both directions of the page's input.
#[must_use]
pub fn input_call(view: ViewId, event: PageEvent) -> EngineCall {
    EngineCall::Input {
        input: PageInput::new(view, event),
    }
}

/// How long one call may take before the host gives up on it.
///
/// A window that stops answering -- a suspended process, a toolkit stuck in a debugger --
/// is a session nobody can see, and a host that waited forever would be a browser that
/// never says why it stopped.  The value is generous on purpose: the slowest call is a
/// headless PDF or a page's first frame, and the deadline is there to turn a hang into a
/// sentence and not to bound a slow machine.
pub const ENGINE_CALL_DEADLINE: Duration = Duration::from_secs(30);

#[cfg(test)]
mod tests {
    //! The wire's own tests, with no window and no engine: every call and answer comes
    //! back as the value that was sent, the lines say what they are in words, and a line
    //! this build cannot read is an error and not a silent nothing.

    use anansi_view::{
        DownloadStatus, DownloadUpdate, EngineCapability, EngineError, LoadState, Modifiers, Point,
        PointerButton, PointerEvent, ProxyConfig, Rect, RequestAction, RequestParty,
        RequestResource, RequestRule, Scale, Size, StorageReport, TabDisposition, ViewEvent,
        ViewId,
    };

    use super::{
        ENGINE_PREFIX, ENGINE_WIRE_VERSION, EngineAnswer, EngineCall, EngineLine, EngineOutcome,
        EngineRequest, WireDownload, WireError, WireEvent, WireProxy, WireRect, WireRule,
        WireValue, find_request, parse_engine_line, parse_request_line,
    };
    use crate::page_input::{PageEvent, PageInput};

    /// One request line through the encoder and the parser.
    fn round_trip(call: EngineCall) -> EngineRequest {
        let request = EngineRequest {
            version: ENGINE_WIRE_VERSION,
            id: 41,
            call,
        };
        let line = serde_json::to_string(&request).expect("a request is serializable");
        let parseable = format!("{ENGINE_PREFIX}{line}");
        parse_request_line(&parseable)
            .expect("an engine line is a request")
            .expect("the line it wrote is one it reads")
    }

    #[test]
    fn every_call_comes_back_as_the_call_it_was() {
        let rect = Rect::new(4, 5, Size::new(640, 480));
        let view = ViewId::new(7);
        let calls = vec![
            EngineCall::Attach {
                view: view.get(),
                rect: WireRect::from(rect),
                scale: 1.5,
            },
            EngineCall::Destroy { view: view.get() },
            EngineCall::Focus {
                view: view.get(),
                focused: true,
            },
            EngineCall::SetViewRect {
                view: view.get(),
                rect: WireRect::from(rect),
                scale: 1.0,
            },
            EngineCall::Navigate {
                view: view.get(),
                url: "https://example.org/".to_owned(),
            },
            EngineCall::Reload { view: view.get() },
            EngineCall::Stop { view: view.get() },
            EngineCall::SetZoom {
                view: view.get(),
                factor: 1.25,
            },
            EngineCall::Evaluate {
                view: view.get(),
                script: "document.title".to_owned(),
            },
            EngineCall::EvaluateWithin {
                view: view.get(),
                script: "1".to_owned(),
                within_ms: 250,
            },
            EngineCall::SetPreloadScripts {
                view: view.get(),
                scripts: vec!["window.preload = true;".to_owned()],
            },
            EngineCall::Find {
                view: view.get(),
                query: "anansi".to_owned(),
                forward: true,
                match_case: false,
            },
            EngineCall::SetInterceptRules {
                rules: vec![WireRule {
                    action: "block".to_owned(),
                    pattern: "ads.example".to_owned(),
                    to: None,
                    headers: Vec::new(),
                    path: None,
                    domains: Vec::new(),
                    exclude_domains: Vec::new(),
                    party: None,
                    types: Vec::new(),
                }],
            },
            EngineCall::SetProxy {
                view: view.get(),
                proxy: WireProxy {
                    kind: "socks5".to_owned(),
                    host: Some("127.0.0.1".to_owned()),
                    port: Some(9050),
                },
            },
            EngineCall::ClearStorage {
                view: view.get(),
                origin: "https://example.org".to_owned(),
            },
            EngineCall::OpenDevtools { view: view.get() },
            EngineCall::AccessibilityTree { view: view.get() },
            EngineCall::ApplyPermission {
                view: view.get(),
                origin: "https://example.org".to_owned(),
                kind: "microphone".to_owned(),
                allow: false,
            },
            EngineCall::Input {
                input: PageInput::new(
                    view,
                    PageEvent::Pointer(
                        PointerEvent::pressed(Point::new(3, 4), PointerButton::Primary)
                            .with_modifiers(Modifiers::new().with_shift()),
                    ),
                ),
            },
            EngineCall::TakeDownloads,
            EngineCall::CancelDownload {
                download: "d1".to_owned(),
            },
            EngineCall::SavePage {
                view: view.get(),
                kind: "pdf".to_owned(),
                path: "/tmp/page.pdf".to_owned(),
            },
            EngineCall::TrackingPrevention { view: view.get() },
        ];
        for call in calls {
            assert_eq!(
                round_trip(call.clone()).call,
                call,
                "{call:?} must survive the wire"
            );
        }
    }

    #[test]
    fn the_line_names_the_call_in_words() {
        let line = serde_json::to_string(&EngineRequest {
            version: ENGINE_WIRE_VERSION,
            id: 3,
            call: EngineCall::Navigate {
                view: 7,
                url: "https://example.org/".to_owned(),
            },
        })
        .expect("a request is serializable");
        assert!(line.contains("\"call\":\"navigate\""), "the line is {line}");
        assert!(
            line.contains(&format!("\"version\":{ENGINE_WIRE_VERSION}")),
            "the line is {line}"
        );
        assert!(line.contains("\"id\":3"), "the line is {line}");
    }

    #[test]
    fn an_answer_carries_its_id_and_either_a_value_or_a_refusal() {
        let ok = EngineAnswer {
            id: 9,
            outcome: EngineOutcome::Ok {
                value: Some(WireValue::Text {
                    text: "anansi".to_owned(),
                }),
            },
        };
        let line = format!(
            "{ENGINE_PREFIX}{}",
            serde_json::to_string(&ok).expect("an answer is serializable")
        );
        assert_eq!(
            parse_engine_line(&line)
                .expect("an engine line")
                .expect("a readable answer"),
            EngineLine::Answer(ok)
        );

        let refused = EngineAnswer {
            id: 10,
            outcome: EngineOutcome::Err {
                error: WireError::Refused {
                    reason: "no such view".to_owned(),
                },
            },
        };
        let line = format!(
            "{ENGINE_PREFIX}{}",
            serde_json::to_string(&refused).expect("an answer is serializable")
        );
        assert_eq!(
            parse_engine_line(&line).expect("an engine line"),
            Ok(EngineLine::Answer(refused))
        );
    }

    #[test]
    fn an_error_comes_back_as_the_error_it_was() {
        for error in [
            EngineError::NoView {
                view: ViewId::new(2),
            },
            EngineError::AlreadyAttached {
                view: ViewId::new(2),
            },
            EngineError::Refused {
                reason: "the engine said no".to_owned(),
            },
        ] {
            let wire = WireError::from(&error);
            assert_eq!(wire.to_error(), error, "{error:?} must round-trip");
        }
    }

    #[test]
    fn an_unsupported_refusal_names_the_capability_it_was() {
        for capability in EngineCapability::ALL {
            let name = capability.name();
            assert_eq!(
                super::capability_from_name(name),
                Some(capability),
                "every capability's name maps back to it"
            );
        }
        let error = EngineError::Unsupported {
            capability: EngineCapability::Preload,
            reason: "this engine has no preload path",
        };
        let wire = WireError::from(&error);
        assert_eq!(
            wire,
            WireError::Unsupported {
                capability: "preload".to_owned(),
                reason: "this engine has no preload path".to_owned(),
            }
        );
        match wire.to_error() {
            EngineError::Unsupported {
                capability, reason, ..
            } => {
                assert_eq!(capability, EngineCapability::Preload);
                assert_eq!(reason, "this engine has no preload path");
            }
            other => panic!("an unsupported refusal stayed unsupported: {other:?}"),
        }
    }

    #[test]
    fn a_rule_a_proxy_and_a_rect_keep_their_meaning() {
        let rule = RequestRule::new(RequestAction::Block, "ads.example", None);
        let wire = WireRule::from(&rule);
        assert_eq!(
            wire.to_rule().expect("a block rule is one"),
            rule,
            "a block rule survives the wire"
        );
        let headers = RequestRule::rewriting_headers(
            "example.org",
            vec![
                ("X-Test".to_owned(), "1".to_owned()),
                ("Accept-Language".to_owned(), "en".to_owned()),
            ],
        );
        assert_eq!(
            WireRule::from(&headers).to_rule().expect("a headers rule"),
            headers,
            "a headers rule keeps its pairs in order"
        );
        let redirect = RequestRule::new(
            RequestAction::Redirect,
            "example.org",
            Some("https://example.net/".to_owned()),
        );
        assert_eq!(
            WireRule::from(&redirect)
                .to_rule()
                .expect("a redirect rule"),
            redirect
        );
        let allow = RequestRule::new(RequestAction::Allow, "ads.example", None)
            .with_path("/ads/")
            .with_domains(["site.example".to_owned()])
            .with_exclude_domains(["sub.site.example".to_owned()])
            .with_party(RequestParty::ThirdParty)
            .with_types([RequestResource::Script, RequestResource::XmlHttpRequest]);
        let wire = WireRule::from(&allow);
        assert_eq!(wire.action, "allow");
        assert_eq!(wire.party.as_deref(), Some("third-party"));
        assert_eq!(
            wire.to_rule().expect("an allow rule with matchers"),
            allow,
            "every matcher survives the wire"
        );
        assert!(
            WireRule {
                action: "block".to_owned(),
                pattern: "example.org".to_owned(),
                to: None,
                headers: Vec::new(),
                path: None,
                domains: Vec::new(),
                exclude_domains: Vec::new(),
                party: Some("second-party".to_owned()),
                types: Vec::new(),
            }
            .to_rule()
            .is_err(),
            "an unknown party is refused by name"
        );
        assert!(
            WireRule {
                action: "block".to_owned(),
                pattern: "example.org".to_owned(),
                to: None,
                headers: Vec::new(),
                path: None,
                domains: Vec::new(),
                exclude_domains: Vec::new(),
                party: None,
                types: vec!["object".to_owned()],
            }
            .to_rule()
            .is_err(),
            "an unknown resource type is refused by name"
        );
        assert!(
            WireRule {
                action: "teleport".to_owned(),
                pattern: "example.org".to_owned(),
                to: None,
                headers: Vec::new(),
                path: None,
                domains: Vec::new(),
                exclude_domains: Vec::new(),
                party: None,
                types: Vec::new(),
            }
            .to_rule()
            .is_err(),
            "an unknown action is refused by name"
        );

        for proxy in [
            ProxyConfig::Direct,
            ProxyConfig::Http {
                host: "proxy.example".to_owned(),
                port: 8080,
            },
            ProxyConfig::Https {
                host: "proxy.example".to_owned(),
                port: 8443,
            },
            ProxyConfig::Socks5 {
                host: "127.0.0.1".to_owned(),
                port: 9050,
            },
        ] {
            let wire = WireProxy::from(&proxy);
            assert_eq!(wire.to_proxy().expect("a proxy"), proxy);
        }
        assert!(
            WireProxy {
                kind: "socks5".to_owned(),
                host: Some("127.0.0.1".to_owned()),
                port: None,
            }
            .to_proxy()
            .is_err(),
            "a proxy without a port is refused by name"
        );

        let rect = Rect::new(-3, 8, Size::new(200, 100));
        assert_eq!(Rect::from(WireRect::from(rect)), rect);
    }

    #[test]
    fn every_view_event_comes_back_as_the_event_it_was() {
        let events = vec![
            ViewEvent::UrlChanged {
                view: ViewId::new(7),
                url: "https://example.org/".to_owned(),
            },
            ViewEvent::TitleChanged {
                view: ViewId::new(7),
                title: "Example".to_owned(),
            },
            ViewEvent::LoadChanged {
                view: ViewId::new(7),
                state: LoadState::Finished,
                url: "https://example.org/".to_owned(),
                error: None,
            },
            ViewEvent::LoadChanged {
                view: ViewId::new(7),
                state: LoadState::Failed,
                url: "https://example.org/".to_owned(),
                error: Some("connection refused".to_owned()),
            },
            ViewEvent::Crashed {
                view: ViewId::new(7),
                reason: Some("terminated".to_owned()),
            },
            ViewEvent::FindChanged {
                view: ViewId::new(7),
                query: "anansi".to_owned(),
                matches: 3,
                active: 2,
                final_update: true,
            },
            ViewEvent::NewTabRequest {
                view: ViewId::new(7),
                url: "https://example.net/".to_owned(),
                disposition: TabDisposition::Foreground,
            },
            ViewEvent::PermissionRequest {
                view: ViewId::new(7),
                origin: "https://example.org".to_owned(),
                kind: "notifications".to_owned(),
            },
        ];
        for event in events {
            let wire = WireEvent::from(&event);
            assert_eq!(
                wire.to_event().expect("the event it wrote"),
                event,
                "{event:?} must survive the wire"
            );
            let line = format!(
                "{}{}",
                super::EVENT_PREFIX,
                serde_json::to_string(&wire).expect("an event is serializable")
            );
            assert_eq!(
                parse_engine_line(&line).expect("an engine line"),
                Ok(EngineLine::Event(event)),
                "the line names the event it carries"
            );
        }
    }

    #[test]
    fn a_storage_report_and_a_download_list_come_back() {
        let report = StorageReport::new(2, 3, 5, 7);
        let value = WireValue::from(&report);
        assert_eq!(value.storage(), Some(report));

        let update = DownloadUpdate::new("d1", "manual.pdf", "/tmp/manual.pdf")
            .with_url("https://example.org/manual.pdf")
            .with_received(120)
            .with_total(400)
            .with_status(DownloadStatus::Completed);
        let wire = WireDownload::from(&update);
        assert_eq!(wire.status, "completed");
        assert_eq!(wire.to_update().expect("a download"), update);
        let value = WireValue::Downloads {
            updates: vec![wire],
        };
        assert_eq!(
            value.downloads().expect("a download list"),
            vec![update],
            "a download list survives the wire"
        );
    }

    #[test]
    fn a_pushed_download_report_is_read_from_its_engine_download_line() {
        let update = DownloadUpdate::new("d4", "manual.pdf", "/tmp/manual.pdf")
            .with_url("https://example.org/manual.pdf")
            .with_received(400)
            .with_total(400)
            .with_status(DownloadStatus::Completed);
        let wire = WireDownload::from(&update);
        let line = format!(
            "{}{}",
            super::DOWNLOAD_PREFIX,
            serde_json::to_string(&wire).expect("a download is serializable")
        );
        assert_eq!(
            parse_engine_line(&line).expect("an engine line"),
            Ok(EngineLine::Download(wire)),
            "an engine-download line carries the report the adapter pushed"
        );
    }

    #[test]
    fn a_cursor_line_names_its_view_and_shape() {
        let parsed = parse_engine_line("engine-cursor {\"view\":3,\"cursor\":\"pointer\"}")
            .expect("a cursor line")
            .expect("a well-formed cursor line");
        match parsed {
            EngineLine::Cursor(cursor) => {
                assert_eq!(cursor.view, 3);
                assert_eq!(cursor.cursor, "pointer");
            }
            other => panic!("a cursor line was read as {other:?}"),
        }
    }

    #[test]
    fn a_line_that_is_not_engine_traffic_is_not_read_as_one() {
        assert!(parse_engine_line("ready").is_none());
        assert!(parse_engine_line("input {\"kind\":\"text\"}").is_none());
        assert!(
            parse_engine_line("engine {not json}")
                .expect("an engine line")
                .is_err(),
            "a malformed answer is an error and not a silent nothing"
        );
        assert!(
            parse_engine_line("engine-event {\"event\":\"teleported\",\"view\":1}")
                .expect("an event line")
                .is_err(),
            "an unknown event is refused by name"
        );
    }

    #[test]
    fn a_request_of_another_wire_version_is_refused_by_name() {
        let line = format!(
            "{ENGINE_PREFIX}{}",
            serde_json::to_string(&EngineRequest {
                version: ENGINE_WIRE_VERSION + 1,
                id: 1,
                call: EngineCall::TakeDownloads,
            })
            .expect("a request is serializable")
        );
        let refused = parse_request_line(&line)
            .expect("an engine line")
            .expect_err("another version is refused");
        assert!(
            refused.contains("version"),
            "the sentence names it: {refused}"
        );
    }

    #[test]
    fn a_find_request_is_the_one_the_contract_builds() {
        let find = find_request("anansi", false, true);
        assert_eq!(find.query(), "anansi");
        assert!(!find.is_forward());
        assert!(find.is_match_case());
        assert!(!find.is_clear());

        let clear = find_request("", true, false);
        assert!(clear.is_clear(), "an empty query stops the search");
    }

    #[test]
    fn a_scale_and_a_rect_travel_as_a_pane() {
        let call = EngineCall::Attach {
            view: 1,
            rect: WireRect {
                x: 16,
                y: 32,
                width: 800,
                height: 600,
            },
            scale: 1.25,
        };
        let (rect, scale) = call.rect_scale().expect("an attach carries a pane");
        assert_eq!(rect, Rect::new(16, 32, Size::new(800, 600)));
        assert_eq!(
            scale.expect("1.25 is a scale"),
            Scale::new(1.25).expect("finite")
        );
        assert!(call.input().is_none(), "an attach forwards no page input");
    }
}
