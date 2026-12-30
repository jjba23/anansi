// anansi-host -- the policy bundle, as this side reads it
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The value the core compiles, decoded (task M3-06).
//!
//! README.md, compiled policy says the core compiles commands, modes, hooks,
//! keymaps, prompt sources, intercept rules, chrome rows and content scripts
//! into one versioned *policy bundle* and that the host executes the data.  The
//! core's half is `(anansi policy)`, and `scripts/policy-bundle.scm` and
//! `--dump-policy` print it.  This module is the host's half: the one door a
//! bundle comes through, with the refusals that make a disagreement a sentence
//! instead of a keystroke that does the wrong thing.
//!
//! # What a bundle is
//!
//! A JSON object with a `version` and the eight sections in the spec's order:
//!
//! | Section | What it is | What this side does with it |
//! |---------|------------|-----------------------------|
//! | `keys` | the compiled keymap snapshot | [`Snapshot`], the router's input |
//! | `events` | the host-to-core events the core wants | a set, for a peer that forwards only what somebody listens to |
//! | `prompt` | the open prompt's descriptor, or null | a value the chrome can draw |
//! | `intercept` | request rules | [`InterceptRule`]s the engine applies |
//! | `chrome` | the theme and both sheets | [`Faces`], the window's palette |
//! | `content` | sheets and scripts | [`ContentRule`]s the host injects |
//! | `capabilities` | what the enabled modes declared | names, for the policy report |
//!
//! [`Snapshot`]: anansi_input::Snapshot
//! [`Faces`]: anansi_chrome::Faces
//!
//! # Why the decoder is strict about versions and shapes
//!
//! A section the host reads under the wrong meaning is worse than a section it
//! refuses: the browser would route a key, block a request or install a sheet
//! with nobody able to say which side was wrong.  So the version must be one this
//! build speaks (refused by name otherwise), every section must be present and
//! of its shape, and an *unknown section* is ignored -- exactly the IPC's
//! envelope rule, where an unknown field is dropped so a newer peer stays
//! loadable, and a section is a field.
//!
//! # What it is for
//!
//! `anansi --dump-policy` runs the core, and the launcher decodes what it printed
//! *before* handing it to a person: a bundle the host cannot read would be a
//! bundle it could not execute, and a dump that printed one would be a promise
//! the browser cannot keep.  [`Bundle::diff`] is the other use, and it is what a
//! reload's report is about.

use std::collections::BTreeSet;

use anansi_chrome::{Faces, Theme};
use anansi_input::Snapshot;
use anansi_view::{RequestParty, RequestResource};
use serde_json::{Map, Value};

/// The bundle version this host speaks.
///
/// It is the core's `policy-version` (`(anansi policy)`); a test compares the two
/// by decoding the golden fixture, so a bump on one side without the other fails
/// the gate rather than at a user's first key.
pub const POLICY_VERSION: u64 = 3;

/// The eight sections, in the order the spec lists them.
///
/// A dump prints them in this order, [`Bundle::diff`] reports in it, and a test
/// asserts the fixture has exactly these keys, so a section cannot be added to one
/// side and forgotten on the other.
pub const SECTIONS: [&str; 8] = [
    "keys",
    "events",
    "prompt",
    "intercept",
    "chrome",
    "content",
    "capabilities",
    "downloads",
];

/// One intercept rule: what the engine does with a request, as data.
///
/// The five actions are the ones the core's `make-mode` accepts (M3-08, M6-01b):
/// `block` refuses the request, `allow` is an exception that wins over matching
/// blocks, `upgrade` rewrites its scheme to `https`, `redirect` sends it to
/// another address (`to`), and `headers` sets the pairs in `headers`, replacing
/// any header of the same name.  `pattern` is the host match the engine applies;
/// the optional `path`, `domains`, `exclude_domains`, `party` and `types` narrow
/// it; `mode` is the mode that asked, which is what makes a dump answer "who
/// wanted this blocked?".
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InterceptRule {
    action: Action,
    pattern: String,
    to: Option<String>,
    headers: Vec<(String, String)>,
    path: Option<String>,
    domains: Vec<String>,
    exclude_domains: Vec<String>,
    party: Option<RequestParty>,
    types: Vec<RequestResource>,
    mode: String,
}

/// What an intercept rule does.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    /// Refuse the request.
    Block,
    /// Allow a request a block rule would otherwise match.
    Allow,
    /// Rewrite the request's scheme to `https`.
    Upgrade,
    /// Send the request to the address the rule names.
    Redirect,
    /// Set the request headers the rule names, replacing any of the same name.
    Headers,
}

impl Action {
    /// The action a name on the wire means, or `None`.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "block" => Some(Self::Block),
            "allow" => Some(Self::Allow),
            "upgrade" => Some(Self::Upgrade),
            "redirect" => Some(Self::Redirect),
            "headers" => Some(Self::Headers),
            _ => None,
        }
    }

    /// The action's name on the wire, exactly as the core spells it.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Block => "block",
            Self::Allow => "allow",
            Self::Upgrade => "upgrade",
            Self::Redirect => "redirect",
            Self::Headers => "headers",
        }
    }
}

impl InterceptRule {
    /// The action the rule applies.
    #[must_use]
    pub fn action(&self) -> Action {
        self.action
    }

    /// The host pattern the rule matches.
    #[must_use]
    pub fn pattern(&self) -> &str {
        &self.pattern
    }

    /// The address a redirect sends the request to, when it redirects.
    #[must_use]
    pub fn to(&self) -> Option<&str> {
        self.to.as_deref()
    }

    /// The name/value pairs a headers rule sets, in the order it declares them.
    #[must_use]
    pub fn headers(&self) -> &[(String, String)] {
        &self.headers
    }

    /// The literal path-and-query prefix, when the rule has one.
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

    /// The resource types the rule matches, empty when it matches every type.
    #[must_use]
    pub fn types(&self) -> &[RequestResource] {
        &self.types
    }

    /// The name of the mode that compiled the rule.
    #[must_use]
    pub fn mode(&self) -> &str {
        &self.mode
    }
}

/// One content rule: a sheet or a script the host puts into a page.
///
/// A rule carries its text, or the URL of a file the host reads when it injects
/// it -- never both, so there is one answer to "what is injected?".  `mode` is the
/// mode that asked, as on an intercept rule.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ContentRule {
    kind: ContentKind,
    text: Option<String>,
    url: Option<String>,
    when: Option<When>,
    sites: Vec<String>,
    exclude_sites: Vec<String>,
    mode: String,
}

/// What a content rule injects.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ContentKind {
    /// A stylesheet.
    Css,
    /// A script.
    Script,
}

impl ContentKind {
    /// The kind a name on the wire means, or `None`.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "css" => Some(Self::Css),
            "script" => Some(Self::Script),
            _ => None,
        }
    }

    /// The kind's name on the wire.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Css => "css",
            Self::Script => "script",
        }
    }
}

/// When a content rule runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum When {
    /// Before the document's own scripts.
    DocumentStart,
    /// After the document has loaded.
    DocumentEnd,
}

impl When {
    /// The moment a name on the wire means, or `None`.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        match name {
            "document-start" => Some(Self::DocumentStart),
            "document-end" => Some(Self::DocumentEnd),
            _ => None,
        }
    }

    /// The moment's name on the wire.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::DocumentStart => "document-start",
            Self::DocumentEnd => "document-end",
        }
    }
}

impl ContentRule {
    /// The kind of thing the rule injects.
    #[must_use]
    pub fn kind(&self) -> ContentKind {
        self.kind
    }

    /// The text the rule injects, when it carries its own.
    #[must_use]
    pub fn text(&self) -> Option<&str> {
        self.text.as_deref()
    }

    /// The file the rule names, when the host reads the content from one.
    #[must_use]
    pub fn url(&self) -> Option<&str> {
        self.url.as_deref()
    }

    /// When the rule runs, when it says.
    #[must_use]
    pub fn when(&self) -> Option<When> {
        self.when
    }

    /// The page hosts the rule applies to, empty when it applies everywhere.
    #[must_use]
    pub fn sites(&self) -> &[String] {
        &self.sites
    }

    /// The page hosts the rule does not apply to.
    #[must_use]
    pub fn exclude_sites(&self) -> &[String] {
        &self.exclude_sites
    }

    /// The name of the mode that compiled the rule.
    #[must_use]
    pub fn mode(&self) -> &str {
        &self.mode
    }
}

/// The prompt a bundle carries: what is open, or nothing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Prompt {
    title: String,
    input: String,
    selected: usize,
}

impl Prompt {
    /// The prompt's question.
    #[must_use]
    pub fn title(&self) -> &str {
        &self.title
    }

    /// What the person has typed so far.
    #[must_use]
    pub fn input(&self) -> &str {
        &self.input
    }

    /// The index of the selected row.
    #[must_use]
    pub fn selected(&self) -> usize {
        self.selected
    }
}

/// Why a bundle was refused: the field, and one sentence about it.
///
/// The field is what a reader has to look at -- `version`, `keys`, `chrome`,
/// `intercept[0].action` -- because the person reading the sentence is holding a
/// dump or a log and needs to know which side to open.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PolicyError {
    field: String,
    message: String,
}

impl PolicyError {
    fn new(field: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            field: field.into(),
            message: message.into(),
        }
    }

    /// The field (or dotted path) the refusal is about.
    #[must_use]
    pub fn field(&self) -> &str {
        &self.field
    }

    /// One sentence a person can read.
    #[must_use]
    pub fn message(&self) -> &str {
        &self.message
    }
}

impl std::fmt::Display for PolicyError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(formatter, "{}: {}", self.field, self.message)
    }
}

impl std::error::Error for PolicyError {}

/// A decoded policy bundle: the sections, and nothing the core did not state.
///
/// The value keeps the whole decoded object as well, so a section this version
/// does not have a type for is still printed by `--dump-policy` in the order the
/// core wrote it, and a newer core's extra field survives a host that cannot use
/// it yet.
#[derive(Clone, Debug)]
pub struct Bundle {
    value: Value,
    keys: Snapshot,
    events: BTreeSet<String>,
    prompt: Option<Prompt>,
    intercept: Vec<InterceptRule>,
    chrome: Faces,
    content: Vec<ContentRule>,
    capabilities: BTreeSet<String>,
    downloads: Vec<String>,
}

impl Bundle {
    /// Decode a bundle from the JSON text the core printed.
    ///
    /// # Errors
    ///
    /// [`PolicyError`] naming the field, for text that is not JSON, a version this
    /// host does not speak, a missing section, a section of the wrong shape, a
    /// rule with an action or kind nobody implements, and a redirect without an
    /// address.  An unknown section is ignored, not refused: a newer core's
    /// section is a field this host may not use, which is the rule the IPC
    /// sets for the envelope.
    pub fn decode(text: &str) -> Result<Self, PolicyError> {
        let value: Value = serde_json::from_str(text)
            .map_err(|error| PolicyError::new("bundle", format!("not JSON: {error}")))?;
        let object = value
            .as_object()
            .ok_or_else(|| PolicyError::new("bundle", "the bundle is a JSON object"))?;

        let version = object
            .get("version")
            .and_then(Value::as_u64)
            .ok_or_else(|| PolicyError::new("version", "the bundle has no numeric version"))?;
        if version != POLICY_VERSION {
            return Err(PolicyError::new(
                "version",
                format!("the bundle is version {version}, and this host speaks {POLICY_VERSION}"),
            ));
        }

        for section in SECTIONS {
            if !object.contains_key(section) {
                return Err(PolicyError::new(
                    section,
                    format!("the bundle has no {section} section"),
                ));
            }
        }

        Ok(Self {
            keys: decode_keys(section_of(object, "keys"))?,
            events: decode_names(section_of(object, "events"), "events")?,
            prompt: decode_prompt(section_of(object, "prompt"))?,
            intercept: decode_intercept(section_of(object, "intercept"))?,
            chrome: decode_chrome(section_of(object, "chrome"))?,
            content: decode_content(section_of(object, "content"))?,
            capabilities: decode_names(section_of(object, "capabilities"), "capabilities")?,
            downloads: decode_downloads(section_of(object, "downloads"))?,
            value,
        })
    }

    /// The bundle's version, as the core wrote it.
    #[must_use]
    pub fn version(&self) -> u64 {
        POLICY_VERSION
    }

    /// The compiled keymap snapshot: what the router routes.
    #[must_use]
    pub fn keys(&self) -> &Snapshot {
        &self.keys
    }

    /// The events the core wants forwarded, as a sorted set of names.
    #[must_use]
    pub fn events(&self) -> &BTreeSet<String> {
        &self.events
    }

    /// Whether the core wants `event` forwarded.
    #[must_use]
    pub fn forwards(&self, event: &str) -> bool {
        self.events.contains(event)
    }

    /// The open prompt, when one is open.
    #[must_use]
    pub fn prompt(&self) -> Option<&Prompt> {
        self.prompt.as_ref()
    }

    /// The request rules the enabled modes compiled.
    #[must_use]
    pub fn intercept(&self) -> &[InterceptRule] {
        &self.intercept
    }

    /// The theme and both stylesheets the chrome draws with.
    #[must_use]
    pub fn chrome(&self) -> &Faces {
        &self.chrome
    }

    /// The theme the configuration chose.
    #[must_use]
    pub fn theme(&self) -> Theme {
        self.chrome.theme()
    }

    /// The sheets and scripts the host injects.
    #[must_use]
    pub fn content(&self) -> &[ContentRule] {
        &self.content
    }

    /// The capabilities the enabled modes declared, as a sorted set of names.
    #[must_use]
    pub fn capabilities(&self) -> &BTreeSet<String> {
        &self.capabilities
    }

    /// The file extensions the core never opens a finished download with.
    ///
    /// The list is the core's `(anansi download)` rule, so the host applies the
    /// rule the core states and keeps no table of its own (ADR-095).
    #[must_use]
    pub fn unsafe_extensions(&self) -> &[String] {
        &self.downloads
    }

    /// The whole bundle as the core printed it, decoded.
    ///
    /// This is what `--dump-policy` prints: the sections this host has types for
    /// and the ones it does not, in the core's own order.
    #[must_use]
    pub fn value(&self) -> &Value {
        &self.value
    }

    /// The sections that differ between `self` and `after`, in the spec's order.
    ///
    /// A section is compared by its decoded JSON, so the answer is the one a host
    /// could see: a section whose text changed but whose value did not -- a
    /// reordered object -- is not a change.
    #[must_use]
    pub fn diff(&self, after: &Self) -> Vec<&'static str> {
        SECTIONS
            .into_iter()
            .filter(|section| self.value.get(*section) != after.value.get(*section))
            .collect()
    }

    /// Whether `self` and `after` are different bundles.
    #[must_use]
    pub fn changed(&self, after: &Self) -> bool {
        !self.diff(after).is_empty()
    }
}

/// One section, as the object it was decoded from.
///
/// `decode` has already refused a bundle missing any of them, so this cannot
/// fail; it is a lookup, not a check.
fn section_of<'a>(object: &'a Map<String, Value>, name: &str) -> &'a Value {
    object
        .get(name)
        .expect("a bundle's sections are checked before they are read")
}

fn decode_keys(value: &Value) -> Result<Snapshot, PolicyError> {
    // The snapshot's own decoder is the authority: it refuses a mode outside the
    // three engine modes, a chord that does not parse, a prefix relation and a
    // passthrough that is also bound.  Re-implementing any of that here would be a
    // second answer to what a keymap is.
    let text = serde_json::to_string(value)
        .map_err(|error| PolicyError::new("keys", format!("not encodable: {error}")))?;
    Snapshot::from_json(&text).map_err(|error| {
        PolicyError::new("keys", format!("the keymap snapshot was refused: {error}"))
    })
}

/// Decode the downloads section: the unsafe extension list the core compiled.
///
/// The section is one table, `unsafe-extensions`, and the host refuses to open a
/// finished download whose last extension is one of its names.  An empty list is
/// refused: a core that named no extension would be a core that turned the rule
/// off, and `(anansi download)` never compiles one.
fn decode_downloads(value: &Value) -> Result<Vec<String>, PolicyError> {
    let object = value
        .as_object()
        .ok_or_else(|| PolicyError::new("downloads", "the downloads section is an object"))?;
    let listed = object
        .get("unsafe-extensions")
        .and_then(Value::as_array)
        .ok_or_else(|| {
            PolicyError::new(
                "downloads.unsafe-extensions",
                "the downloads section names its unsafe extensions as an array",
            )
        })?;
    let mut extensions = Vec::with_capacity(listed.len());
    for (index, entry) in listed.iter().enumerate() {
        let name = entry
            .as_str()
            .filter(|name| !name.is_empty())
            .ok_or_else(|| {
                PolicyError::new(
                    format!("downloads.unsafe-extensions[{index}]"),
                    "an unsafe extension is a non-empty string",
                )
            })?;
        extensions.push(name.to_string());
    }
    if extensions.is_empty() {
        return Err(PolicyError::new(
            "downloads.unsafe-extensions",
            "the bundle names no unsafe extension, so the core turned the rule off",
        ));
    }
    Ok(extensions)
}

fn decode_names(value: &Value, section: &str) -> Result<BTreeSet<String>, PolicyError> {
    let entries = value.as_array().ok_or_else(|| {
        PolicyError::new(
            section,
            format!("the {section} section is an array of names"),
        )
    })?;
    let mut names = BTreeSet::new();
    for (index, entry) in entries.iter().enumerate() {
        let name = entry
            .as_str()
            .filter(|name| !name.is_empty())
            .ok_or_else(|| {
                PolicyError::new(
                    format!("{section}[{index}]"),
                    "a name is a non-empty string",
                )
            })?;
        names.insert(name.to_string());
    }
    Ok(names)
}

fn decode_prompt(value: &Value) -> Result<Option<Prompt>, PolicyError> {
    // "No prompt" travels as `false`, because the core's absent value is Scheme's
    // `#f` and `(json)` writes it as JSON `false` -- `null` is not a value a
    // Scheme alist can hold here.  A `null` is accepted as the same answer, so a
    // future writer with a JSON-minded encoder is not refused for it.
    if value.is_null() || value == &Value::Bool(false) {
        return Ok(None);
    }
    let object = value
        .as_object()
        .ok_or_else(|| PolicyError::new("prompt", "the prompt is an object or null"))?;
    let title = object
        .get("title")
        .and_then(Value::as_str)
        .ok_or_else(|| PolicyError::new("prompt.title", "the prompt has no title"))?;
    let input = object
        .get("input")
        .and_then(Value::as_str)
        .ok_or_else(|| PolicyError::new("prompt.input", "the prompt has no input"))?;
    let selected = object
        .get("selected")
        .and_then(Value::as_u64)
        .and_then(|index| usize::try_from(index).ok())
        .ok_or_else(|| {
            PolicyError::new("prompt.selected", "the prompt's selected row is an index")
        })?;
    Ok(Some(Prompt {
        title: title.to_string(),
        input: input.to_string(),
        selected,
    }))
}

fn decode_chrome(value: &Value) -> Result<Faces, PolicyError> {
    // `Faces` is the window's own value (M3-06's first half), so the bundle's
    // chrome section and a `faces.changed` event decode to the same type: one
    // palette, one decoder for it, and no way for a dump to describe a sheet the
    // window would not install.
    let text = serde_json::to_string(value)
        .map_err(|error| PolicyError::new("chrome", format!("not encodable: {error}")))?;
    let faces: Faces = serde_json::from_str(&text).map_err(|error| {
        PolicyError::new("chrome", format!("the chrome section was refused: {error}"))
    })?;
    if faces.is_empty() {
        return Err(PolicyError::new(
            "chrome",
            "the bundle carries no stylesheet, so the window could not draw",
        ));
    }
    Ok(faces)
}

fn text_field(object: &Map<String, Value>, field: &str, path: &str) -> Result<String, PolicyError> {
    object
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .ok_or_else(|| {
            PolicyError::new(
                format!("{path}.{field}"),
                format!("the rule's {field} is a non-empty string"),
            )
        })
}

fn optional_text(
    object: &Map<String, Value>,
    field: &str,
    path: &str,
) -> Result<Option<String>, PolicyError> {
    match object.get(field) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(text)) if !text.is_empty() => Ok(Some(text.clone())),
        Some(_) => Err(PolicyError::new(
            format!("{path}.{field}"),
            format!("the rule's {field} is a non-empty string"),
        )),
    }
}

fn decode_string_array(
    value: Option<&Value>,
    field: &str,
    path: &str,
) -> Result<Vec<String>, PolicyError> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    if value.is_null() {
        return Ok(Vec::new());
    }
    let items = value.as_array().ok_or_else(|| {
        PolicyError::new(
            format!("{path}.{field}"),
            format!("the rule's {field} is a non-empty array of non-empty strings"),
        )
    })?;
    if items.is_empty() {
        return Err(PolicyError::new(
            format!("{path}.{field}"),
            format!("the rule's {field} is a non-empty array of non-empty strings"),
        ));
    }
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let text = item
            .as_str()
            .filter(|text| !text.is_empty())
            .ok_or_else(|| {
                PolicyError::new(
                    format!("{path}.{field}"),
                    format!("the rule's {field} is a non-empty array of non-empty strings"),
                )
            })?;
        out.push(text.to_owned());
    }
    Ok(out)
}

fn decode_intercept(value: &Value) -> Result<Vec<InterceptRule>, PolicyError> {
    let rules = value.as_array().ok_or_else(|| {
        PolicyError::new("intercept", "the intercept section is an array of rules")
    })?;
    rules
        .iter()
        .enumerate()
        .map(|(index, rule)| {
            let path = format!("intercept[{index}]");
            let object = rule
                .as_object()
                .ok_or_else(|| PolicyError::new(path.clone(), "an intercept rule is an object"))?;
            let action_name = text_field(object, "action", &path)?;
            let action = Action::from_name(&action_name).ok_or_else(|| {
                PolicyError::new(
                    format!("{path}.action"),
                    format!(
                        "{action_name} is not an intercept action; \
                         they are block, allow, upgrade, redirect and headers"
                    ),
                )
            })?;
            let to = optional_text(object, "to", &path)?;
            let headers = decode_headers(object.get("headers"), &path)?;
            match (action, to.is_some(), headers.is_empty()) {
                (Action::Redirect, false, _) => {
                    return Err(PolicyError::new(
                        format!("{path}.to"),
                        "a redirect rule names the address it sends the request to",
                    ));
                }
                (Action::Block | Action::Allow | Action::Upgrade | Action::Headers, true, _) => {
                    return Err(PolicyError::new(
                        format!("{path}.to"),
                        "only a redirect rule names a destination",
                    ));
                }
                (Action::Headers, false, true) => {
                    return Err(PolicyError::new(
                        format!("{path}.headers"),
                        "a headers rule names at least one header to set",
                    ));
                }
                (Action::Block | Action::Allow | Action::Upgrade, false, false)
                | (Action::Redirect, true, false) => {
                    return Err(PolicyError::new(
                        format!("{path}.headers"),
                        "only a headers rule names headers to set",
                    ));
                }
                _ => {}
            }
            let path_value = optional_text(object, "path", &path)?;
            if let Some(path_value) = &path_value
                && !path_value.starts_with('/')
            {
                return Err(PolicyError::new(
                    format!("{path}.path"),
                    "an intercept rule's path starts with '/'",
                ));
            }
            let domains = decode_string_array(object.get("domains"), "domains", &path)?;
            let exclude_domains =
                decode_string_array(object.get("exclude-domains"), "exclude-domains", &path)?;
            let party = match optional_text(object, "party", &path)? {
                None => None,
                Some(name) => Some(RequestParty::from_name(&name).ok_or_else(|| {
                    PolicyError::new(
                        format!("{path}.party"),
                        format!(
                            "{name} is not a request party; they are first-party and third-party"
                        ),
                    )
                })?),
            };
            let type_names = decode_string_array(object.get("types"), "types", &path)?;
            let mut types = Vec::with_capacity(type_names.len());
            for name in &type_names {
                let kind = RequestResource::from_name(name).ok_or_else(|| {
                    PolicyError::new(
                        format!("{path}.types"),
                        format!(
                            "{name} is not a resource type; they are script, image, stylesheet, \
                             font, media, subdocument, xmlhttprequest and ping"
                        ),
                    )
                })?;
                types.push(kind);
            }
            Ok(InterceptRule {
                action,
                pattern: text_field(object, "pattern", &path)?,
                to,
                headers,
                path: path_value,
                domains,
                exclude_domains,
                party,
                types,
                mode: text_field(object, "mode", &path)?,
            })
        })
        .collect()
}

fn decode_headers(value: Option<&Value>, path: &str) -> Result<Vec<(String, String)>, PolicyError> {
    let Some(value) = value else {
        return Ok(Vec::new());
    };
    let object = value.as_object().ok_or_else(|| {
        PolicyError::new(
            format!("{path}.headers"),
            "a headers rule's headers are an object of name/value strings",
        )
    })?;
    let mut headers = Vec::with_capacity(object.len());
    for (name, value) in object {
        if name.trim().is_empty() {
            return Err(PolicyError::new(
                format!("{path}.headers"),
                "a headers rule names a header with a non-empty name",
            ));
        }
        let value = value.as_str().ok_or_else(|| {
            PolicyError::new(
                format!("{path}.headers.{name}"),
                "a header's value is a string",
            )
        })?;
        headers.push((name.clone(), value.to_owned()));
    }
    Ok(headers)
}

fn decode_content(value: &Value) -> Result<Vec<ContentRule>, PolicyError> {
    let rules = value
        .as_array()
        .ok_or_else(|| PolicyError::new("content", "the content section is an array of rules"))?;
    rules
        .iter()
        .enumerate()
        .map(|(index, rule)| {
            let path = format!("content[{index}]");
            let object = rule
                .as_object()
                .ok_or_else(|| PolicyError::new(path.clone(), "a content rule is an object"))?;
            let kind_name = text_field(object, "kind", &path)?;
            let kind = ContentKind::from_name(&kind_name).ok_or_else(|| {
                PolicyError::new(
                    format!("{path}.kind"),
                    format!("{kind_name} is not a content kind; they are css and script"),
                )
            })?;
            let text = optional_text(object, "text", &path)?;
            let url = optional_text(object, "url", &path)?;
            if text.is_some() == url.is_some() {
                return Err(PolicyError::new(
                    path.clone(),
                    "a content rule carries exactly one of text and url",
                ));
            }
            let when = match optional_text(object, "when", &path)? {
                None => None,
                Some(name) => Some(When::from_name(&name).ok_or_else(|| {
                    PolicyError::new(
                        format!("{path}.when"),
                        format!("{name} is not a moment; they are document-start and document-end"),
                    )
                })?),
            };
            let sites = decode_string_array(object.get("sites"), "sites", &path)?;
            let exclude_sites =
                decode_string_array(object.get("exclude-sites"), "exclude-sites", &path)?;
            Ok(ContentRule {
                kind,
                text,
                url,
                when,
                sites,
                exclude_sites,
                mode: text_field(object, "mode", &path)?,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> Bundle {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../../protocol/fixtures/policy.json");
        let text = std::fs::read_to_string(&path)
            .unwrap_or_else(|error| panic!("the golden bundle is readable: {error}"));
        Bundle::decode(&text).expect("the golden bundle decodes")
    }

    #[test]
    fn the_golden_bundle_is_the_shape_this_host_reads() {
        let bundle = fixture();
        assert_eq!(bundle.version(), POLICY_VERSION);
        assert_eq!(
            bundle.keys().command("C-x C-c"),
            Some("quit"),
            "the keys section is the router's snapshot"
        );
        assert!(bundle.forwards("view.load-changed"));
        assert_eq!(bundle.prompt(), None, "a start-up bundle has no prompt");
        assert_eq!(bundle.theme(), Theme::System);
        assert!(!bundle.chrome().is_empty());
        assert!(
            bundle.intercept().is_empty(),
            "the default session blocks nothing"
        );
        assert!(bundle.content().is_empty(), "and injects nothing");
    }

    #[test]
    fn a_bundle_is_not_changed_by_being_decoded_twice() {
        let first = fixture();
        let second = fixture();
        assert!(first.diff(&second).is_empty());
        assert!(!first.changed(&second));
    }
}
