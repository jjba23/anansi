// anansi-view -- the display contract every engine view implements.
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
//! README.md, invariant 2 says the view backend never calls the core to draw, route a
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
//! The engine is a process plus an adapter (README.md, the engine layer).  This trait is the
//! seam the *view* layer needs and nothing more: navigating, reloading, stopping,
//! zooming, evaluating script, finding text, giving a view its own proxy context and
//! reporting events are here because a view cannot be driven without them -- a find is a property of one page in one view, and its
//! count is worthless without the view it was counted in (M2-04) -- while downloads,
//! permissions, cookies, print and devtools belong to the control plane (the three planes) and
//! the engine's own richer trait, which the engine adapters own (M0-06 onwards).

use std::fmt;
use std::time::Duration;

use crate::capabilities::Support;
use crate::frame::Frame;
use crate::geometry::{Rect, Scale, Size};
use crate::ids::ViewId;
use crate::input::{Cursor, ImeEvent, KeyEvent, PointerEvent, ScrollEvent, WheelEvent};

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
    /// The engine can run a script in a document *before* the document starts
    /// (a document-start preload), for the content rules a mode asks for at that
    /// moment.
    Preload,
    /// The engine can search the view's page for text, move to a match and report how
    /// many matches the page has.
    Find,
    /// The engine accepts forwarded pointer, wheel, key, text, IME and scroll input.
    ForwardedInput,
    /// The engine produces frames to present.
    Frames,
    /// The engine plays the page's video.
    Video,
    /// The engine can export the page's accessibility tree.
    AccessibilityTree,
    /// The engine can ask for, and apply an answer to, a page's permission request.
    Permissions,
    /// The engine can open an inspector for the page.
    Devtools,
    /// The engine can reach the network through a proxy context for a view.
    Proxy,
    /// The engine can clear one origin's site data for a view.
    Storage,
}

impl EngineCapability {
    /// Every engine capability, in the order a report prints them.
    pub const ALL: [Self; 15] = [
        Self::Navigate,
        Self::Reload,
        Self::Stop,
        Self::Zoom,
        Self::Evaluate,
        Self::Preload,
        Self::Find,
        Self::ForwardedInput,
        Self::Frames,
        Self::Video,
        Self::AccessibilityTree,
        Self::Permissions,
        Self::Devtools,
        Self::Proxy,
        Self::Storage,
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
            Self::Preload => "preload",
            Self::Find => "find",
            Self::ForwardedInput => "forwarded-input",
            Self::Frames => "frames",
            Self::Video => "video",
            Self::AccessibilityTree => "accessibility-tree",
            Self::Permissions => "permissions",
            Self::Devtools => "devtools",
            Self::Proxy => "proxy",
            Self::Storage => "storage",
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
            Self::Preload => 5,
            Self::Find => 6,
            Self::ForwardedInput => 7,
            Self::Frames => 8,
            Self::Video => 9,
            Self::AccessibilityTree => 10,
            Self::Permissions => 11,
            Self::Devtools => 12,
            Self::Proxy => 13,
            Self::Storage => 14,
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
    /// (README.md, the IPC).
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
/// the active tab (README.md, the tabs).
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

/// What one find asks an engine's page for.
///
/// It is the contract's own value and not a set of arguments on [`Engine::find`] so that
/// a caller, an engine adapter and a test all spell a search the same way, and so that
/// the host can record the query it last sent to a view (which is what a report echoes
/// back).
///
/// # What a request is not
///
/// It carries no regular-expression flag.  No engine's native find takes one -- Chromium's
/// is literal text, as WebKit's and Servo's are (README.md, the engine capability matrix) -- so a regular
/// expression is not something an engine is asked for: a host that must support one
/// searches with a content script in the page instead, and that decision belongs to the
/// host, not to the engine's contract (M2-04).
///
/// An empty query is not a search: it *stops* the find, which is how a cancelled search is
/// told apart from one that found nothing, and why [`FindRequest::is_clear`] exists.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct FindRequest {
    query: String,
    forward: bool,
    match_case: bool,
}

impl FindRequest {
    /// A forward, case-insensitive search for `query`.
    ///
    /// Those are the defaults a browser's find bar starts with: a person typing into it
    /// expects the next match, and expects "the" to find "The".
    #[must_use]
    pub fn new(query: impl Into<String>) -> Self {
        Self {
            query: query.into(),
            forward: true,
            match_case: false,
        }
    }

    /// The same search, run backward from the current match.
    #[must_use]
    pub fn backwards(mut self) -> Self {
        self.forward = false;
        self
    }

    /// The same search, run forward or backward as `forward` says.
    ///
    /// It is what a caller that decoded the orientation from a message uses; the two
    /// named constructors above are for callers that know which way they mean.
    #[must_use]
    pub fn forward(mut self, forward: bool) -> Self {
        self.forward = forward;
        self
    }

    /// The same search, distinguishing upper and lower case when `match_case` is true.
    #[must_use]
    pub fn with_match_case(mut self, match_case: bool) -> Self {
        self.match_case = match_case;
        self
    }

    /// The text to search for, as the person typed it.
    #[must_use]
    pub fn query(&self) -> &str {
        &self.query
    }

    /// Whether the search runs forward from the current match.
    #[must_use]
    pub const fn is_forward(&self) -> bool {
        self.forward
    }

    /// Whether the search distinguishes upper and lower case.
    #[must_use]
    pub const fn is_match_case(&self) -> bool {
        self.match_case
    }

    /// Whether this request stops the find instead of starting one.
    #[must_use]
    pub fn is_clear(&self) -> bool {
        self.query.is_empty()
    }
}

/// What clearing one origin's site data removed, as counts.
///
/// The counts are the engine's answer, not the host's guess.  A browser that said
/// "cleared" without saying what it cleared would leave a person unable to tell a
/// store that was already empty from a store the engine failed to reach.  Each count
/// is the number of entries the engine removed -- cookies, local-storage keys, cache
/// entries and service-worker registrations -- and zero is an answer, not a missing one.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct StorageReport {
    cookies: u64,
    local_storage: u64,
    cache: u64,
    service_workers: u64,
}

impl StorageReport {
    /// A report with the four counts an engine answers.
    #[must_use]
    pub const fn new(cookies: u64, local_storage: u64, cache: u64, service_workers: u64) -> Self {
        Self {
            cookies,
            local_storage,
            cache,
            service_workers,
        }
    }

    /// A report of a clear that removed nothing.
    #[must_use]
    pub const fn empty() -> Self {
        Self::new(0, 0, 0, 0)
    }

    /// How many cookies the clear removed.
    #[must_use]
    pub const fn cookies(&self) -> u64 {
        self.cookies
    }

    /// How many local-storage keys the clear removed.
    #[must_use]
    pub const fn local_storage(&self) -> u64 {
        self.local_storage
    }

    /// How many cache entries the clear removed.
    #[must_use]
    pub const fn cache(&self) -> u64 {
        self.cache
    }

    /// How many service-worker registrations the clear removed.
    #[must_use]
    pub const fn service_workers(&self) -> u64 {
        self.service_workers
    }

    /// Every count added together, saturating at a whole number's maximum.
    #[must_use]
    pub const fn total(&self) -> u64 {
        self.cookies
            .saturating_add(self.local_storage)
            .saturating_add(self.cache)
            .saturating_add(self.service_workers)
    }

    /// Whether the clear removed nothing at all.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.total() == 0
    }
}

/// How an engine should reach the network for one view.
///
/// A proxy context is a property of the view's request context, not of the page: the
/// engine opens connections for this view through `proxy`, and a navigation after the
/// call uses it.  `Direct` is the engine's default route, and setting it clears a
/// proxy a view had.
///
/// The transport is all an engine needs to know.  Tor is a SOCKS5 endpoint at a known
/// address, so the core resolves its Tor context to [`ProxyConfig::Socks5`] before it
/// crosses this boundary: a rendering engine has no business knowing why a proxy is
/// there (README.md, the engine capability matrix).  HTTP and HTTPS proxies are the other two schemes
/// Chromium and WebKit accept.
///
/// The value does not validate its host: the host parses the wire's fields and
/// refuses a bad one before it gets here, and an adapter that receives a value has
/// already been given a well-formed endpoint.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ProxyConfig {
    /// No proxy: the engine's own route to the network.
    Direct,
    /// An HTTP proxy at `host:port`.
    Http {
        /// The proxy's host.
        host: String,
        /// The proxy's port.
        port: u16,
    },
    /// An HTTPS proxy at `host:port`.
    Https {
        /// The proxy's host.
        host: String,
        /// The proxy's port.
        port: u16,
    },
    /// A SOCKS5 proxy at `host:port`.
    Socks5 {
        /// The proxy's host.
        host: String,
        /// The proxy's port.
        port: u16,
    },
}

impl ProxyConfig {
    /// The engine's direct route.
    #[must_use]
    pub const fn direct() -> Self {
        Self::Direct
    }

    /// The proxy's scheme, as `protocol/schema.json` spells it: `direct`, `http`,
    /// `https` or `socks5`.
    #[must_use]
    pub const fn kind(&self) -> &'static str {
        match self {
            Self::Direct => "direct",
            Self::Http { .. } => "http",
            Self::Https { .. } => "https",
            Self::Socks5 { .. } => "socks5",
        }
    }

    /// The proxy's host, or `None` for a direct route.
    #[must_use]
    pub fn host(&self) -> Option<&str> {
        match self {
            Self::Direct => None,
            Self::Http { host, .. } | Self::Https { host, .. } | Self::Socks5 { host, .. } => {
                Some(host)
            }
        }
    }

    /// The proxy's port, or `None` for a direct route.
    #[must_use]
    pub const fn port(&self) -> Option<u16> {
        match self {
            Self::Direct => None,
            Self::Http { port, .. } | Self::Https { port, .. } | Self::Socks5 { port, .. } => {
                Some(*port)
            }
        }
    }

    /// Whether this is the engine's direct route.
    #[must_use]
    pub const fn is_direct(&self) -> bool {
        matches!(self, Self::Direct)
    }
}

/// What one request rule does with a matching request.
///
/// The five actions are the policy bundle's (`intercept[].action`): `Block`
/// refuses the request, `Allow` is an exception that wins over every matching
/// block rule, `Upgrade` rewrites its scheme to `https`, `Redirect` sends it to
/// the address in [`RequestRule::to`], and `Headers` sets the request headers in
/// [`RequestRule::headers`].  They are engine-neutral data: the core compiles
/// the rule, the host decodes it, and an adapter applies it without knowing
/// which mode asked for it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RequestAction {
    /// Refuse the request; it never reaches the network.
    Block,
    /// Allow a request a block rule would otherwise match.
    Allow,
    /// Rewrite the request's scheme from `http` to `https`.
    Upgrade,
    /// Send the request to another address.
    Redirect,
    /// Set or replace request headers before the request leaves the browser.
    Headers,
}

impl RequestAction {
    /// The action's name, as `protocol/schema.json` and a policy bundle spell it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Block => "block",
            Self::Allow => "allow",
            Self::Upgrade => "upgrade",
            Self::Redirect => "redirect",
            Self::Headers => "headers",
        }
    }
}

/// Which party a request is relative to its top-level page.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RequestParty {
    /// Same site as the page.
    FirstParty,
    /// Another site than the page.
    ThirdParty,
}

impl RequestParty {
    /// The party's name, as a policy bundle spells it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::FirstParty => "first-party",
            Self::ThirdParty => "third-party",
        }
    }

    /// The party a name on the wire means, or `None`.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "first-party" => Some(Self::FirstParty),
            "third-party" => Some(Self::ThirdParty),
            _ => None,
        }
    }
}

/// The resource kinds an intercept rule can match by type.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RequestResource {
    /// A script or JSON request.
    Script,
    /// An image.
    Image,
    /// A stylesheet.
    Stylesheet,
    /// A font.
    Font,
    /// Audio or video.
    Media,
    /// A child document or frame.
    Subdocument,
    /// An XMLHttpRequest or fetch.
    XmlHttpRequest,
    /// A beacon or ping.
    Ping,
}

impl RequestResource {
    /// The resource's name, as a policy bundle spells it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Script => "script",
            Self::Image => "image",
            Self::Stylesheet => "stylesheet",
            Self::Font => "font",
            Self::Media => "media",
            Self::Subdocument => "subdocument",
            Self::XmlHttpRequest => "xmlhttprequest",
            Self::Ping => "ping",
        }
    }

    /// The resource a name on the wire means, or `None`.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "script" => Some(Self::Script),
            "image" => Some(Self::Image),
            "stylesheet" => Some(Self::Stylesheet),
            "font" => Some(Self::Font),
            "media" => Some(Self::Media),
            "subdocument" => Some(Self::Subdocument),
            "xmlhttprequest" => Some(Self::XmlHttpRequest),
            "ping" => Some(Self::Ping),
            _ => None,
        }
    }
}

/// One request rule, as the engine applies it.
///
/// `pattern` is a host pattern: a request matches when its host is the pattern
/// or a subdomain of it, so `ads.example` blocks `ads.example` and
/// `cdn.ads.example` but not `notads.example`.  A rule never matches a URL with
/// no authority, because a host pattern is a statement about a host.
///
/// The optional matchers narrow that host match: `path` is a literal prefix of
/// the request URL's path and query, `domains` and `exclude_domains` compare
/// the top-level page's host, `party` compares the request host's site with the
/// page's site, and `types` requires the engine's resource kind.  A rule with a
/// matcher the engine context cannot supply does not match: an unknown page or
/// resource kind is a refusal to guess, not a wider match.
///
/// `to` is the address a redirect sends the request to and is `None` for the
/// other actions.  An upgrade keeps the rest of the URL and changes only the
/// scheme.  A headers rule's `headers` are the name/value pairs it sets; an
/// adapter replaces a header the page or the engine already set rather than
/// sending both.  An `Allow` rule wins over any matching rule regardless of
/// order; among the other actions the first matching rule wins.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RequestRule {
    action: RequestAction,
    pattern: String,
    to: Option<String>,
    headers: Vec<(String, String)>,
    path: Option<String>,
    domains: Vec<String>,
    exclude_domains: Vec<String>,
    party: Option<RequestParty>,
    types: Vec<RequestResource>,
}

impl RequestRule {
    /// One rule: `action` applied to requests whose host matches `pattern`, with
    /// `to` naming a redirect's address.
    #[must_use]
    pub fn new(action: RequestAction, pattern: impl Into<String>, to: Option<String>) -> Self {
        Self {
            action,
            pattern: pattern.into(),
            to,
            headers: Vec::new(),
            path: None,
            domains: Vec::new(),
            exclude_domains: Vec::new(),
            party: None,
            types: Vec::new(),
        }
    }

    /// A headers rule: set `headers` on requests whose host matches `pattern`.
    ///
    /// The pairs are applied in the order given, and each replaces a header of
    /// the same name the page or the engine already set.  An empty slice is a
    /// rule that does nothing, which the policy decoder refuses before it
    /// reaches an adapter.
    #[must_use]
    pub fn rewriting_headers(
        pattern: impl Into<String>,
        headers: impl IntoIterator<Item = (String, String)>,
    ) -> Self {
        Self {
            action: RequestAction::Headers,
            pattern: pattern.into(),
            to: None,
            headers: headers.into_iter().collect(),
            path: None,
            domains: Vec::new(),
            exclude_domains: Vec::new(),
            party: None,
            types: Vec::new(),
        }
    }

    /// Add a literal URL path-and-query prefix matcher.
    #[must_use]
    pub fn with_path(mut self, path: impl Into<String>) -> Self {
        self.path = Some(path.into());
        self
    }

    /// Require the top-level page to match one of `domains` or a subdomain.
    #[must_use]
    pub fn with_domains(mut self, domains: impl IntoIterator<Item = String>) -> Self {
        self.domains = domains.into_iter().collect();
        self
    }

    /// Require the top-level page not to match any of `domains` or a subdomain.
    #[must_use]
    pub fn with_exclude_domains(mut self, domains: impl IntoIterator<Item = String>) -> Self {
        self.exclude_domains = domains.into_iter().collect();
        self
    }

    /// Require the request to be from `party` relative to the top-level page.
    #[must_use]
    pub fn with_party(mut self, party: RequestParty) -> Self {
        self.party = Some(party);
        self
    }

    /// Require the engine's resource kind to be one of `types`.
    #[must_use]
    pub fn with_types(mut self, types: impl IntoIterator<Item = RequestResource>) -> Self {
        self.types = types.into_iter().collect();
        self
    }

    /// What this rule does with a matching request.
    #[must_use]
    pub const fn action(&self) -> RequestAction {
        self.action
    }

    /// The host pattern this rule matches.
    #[must_use]
    pub fn pattern(&self) -> &str {
        &self.pattern
    }

    /// The address a redirect sends a matching request to, or `None`.
    #[must_use]
    pub fn to(&self) -> Option<&str> {
        self.to.as_deref()
    }

    /// The name/value pairs a headers rule sets, in the order they are applied.
    ///
    /// It is empty for every other action.
    #[must_use]
    pub fn headers(&self) -> &[(String, String)] {
        &self.headers
    }

    /// The literal path-prefix matcher, when the rule has one.
    #[must_use]
    pub fn path(&self) -> Option<&str> {
        self.path.as_deref()
    }

    /// The page domains the rule includes, empty when it includes every page.
    #[must_use]
    pub fn domains(&self) -> &[String] {
        &self.domains
    }

    /// The page domains the rule excludes.
    #[must_use]
    pub fn exclude_domains(&self) -> &[String] {
        &self.exclude_domains
    }

    /// The party matcher, when the rule has one.
    #[must_use]
    pub const fn party(&self) -> Option<RequestParty> {
        self.party
    }

    /// The resource-type matcher, empty when it matches every type.
    #[must_use]
    pub fn types(&self) -> &[RequestResource] {
        &self.types
    }

    /// Whether this rule matches `url`'s host alone, with no page or type.
    ///
    /// A rule with a domain, party or type matcher does not match without that
    /// context.  This is the one host matcher every adapter shares, so two
    /// engines cannot disagree about what a pattern covers.
    #[must_use]
    pub fn matches_url(&self, url: &str) -> bool {
        self.matches_request(url, None, None)
    }

    /// Whether this rule matches a request in its page and resource context.
    ///
    /// `url` is the request URL, `page_url` the top-level document's URL when
    /// the engine knows it, and `resource` the engine's resource kind when it
    /// has one.  A matcher whose context is missing does not match.
    #[must_use]
    pub fn matches_request(
        &self,
        url: &str,
        page_url: Option<&str>,
        resource: Option<RequestResource>,
    ) -> bool {
        let pattern = self.pattern.trim();
        if pattern.is_empty() {
            return false;
        }
        let Some((host, rest)) = url_host_and_rest(url) else {
            return false;
        };
        if !host_matches_pattern(&host, pattern) {
            return false;
        }
        if let Some(path) = &self.path
            && !url_path_and_query(rest).starts_with(path.as_str())
        {
            return false;
        }
        let page_host = page_url.and_then(|page| url_host_and_rest(page).map(|(host, _)| host));
        if !self.domains.is_empty() || !self.exclude_domains.is_empty() {
            let Some(page_host) = page_host.as_deref() else {
                return false;
            };
            if !self.domains.is_empty()
                && !self
                    .domains
                    .iter()
                    .any(|domain| host_matches_pattern(page_host, domain))
            {
                return false;
            }
            if self
                .exclude_domains
                .iter()
                .any(|domain| host_matches_pattern(page_host, domain))
            {
                return false;
            }
        }
        if let Some(party) = self.party {
            let Some(page_host) = page_host.as_deref() else {
                return false;
            };
            let first_party = site_of(&host) == site_of(page_host);
            let wanted = match party {
                RequestParty::FirstParty => first_party,
                RequestParty::ThirdParty => !first_party,
            };
            if !wanted {
                return false;
            }
        }
        if !self.types.is_empty() {
            let Some(resource) = resource else {
                return false;
            };
            if !self.types.contains(&resource) {
                return false;
            }
        }
        true
    }
}

/// Split an `http` or `https` URL into its lower-case host and the part after
/// the authority.
fn url_host_and_rest(url: &str) -> Option<(String, &str)> {
    let after_scheme = url
        .strip_prefix("http://")
        .or_else(|| url.strip_prefix("https://"))?;
    let end = after_scheme
        .find(['/', '?', '#'])
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..end];
    let host_and_port = authority.rsplit('@').next().unwrap_or(authority);
    let host = host_and_port.split(':').next().unwrap_or(host_and_port);
    if host.is_empty() {
        return None;
    }
    Some((host.to_ascii_lowercase(), &after_scheme[end..]))
}

/// Whether a lower-case request host is `domain` or a subdomain of it.
fn host_matches_pattern(host: &str, domain: &str) -> bool {
    let domain = domain.trim().to_ascii_lowercase();
    if domain.is_empty() {
        return false;
    }
    host == domain || host.ends_with(&format!(".{domain}"))
}

/// The request URL's path and query, without its fragment, with a `/` for an
/// empty path.
fn url_path_and_query(rest: &str) -> String {
    let without_fragment = rest.split('#').next().unwrap_or_default();
    if without_fragment.is_empty() {
        "/".to_owned()
    } else if without_fragment.starts_with('/') {
        without_fragment.to_owned()
    } else {
        format!("/{without_fragment}")
    }
}

/// The site a host belongs to: the host itself for `localhost` and an IP
/// address, and the last two labels of a domain name otherwise.
fn site_of(host: &str) -> String {
    if host.contains(':') {
        return host.to_owned();
    }
    let labels: Vec<&str> = host.split('.').collect();
    if labels.len() <= 2
        || labels
            .iter()
            .all(|label| !label.is_empty() && label.chars().all(|c| c.is_ascii_digit()))
    {
        host.to_owned()
    } else {
        format!("{}.{}", labels[labels.len() - 2], labels[labels.len() - 1])
    }
}

/// Something that happened in a view, for the host to pass to the core.
///
/// The variants are the protocol's view events (README.md, the IPC)
/// and their fields are the schema's, spelled the same way, because the host's whole
/// job with one of these is to put it in a `view.*` message.  They are events and not
/// return values: an engine reports them when it learns them, which is not when a
/// backend called it, so the backend hands them out through
/// [`ViewBackend::poll_events`](crate::ViewBackend::poll_events).
///
/// A URL can change without a load starting (a same-document `pushState`) and a load
/// can start without the URL changing (a reload); that is why the URL event and the
/// load event are separate, exactly as the schema says.  A find's count is an event for
/// the same reason: an engine counts a page it is still searching, so the number arrives
/// when the engine knows it and not as the answer to the find that caused it.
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
    /// recovers (README.md, the failure model).  A crash is not a load state: the load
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
    /// The engine counted the page's matches for a find and knows which one it is on.
    ///
    /// It is an event and not the answer to [`Engine::find`] because a find is
    /// asynchronous in a real engine: Chromium counts as it searches and can revise the
    /// number, so a count sent when the call returned would be the host's guess rather
    /// than the engine's answer.  A scroll is not a find: the engine keeps its match
    /// state for the page, so a view that is scrolled keeps the count and the active
    /// match it reported (M2-04).
    FindChanged {
        /// The view whose page was searched.
        view: ViewId,
        /// The query the counts belong to, echoed from the request so that a core which
        /// has typed past it can drop the report.
        query: String,
        /// How many matches the engine found in the page.
        matches: u32,
        /// The one-based ordinal of the match the engine is on, or 0 for none.
        active: u32,
        /// Whether the engine has finished counting for this query.
        final_update: bool,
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
    /// The engine is holding a page's permission request and asks the core to decide it.
    ///
    /// The request is not a fact the engine can answer itself: the core owns the
    /// per-origin record and the prompt, and the engine keeps the callback until
    /// [`Engine::apply_permission`] resolves it.  The origin is the canonical
    /// `scheme://host[:port]` the core keys its record by, and the kind is one of
    /// the core's permission names.
    PermissionRequest {
        /// The view whose page asked for the permission.
        view: ViewId,
        /// The canonical origin that asked.
        origin: String,
        /// The permission kind in the core's vocabulary.
        kind: String,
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
            Self::FindChanged { .. } => "view.find-changed",
            Self::NewTabRequest { .. } => "view.new-tab-request",
            Self::PermissionRequest { .. } => "view.permission-request",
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
            | Self::FindChanged { view, .. }
            | Self::NewTabRequest { view, .. }
            | Self::PermissionRequest { view, .. } => *view,
        }
    }
}

/// Every event name this crate can produce, in the protocol's order.
///
/// The host puts these strings in a `view.*` message, so they are part of the contract
/// and not an implementation detail; `tests/protocol.rs` asserts that this list and
/// `protocol/schema.json`'s host-to-core view events are the same strings.
pub const EVENT_NAMES: [&str; 7] = [
    "view.load-changed",
    "view.title-changed",
    "view.url-changed",
    "view.crashed",
    "view.find-changed",
    "view.new-tab-request",
    "view.permission-request",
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
/// call; none of them blocks on the engine's own process (README.md, the concurrency: engine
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
    /// the protocol's `engine` field uses (README.md, the engine portfolio).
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

    /// Run `script` and answer within `within`, when the adapter can stop waiting.
    ///
    /// A caller that is on the input path uses this when a page that does not answer
    /// must not hold the host for the engine's full deadline.  The default ignores
    /// the bound and calls [`Engine::evaluate`]; an adapter that can interrupt its
    /// own wait overrides it.
    fn evaluate_within(
        &mut self,
        view: ViewId,
        script: &str,
        within: Duration,
    ) -> Result<String, EngineError> {
        let _ = within;
        self.evaluate(view, script)
    }

    /// Install `scripts` to run in every document of `view` before the page's own
    /// scripts start, replacing any preload set installed for the view before.
    ///
    /// The scripts are the host's compiled `document-start` content rules
    /// (README.md, the engine capability matrix's preload row): a mode may need to make a change
    /// before a page's first inline script runs, which an `evaluate` after the load
    /// cannot do.  An empty slice removes the scripts the view was given, which is how
    /// a policy change that drops a `document-start` rule reaches a page already open.
    ///
    /// An engine that cannot run a script before the document starts refuses a
    /// non-empty slice with [`EngineError::Unsupported`] naming
    /// [`EngineCapability::Preload`]; the host checks the capability before it
    /// accepts a policy with a `document-start` rule, and the refusal is what makes
    /// that refusal a named one instead of a silent no-op.
    fn set_preload_scripts(&mut self, view: ViewId, scripts: &[String]) -> Result<(), EngineError> {
        let _ = (view, scripts);
        if scripts.is_empty() {
            Ok(())
        } else {
            Err(EngineError::Unsupported {
                capability: EngineCapability::Preload,
                reason: "this engine cannot run a script before a document starts",
            })
        }
    }

    /// Search `view`'s page for `request`'s text and report the matches.
    ///
    /// The call returns when the engine has accepted the search; the count and the active
    /// match arrive as [`ViewEvent::FindChanged`], which is also how a repeated search for
    /// the same text moves to the next or the previous match: the engine keeps one match
    /// state per view, so `forward` decides the direction of that move rather than
    /// restarting the search.
    ///
    /// A request with an empty query stops the find: the engine clears whatever it had
    /// selected and reports zero matches, which is how a cancelled search is told from one
    /// that found nothing.  Stopping a find that is not running is not an error.
    ///
    /// An engine that cannot search its page refuses with
    /// [`EngineError::Unsupported`] naming [`EngineCapability::Find`]; the host then
    /// searches with a content script when the engine can evaluate one, or reports the
    /// capability as missing (M2-04).
    fn find(&mut self, view: ViewId, request: &FindRequest) -> Result<(), EngineError>;

    /// Replace the request rules this engine applies to every view.
    ///
    /// The rules are compiled policy, not per-request decisions: the engine
    /// checks each request's host against them before the request leaves the
    /// view, and the first match wins.  An empty slice clears every rule.  A
    /// replaced set is applied from the next request, so a navigation already in
    /// flight keeps the rules it started with.
    ///
    /// An engine that cannot intercept refuses by sentence when the slice is not
    /// empty.  It must not answer `Ok` and then make the requests anyway: a
    /// person who blocked a host has no way to learn that the page reached it.
    fn set_intercept_rules(&mut self, rules: &[RequestRule]) -> Result<(), EngineError> {
        if rules.is_empty() {
            Ok(())
        } else {
            Err(EngineError::Refused {
                reason: "this engine does not apply request interception rules".to_owned(),
            })
        }
    }

    /// Reach the network through `proxy` for `view`.
    ///
    /// The setting belongs to the view's own request context, so it applies to the
    /// navigations and subresources that follow it and leaves every other view alone.
    /// [`ProxyConfig::Direct`] restores the engine's route and is not an error when the
    /// view was already direct.
    ///
    /// An engine that cannot give a view its own network context refuses with
    /// [`EngineError::Unsupported`] naming [`EngineCapability::Proxy`]; it must not
    /// answer `Ok` and silently keep the default route, because the person asking for
    /// Tor would have no way to learn that the page went out directly.
    fn set_proxy(&mut self, view: ViewId, proxy: &ProxyConfig) -> Result<(), EngineError>;

    /// Clear `origin`'s site data for `view` and answer what was removed.
    ///
    /// `origin` is a canonical origin -- a scheme and an authority, with no path,
    /// query or fragment -- because a browser's site data is keyed by one.  The clear
    /// covers the four stores a person means by "clear this site's data": cookies,
    /// local storage, the HTTP cache and service-worker registrations.
    ///
    /// The data belongs to the engine's profile, so a second view on the same origin
    /// shares it; the view is still the call's subject because an engine may scope the
    /// clear to the view's request context.  The answer is [`StorageReport`], never a
    /// bare `Ok`: a clear that reported nothing would be indistinguishable from a clear
    /// that did not happen.
    ///
    /// An engine that cannot clear refuses with [`EngineError::Unsupported`] naming
    /// [`EngineCapability::Storage`].  It must not answer an empty report instead,
    /// because that would tell a person their site data was cleared when the engine
    /// cleared nothing by design.
    fn clear_storage(&mut self, view: ViewId, origin: &str) -> Result<StorageReport, EngineError>;

    /// The next frame the engine produced for `view`, if it produced one.
    ///
    /// `Ok(None)` is not a failure: a child-view engine's surface is always live and it
    /// has nothing to hand over, and an engine between two paints has nothing new.
    fn take_frame(&mut self, view: ViewId) -> Result<Option<Frame>, EngineError>;

    /// Open the inspector for `view`'s page, if the engine has one.
    ///
    /// An engine that cannot refuses with [`EngineError::Unsupported`] naming
    /// [`EngineCapability::Devtools`]; the host turns that into a `capability-missing`
    /// answer whose reason is `devtools`, and the core shows the sentence.  It is not a
    /// silent no-op: a person who asked for an inspector must be able to read that this
    /// build has none (the engine capability matrix).
    fn open_devtools(&mut self, view: ViewId) -> Result<(), EngineError> {
        let _ = view;
        Err(EngineError::Unsupported {
            capability: EngineCapability::Devtools,
            reason: "this engine opens no inspector and exposes no inspector endpoint",
        })
    }

    /// Export `view`'s page accessibility tree, as the engine's own JSON text.
    ///
    /// An engine that cannot refuses with [`EngineError::Unsupported`] naming
    /// [`EngineCapability::AccessibilityTree`], for the same reason: the answer is the
    /// page's tree or a sentence, never an empty export that looks like an empty page.
    fn accessibility_tree(&mut self, view: ViewId) -> Result<String, EngineError> {
        let _ = view;
        Err(EngineError::Unsupported {
            capability: EngineCapability::AccessibilityTree,
            reason: "this engine does not export the page's accessibility tree",
        })
    }

    /// Apply `allow` or `deny` for `kind` at `origin` in `view`, as a page's request
    /// was decided.
    ///
    /// An engine that cannot refuses with [`EngineError::Unsupported`] naming
    /// [`EngineCapability::Permissions`].  The core stores its decision either way, so
    /// a refusal costs a person the sentence and not the record.
    fn apply_permission(
        &mut self,
        view: ViewId,
        origin: &str,
        kind: &str,
        allow: bool,
    ) -> Result<(), EngineError> {
        let _ = (view, origin, kind, allow);
        Err(EngineError::Unsupported {
            capability: EngineCapability::Permissions,
            reason: "this engine installs no permission handler, so a decision cannot be applied",
        })
    }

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

    /// The pointer shape `view`'s page asked for, when the engine knows one.
    ///
    /// The engine owns the page and therefore knows its CSS `cursor`; the window
    /// owns the toolkit's cursor and is the only process that can show it.  An
    /// engine that has not been told a shape yet answers `None`, which the window
    /// draws as its default arrow.  It is a query and not a
    /// [`ViewEvent`] because nothing about the page changed and the core has no
    /// policy over a pointer's shape: the host reads it beside the frame it shows.
    fn cursor(&mut self, view: ViewId) -> Option<Cursor> {
        let _ = view;
        None
    }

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

#[cfg(test)]
mod request_rule_tests {
    use super::{RequestAction, RequestParty, RequestResource, RequestRule};

    fn rule(pattern: &str) -> RequestRule {
        RequestRule::new(RequestAction::Block, pattern, None)
    }

    #[test]
    fn a_pattern_matches_the_host_and_its_subdomains() {
        assert!(rule("ads.example").matches_url("https://ads.example/a.js"));
        assert!(rule("ads.example").matches_url("http://cdn.ads.example:8080/a.js"));
        assert!(rule("ADS.example").matches_url("https://ads.example/"));
    }

    #[test]
    fn a_pattern_does_not_match_a_host_that_only_ends_with_its_letters() {
        assert!(!rule("ads.example").matches_url("https://notads.example/"));
        assert!(!rule("ads.example").matches_url("https://ads.example.evil/"));
    }

    #[test]
    fn a_pattern_ignores_a_port_and_a_user_information_part() {
        assert!(rule("ads.example").matches_url("https://user:pass@ads.example:8443/x"));
    }

    #[test]
    fn a_host_pattern_never_matches_a_url_with_no_authority() {
        assert!(!rule("ads.example").matches_url("data:text/html,ads.example"));
        assert!(!rule("ads.example").matches_url("about:blank"));
        assert!(!rule("").matches_url("https://ads.example/"));
    }

    #[test]
    fn a_headers_rule_carries_its_pairs_and_keeps_them_in_order() {
        let headers = RequestRule::rewriting_headers(
            "example.com",
            [
                ("X-Anansi".to_owned(), "on".to_owned()),
                ("X-Trace".to_owned(), String::new()),
            ],
        );
        assert_eq!(headers.action(), RequestAction::Headers);
        assert_eq!(headers.action().name(), "headers");
        assert_eq!(headers.pattern(), "example.com");
        assert_eq!(headers.to(), None);
        assert_eq!(
            headers.headers(),
            [
                ("X-Anansi".to_owned(), "on".to_owned()),
                ("X-Trace".to_owned(), String::new()),
            ]
        );
        assert!(headers.matches_url("https://cdn.example.com/a.js"));
        assert!(!headers.matches_url("https://notexample.com/a.js"));
    }

    #[test]
    fn only_a_headers_rule_carries_headers() {
        assert!(rule("ads.example").headers().is_empty());
    }

    #[test]
    fn an_allow_rule_names_itself_and_carries_no_headers() {
        let allow = RequestRule::new(RequestAction::Allow, "ads.example", None);
        assert_eq!(allow.action(), RequestAction::Allow);
        assert_eq!(allow.action().name(), "allow");
        assert!(allow.headers().is_empty());
        assert!(allow.matches_url("https://ads.example/a.js"));
    }

    #[test]
    fn a_path_matcher_is_a_literal_path_and_query_prefix() {
        let path = rule("ads.example").with_path("/ads/");
        assert!(path.matches_url("https://ads.example/ads/a.js"));
        assert!(path.matches_url("https://ads.example/ads/a.js?x=1"));
        assert!(!path.matches_url("https://ads.example/other/ads/a.js"));
        assert!(!path.matches_url("https://ads.example/AdS/a.js"));
        assert!(!path.matches_url("https://ads.example/ads"));
        let query = rule("ads.example").with_path("/ads?x=1");
        assert!(query.matches_url("https://ads.example/ads?x=1&y=2"));
        assert!(!query.matches_url("https://ads.example/ads?x=2"));
        let root = rule("ads.example").with_path("/");
        assert!(root.matches_url("https://ads.example"));
        assert!(root.matches_url("https://ads.example?x=1"));
    }

    #[test]
    fn domain_matchers_read_the_top_level_page_and_fail_closed_without_one() {
        let included = rule("ads.example").with_domains(["site.example".to_owned()]);
        assert!(included.matches_request(
            "https://ads.example/a.js",
            Some("https://site.example/page"),
            None
        ));
        assert!(included.matches_request(
            "https://ads.example/a.js",
            Some("https://cdn.site.example/page"),
            None
        ));
        assert!(!included.matches_request(
            "https://ads.example/a.js",
            Some("https://other.example/page"),
            None
        ));
        assert!(!included.matches_request("https://ads.example/a.js", None, None));
        let excluded = rule("ads.example").with_exclude_domains(["site.example".to_owned()]);
        assert!(excluded.matches_request(
            "https://ads.example/a.js",
            Some("https://other.example/page"),
            None
        ));
        assert!(!excluded.matches_request(
            "https://ads.example/a.js",
            Some("https://sub.site.example/page"),
            None
        ));
        assert!(!excluded.matches_request("https://ads.example/a.js", None, None));
    }

    #[test]
    fn party_compares_sites_and_requires_a_page() {
        let third = rule("ads.example").with_party(RequestParty::ThirdParty);
        assert!(third.matches_request(
            "https://ads.example/a.js",
            Some("https://site.example/page"),
            None
        ));
        assert!(!third.matches_request(
            "https://ads.example/a.js",
            Some("https://other.ads.example/page"),
            None
        ));
        assert!(!third.matches_request("https://ads.example/a.js", None, None));
        let first = rule("ads.example").with_party(RequestParty::FirstParty);
        assert!(first.matches_request(
            "https://cdn.ads.example/a.js",
            Some("https://site.ads.example/page"),
            None
        ));
        assert!(!first.matches_request(
            "https://ads.example/a.js",
            Some("https://site.example/page"),
            None
        ));
        let ip = rule("127.0.0.1").with_party(RequestParty::FirstParty);
        assert!(ip.matches_request(
            "http://127.0.0.1:8080/a.js",
            Some("http://127.0.0.1:7070/page"),
            None
        ));
        assert!(!ip.matches_request(
            "http://127.0.0.1:8080/a.js",
            Some("http://localhost:7070/page"),
            None
        ));
    }

    #[test]
    fn a_resource_type_matcher_requires_the_engine_kind() {
        let script = rule("ads.example").with_types([RequestResource::Script]);
        assert!(script.matches_request(
            "https://ads.example/a.js",
            None,
            Some(RequestResource::Script)
        ));
        assert!(!script.matches_request(
            "https://ads.example/a.js",
            None,
            Some(RequestResource::Image)
        ));
        assert!(!script.matches_request("https://ads.example/a.js", None, None));
        assert_eq!(
            RequestResource::from_name("xmlhttprequest"),
            Some(RequestResource::XmlHttpRequest)
        );
        assert_eq!(
            RequestParty::from_name("third-party"),
            Some(RequestParty::ThirdParty)
        );
    }
}
