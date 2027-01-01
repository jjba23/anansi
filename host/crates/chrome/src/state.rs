// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The chrome state: a tab strip, a prompt, a mode line and an echo area, as values.
//!
//! README.md, invariant 10 calls the chrome state *"a diff, not a draw list"*, and this
//! module is what makes that true: everything a chrome backend draws is reachable from
//! one [`ChromeState`], the type derives a total [`PartialEq`], and no field of it can
//! mean two things.  A caller that has a new state and an old one has answered "did
//! anything change?" without asking a toolkit anything.
//!
//! # Why spans and not strings
//!
//! A mode line is *"a row of text and spans"* (README.md, the chrome state) because the parts
//! of it are styled differently: a URL is shown as a URL, a title as a title, a load
//! state as a state.  A single formatted string would push that decision into whichever
//! backend formatted it, and two backends would then disagree about the same state --
//! which is exactly the "same state, different renderers" that the non-goals allow, but
//! only for *pixels*, not for what the state says.  So the state names the
//! [`SpanRole`] and the backend decides what a role looks like.
//!
//! # What a change is
//!
//! Three rules, each of which a test in `tests/state.rs` pins down:
//!
//! 1. the mode line built from the same `(url, title, load)` triples is the same mode
//!    line, so two states from the same facts compare equal;
//! 2. all three spans are always present, even when the title or the URL is empty, so
//!    "the title became empty" is a change of the state and not a missing field;
//! 3. an echo line with no text is [`EchoKind::None`] and no spans, so an empty echo
//!    area never makes two otherwise identical states differ (see [`Echo::new`]).
//!
//! # The constructor from M0's facts
//!
//! [`ChromeState::mode_line`] builds the mode line from the three facts M0 has: the URL,
//! the title and the engine's load state.  It is the one place that decides the mode
//! line's spans, so a test can assert them and a later task (M1-01, which adds splits
//! and a per-window mode line) changes one function instead of every caller.  The load
//! state is [`anansi_view::LoadState`], the engine layer's own type: it already has
//! exactly the three states the protocol spells `started`, `finished` and `failed`, so a
//! mirror here would be a second name for the same three words and a place for them to
//! drift.

use std::collections::BTreeMap;
use std::fmt;

use anansi_view::LoadState;
use serde::{Deserialize, Serialize};

/// What a [`Span`] is for, which is what a backend styles it by.
///
/// The roles are the mode line's (`Mode`, `Url`, `Title`, `Load`) plus the echo area's
/// (`Echo`).  They are a *drawing* vocabulary and not a second statement of the echo
/// area's meaning: whether the echo text is a message or an error is
/// [`EchoKind`]'s answer, and the style a backend applies is the two combined.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum SpanRole {
    /// The mode line's mode or buffer name.  M0 has no modes (they arrive with M1-01),
    /// so [`ModeLine::from_facts`] emits none; the role exists because a mode line with
    /// no place for one would have to be reshaped by the task that adds it.
    Mode,
    /// The URL the buffer is showing.
    Url,
    /// The page title the engine reported.
    Title,
    /// The engine's load state, as `anansi_view::LoadState` spells it: `started`,
    /// `finished` or `failed`.
    Load,
    /// A page zoomed away from its own size, as the core spells the factor
    /// (`1.5x`).  The core sends no zoom span for a page at 100%, so a mode line
    /// with one is a page that is not at its own size.
    Zoom,
    /// A page search: the match the engine is on over how many it found (`3/17`).
    /// The core sends no find span for a buffer nobody is searching.
    Find,
    /// Text in the echo area.
    Echo,
}

impl SpanRole {
    /// Every role, in the order a report prints them and a backend resets them.
    pub const ALL: [Self; 7] = [
        Self::Mode,
        Self::Url,
        Self::Title,
        Self::Load,
        Self::Zoom,
        Self::Find,
        Self::Echo,
    ];

    /// The role's name in a report and as a style token: kebab-case.
    ///
    /// One spelling, used by [`fmt::Display`], by the native backend's CSS class and by
    /// a test's failure message, so the three cannot disagree about what a role is
    /// called.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Mode => "mode",
            Self::Url => "url",
            Self::Title => "title",
            Self::Load => "load",
            Self::Zoom => "zoom",
            Self::Find => "find",
            Self::Echo => "echo",
        }
    }
}

impl fmt::Display for SpanRole {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// One run of text in a row, and what it is.
///
/// The text is stored exactly as it was given: a span does not trim, elide, wrap or
/// quote, because those are drawing decisions and a backend makes them once (README.md,
/// the non-goals: "same state, different renderers").
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Span {
    role: SpanRole,
    text: String,
}

impl Span {
    /// A span of `text` in `role`.
    #[must_use]
    pub fn new(role: SpanRole, text: impl Into<String>) -> Self {
        Self {
            role,
            text: text.into(),
        }
    }

    /// What this span is for.
    #[must_use]
    pub fn role(&self) -> SpanRole {
        self.role
    }

    /// The text itself, verbatim.
    #[must_use]
    pub fn text(&self) -> &str {
        &self.text
    }
}

/// The mode line: one row of spans.
///
/// It is a struct and not a bare `Vec<Span>` so that the row keeps its own constructors
/// (`from_facts`, `push`, `with`), which is what lets [`ChromeState::mode_line`] be the
/// only place that decides what a mode line contains.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ModeLine {
    spans: Vec<Span>,
}

impl ModeLine {
    /// The mode line of one buffer, from the three facts M0 has.
    ///
    /// The order is *load state, title, URL*, left to right, and the reasoning is what a
    /// reader needs first: the load state is the only part that changes while nothing
    /// else does (a reload of the same page, a load that fails), so it leads; the title
    /// is what the page says it is, which is what a person reads; the URL is the
    /// identifier, which stays put while a load is in flight and is therefore last.
    ///
    /// All three spans are emitted even when a string is empty (rule 2 of the module
    /// documentation): an empty title is a title of length zero, not a mode line with no
    /// title, so replacing a title with an empty one is a visible change.
    #[must_use]
    pub fn from_facts(url: &str, title: &str, load: LoadState) -> Self {
        Self {
            spans: vec![
                Span::new(SpanRole::Load, load.name()),
                Span::new(SpanRole::Title, title),
                Span::new(SpanRole::Url, url),
            ],
        }
    }

    /// An empty row.
    ///
    /// It is what a host has before any page exists, and it is a legitimate state: a new
    /// window with no buffer shows a chrome whose mode line is empty.
    #[must_use]
    pub fn empty() -> Self {
        Self { spans: Vec::new() }
    }

    /// The spans, in drawing order.
    #[must_use]
    pub fn spans(&self) -> &[Span] {
        &self.spans
    }

    /// Whether the row has no spans.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.spans.is_empty()
    }

    /// Append `span` at the end of the row.
    ///
    /// This is how a later task adds a mode name (M1-01) without a new constructor: the
    /// state is a row, and appending to a row is the operation the model has.
    pub fn push(&mut self, span: Span) {
        self.spans.push(span);
    }

    /// The row with `span` appended.
    #[must_use]
    pub fn with(mut self, span: Span) -> Self {
        self.push(span);
        self
    }
}

/// Whether the echo area is showing nothing, a message, or an error.
///
/// It is a separate value from the text for the reason the capability sets of
/// `anansi-view` are separate from their reasons: the text says *what* and the kind
/// says *how to read it*, and a renderer that had to infer "is this red?" from a prefix
/// character would be parsing its own state.
#[derive(
    Clone, Copy, Debug, Default, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize,
)]
#[serde(rename_all = "kebab-case")]
pub enum EchoKind {
    /// Nothing is being echoed.
    #[default]
    None,
    /// An ordinary message from the browser, for example what a command did.
    Message,
    /// An error: the sentence says what failed and, where the engine or the core gave
    /// one, why.
    Error,
}

impl EchoKind {
    /// Every kind, in the order a report prints them.
    pub const ALL: [Self; 3] = [Self::None, Self::Message, Self::Error];

    /// The kind's name in a report: lowercase, one word.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::Message => "message",
            Self::Error => "error",
        }
    }

    /// Whether this kind says the echo area is empty.
    #[must_use]
    pub const fn is_none(self) -> bool {
        matches!(self, Self::None)
    }
}

impl fmt::Display for EchoKind {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// The echo area: spans of text, and what kind of text it is.
///
/// A message of one row is the common case, and the backend draws it as one line.
/// A core report can be several rows (`list-faces`, `describe-face`), and the
/// host keeps them in one span with line breaks between them: the rows are the
/// core's text, not a second list the chrome would have to decide how to space.
/// The backend wraps the span, so a long row cannot widen the window.
///
/// # Why the constructor normalises emptiness
///
/// [`Echo::new`] collapses a `None` kind or an empty text into [`Echo::nothing`], so
/// there is exactly one way to say "nothing is echoed".  Without that rule, a host that
/// computed an empty message and a host that echoed nothing would produce two states that
/// differ by nothing a person can see, and [`ChromeState`]'s total equality would report
/// a repaint that never happened.  One rule in one constructor is what makes the
/// comparison mean "the frame differs".
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Echo {
    kind: EchoKind,
    spans: Vec<Span>,
}

impl Echo {
    /// The echo line of `text`, read as `kind`, normalised as the type documentation
    /// says.
    #[must_use]
    pub fn new(kind: EchoKind, text: impl Into<String>) -> Self {
        let text = text.into();
        if kind.is_none() || text.is_empty() {
            return Self::nothing();
        }
        Self {
            kind,
            spans: vec![Span::new(SpanRole::Echo, text)],
        }
    }

    /// Nothing is echoed.
    #[must_use]
    pub fn nothing() -> Self {
        Self {
            kind: EchoKind::None,
            spans: Vec::new(),
        }
    }

    /// An ordinary message.
    #[must_use]
    pub fn message(text: impl Into<String>) -> Self {
        Self::new(EchoKind::Message, text)
    }

    /// An error, in the words of whoever knew what failed.
    #[must_use]
    pub fn error(text: impl Into<String>) -> Self {
        Self::new(EchoKind::Error, text)
    }

    /// Whether this line is how it is meant to be read.
    #[must_use]
    pub fn kind(&self) -> EchoKind {
        self.kind
    }

    /// The line's spans, in drawing order.  Empty when nothing is echoed.
    #[must_use]
    pub fn spans(&self) -> &[Span] {
        &self.spans
    }

    /// Whether nothing is echoed.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.spans.is_empty()
    }

    /// The text: its spans concatenated in order, with nothing inserted between them.
    ///
    /// A separator would be the state inventing layout; the spans are the message, and
    /// a backend that draws them as several labels still draws them adjacent.  A
    /// multi-row core report carries its line breaks inside its span, so the breaks are
    /// the core's text and not a separator the chrome chose.
    #[must_use]
    pub fn text(&self) -> String {
        self.spans.iter().map(Span::text).collect()
    }
}

/// What a tab's engine state is, as the core states it.
///
/// A tab is `live` while its views are attached, `unloaded` after the core has
/// destroyed them and kept the buffer for a later activation, and `crashed`
/// while it shows the core's crash page.  The host draws this and never decides
/// it: unloading is the core's memory policy (M1-10).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TabLifecycle {
    /// The tab has attached views.
    #[default]
    Live,
    /// The tab's views were released; its buffer and layout were kept.
    Unloaded,
    /// The tab is showing the core's crash page.
    Crashed,
}

/// What a tab-strip row draws: a tab or a group header.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TabKind {
    /// An ordinary tab.
    #[default]
    Tab,
    /// A named group that owns no view and draws as a header.
    Group,
}

/// One row of the horizontal tab strip, as the core stated it.
///
/// The host draws this and never decides any of it: the id is the core's, the
/// title is what the row says (a fallback URL before a page has named itself),
/// `active` is which tab the core made current, `pinned` is the core's pin,
/// `depth` is how far the row is nested under a parent (0 for a root), and the
/// group and collapse fields say how the tree row is drawn.  It is a value and
/// not a widget so a test can compare strips and a window backend can draw one
/// without knowing the tab model.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TabRow {
    id: u64,
    title: String,
    active: bool,
    pinned: bool,
    depth: u32,
    /// Optional on the wire for one protocol version: a peer that predates the
    /// lifecycle field sends a strip with live tabs, which is what a tab without
    /// a stated lifecycle most honestly is.
    #[serde(default)]
    lifecycle: TabLifecycle,
    /// Optional on the wire; an absent kind is an ordinary tab.
    #[serde(default)]
    kind: TabKind,
    /// Whether the row's descendants are hidden from the strip.
    #[serde(default)]
    collapsed: bool,
    /// Whether the row has at least one child node.
    #[serde(default, rename = "has-children")]
    has_children: bool,
    /// The group colour name, or the empty string outside a group.
    #[serde(default)]
    color: String,
    /// The enclosing group's id (the row's own on a group row).
    #[serde(default, rename = "group-id")]
    group_id: Option<u64>,
    /// The enclosing group's name.
    #[serde(default, rename = "group-name")]
    group_name: String,
    /// The enclosing group's colour.
    #[serde(default, rename = "group-color")]
    group_color: String,
}

impl TabRow {
    /// A row for tab `id` whose views are live.
    #[must_use]
    pub fn new(id: u64, title: impl Into<String>, active: bool, pinned: bool, depth: u32) -> Self {
        Self::with_lifecycle(id, title, active, pinned, depth, TabLifecycle::Live)
    }

    /// A row for tab `id` with the lifecycle the core stated.
    #[must_use]
    pub fn with_lifecycle(
        id: u64,
        title: impl Into<String>,
        active: bool,
        pinned: bool,
        depth: u32,
        lifecycle: TabLifecycle,
    ) -> Self {
        Self {
            id,
            title: title.into(),
            active,
            pinned,
            depth,
            lifecycle,
            kind: TabKind::Tab,
            collapsed: false,
            has_children: false,
            color: String::new(),
            group_id: None,
            group_name: String::new(),
            group_color: String::new(),
        }
    }

    /// A group-header row.
    #[must_use]
    pub fn group(
        id: u64,
        title: impl Into<String>,
        depth: u32,
        collapsed: bool,
        has_children: bool,
        color: impl Into<String>,
    ) -> Self {
        let title = title.into();
        let color = color.into();
        Self {
            kind: TabKind::Group,
            collapsed,
            has_children,
            color: color.clone(),
            group_id: Some(id),
            group_name: title.clone(),
            group_color: color,
            ..Self::new(id, title, false, false, depth)
        }
    }

    /// This row with its collapse facts stated.
    #[must_use]
    pub fn with_collapse(mut self, collapsed: bool, has_children: bool) -> Self {
        self.collapsed = collapsed;
        self.has_children = has_children;
        self
    }

    /// This row inside group `id` called `name` with colour `color`.
    #[must_use]
    pub fn with_group(
        mut self,
        id: u64,
        name: impl Into<String>,
        color: impl Into<String>,
    ) -> Self {
        self.group_id = Some(id);
        self.group_name = name.into();
        self.group_color = color.into();
        self.color = self.group_color.clone();
        self
    }

    /// The core's tab id.
    #[must_use]
    pub const fn id(&self) -> u64 {
        self.id
    }

    /// What the row says.
    #[must_use]
    pub fn title(&self) -> &str {
        &self.title
    }

    /// Whether this is the tab the core made current.
    #[must_use]
    pub const fn active(&self) -> bool {
        self.active
    }

    /// Whether the core pinned this root.
    #[must_use]
    pub const fn pinned(&self) -> bool {
        self.pinned
    }

    /// How far this row is nested under a parent.
    #[must_use]
    pub const fn depth(&self) -> u32 {
        self.depth
    }

    /// Whether the core has this tab live, unloaded or crashed.
    #[must_use]
    pub const fn lifecycle(&self) -> TabLifecycle {
        self.lifecycle
    }

    /// Whether this row draws a tab or a group header.
    #[must_use]
    pub const fn kind(&self) -> TabKind {
        self.kind
    }

    /// Whether the core has collapsed this row's descendants.
    #[must_use]
    pub const fn collapsed(&self) -> bool {
        self.collapsed
    }

    /// Whether this row has at least one child node.
    #[must_use]
    pub const fn has_children(&self) -> bool {
        self.has_children
    }

    /// The group colour name for this row, or the empty string.
    #[must_use]
    pub fn color(&self) -> &str {
        &self.color
    }

    /// The enclosing group's id, when this row is in one.
    #[must_use]
    pub const fn group_id(&self) -> Option<u64> {
        self.group_id
    }

    /// The enclosing group's name, or the empty string.
    #[must_use]
    pub fn group_name(&self) -> &str {
        &self.group_name
    }

    /// The enclosing group's colour, or the empty string.
    #[must_use]
    pub fn group_color(&self) -> &str {
        &self.group_color
    }
}

/// The horizontal strip: the core's revision and its rows in strip order.
///
/// The revision is the core's, carried so a host can skip drawing a snapshot it
/// already has; equal revisions name the same strip.  An empty strip is a
/// session before the core has sent one, and is what every chrome built without
/// tabs draws.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct TabStrip {
    revision: u64,
    /// The rows.  The wire calls the array `tabs`; the field keeps the word the
    /// chrome draws so a reader of this crate is not looking at the protocol.
    #[serde(alias = "tabs")]
    rows: Vec<TabRow>,
}

impl TabStrip {
    /// A strip at `revision` with `rows`.
    #[must_use]
    pub fn new(revision: u64, rows: Vec<TabRow>) -> Self {
        Self { revision, rows }
    }

    /// The strip with no row, at revision 0.
    #[must_use]
    pub fn empty() -> Self {
        Self::default()
    }

    /// The core's strip revision.
    #[must_use]
    pub const fn revision(&self) -> u64 {
        self.revision
    }

    /// The rows, in strip order.
    #[must_use]
    pub fn rows(&self) -> &[TabRow] {
        &self.rows
    }

    /// Whether the core has sent no row yet.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }
}

/// One row of a prompt list, as the core stated it.
///
/// The row is a value the core owns: the id is what an action is about, the
/// title and detail are what a person reads, `annotation` is the short margin
/// text a command knows about the row (a key, a site, a size), `marked` is the
/// core's multi-selection state, and attributes are policy data (a source, a
/// tree depth, a group) the chrome may show without understanding.  The chrome
/// draws the row and never decides which one is selected or what running it
/// does (M2-01).
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PromptRow {
    id: String,
    title: String,
    #[serde(default)]
    detail: String,
    /// Marginalia's margin: a short fact beside the title, never part of it.
    #[serde(default)]
    annotation: String,
    #[serde(default)]
    marked: bool,
    #[serde(default)]
    attributes: BTreeMap<String, String>,
}

impl PromptRow {
    /// A row named `id` whose visible text is `title`.
    #[must_use]
    pub fn new(id: impl Into<String>, title: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            title: title.into(),
            detail: String::new(),
            annotation: String::new(),
            marked: false,
            attributes: BTreeMap::new(),
        }
    }

    /// The row with a secondary line.
    #[must_use]
    pub fn with_detail(mut self, detail: impl Into<String>) -> Self {
        self.detail = detail.into();
        self
    }

    /// The row with a short annotation beside its title.
    #[must_use]
    pub fn with_annotation(mut self, annotation: impl Into<String>) -> Self {
        self.annotation = annotation.into();
        self
    }

    /// The row marked as one of the prompt's selections.
    #[must_use]
    pub fn with_marked(mut self, marked: bool) -> Self {
        self.marked = marked;
        self
    }

    /// The row with one attribute the core attached to it.
    #[must_use]
    pub fn with_attribute(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(key.into(), value.into());
        self
    }

    /// The core's id for this row.
    #[must_use]
    pub fn id(&self) -> &str {
        &self.id
    }

    /// What the row says.
    #[must_use]
    pub fn title(&self) -> &str {
        &self.title
    }

    /// The secondary line, empty when the row has none.
    #[must_use]
    pub fn detail(&self) -> &str {
        &self.detail
    }

    /// The margin text the command attached, empty when there is none.
    #[must_use]
    pub fn annotation(&self) -> &str {
        &self.annotation
    }

    /// Whether the core marked this row in its multi-selection.
    #[must_use]
    pub const fn marked(&self) -> bool {
        self.marked
    }

    /// The attributes the core attached, in key order.
    #[must_use]
    pub fn attributes(&self) -> &BTreeMap<String, String> {
        &self.attributes
    }
}

/// How the chrome presents a prompt: the bottom prompt, or a traditional menu
/// anchored at a frame point.  Absent is the prompt, so an older core and an
/// ordinary prompt share one wire shape.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PromptStyle {
    /// The bottom prompt: title, input, rows and preview.
    #[default]
    Prompt,
    /// A traditional context menu drawn over the page at its anchor.
    Menu,
}

impl PromptStyle {
    /// Whether this is the ordinary bottom prompt, so the default stays out
    /// of the serialized state.
    #[must_use]
    pub const fn is_prompt(&self) -> bool {
        matches!(self, Self::Prompt)
    }
}

/// Where a menu prompt opens, in the frame's logical points.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PromptAnchor {
    x: i32,
    y: i32,
}

impl PromptAnchor {
    /// The anchor at `(x, y)` in frame points.
    #[must_use]
    pub const fn new(x: i32, y: i32) -> Self {
        Self { x, y }
    }

    /// The horizontal point.
    #[must_use]
    pub const fn x(&self) -> i32 {
        self.x
    }

    /// The vertical point.
    #[must_use]
    pub const fn y(&self) -> i32 {
        self.y
    }
}

/// The prompt list: a title, the current input, the selected row index, the
/// rows the core rendered (top-N), the total number of matches before that
/// limit, and an optional preview.
///
/// The whole value is the core's snapshot, not a widget model: the core owns
/// filtering, selection, marks and actions, and a chrome backend only shows
/// them.  An absent prompt is how a closed prompt is represented, so
/// ([`ChromeState::prompt`]) returns `None` and a backend hides its area
/// (M2-01).
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct Prompt {
    title: String,
    input: String,
    selected: usize,
    /// The index in the whole match list of the first row in `rows`.  A core
    /// that renders only the first matches sends none, which is 0.
    #[serde(default)]
    offset: usize,
    rows: Vec<PromptRow>,
    /// How many rows matched before the core applied its limit.  Zero is an
    /// older core that does not send the count.
    #[serde(default)]
    total: usize,
    #[serde(default)]
    preview: Option<String>,
    /// The presentation the core asked for; absent is the bottom prompt.
    #[serde(default, skip_serializing_if = "PromptStyle::is_prompt")]
    style: PromptStyle,
    /// Where a menu prompt opens, in frame points.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    anchor: Option<PromptAnchor>,
}

impl Prompt {
    /// A prompt showing `title`, the current `input`, `rows`, and `selected`.
    #[must_use]
    pub fn new(
        title: impl Into<String>,
        input: impl Into<String>,
        selected: usize,
        rows: Vec<PromptRow>,
    ) -> Self {
        Self {
            title: title.into(),
            input: input.into(),
            selected,
            offset: 0,
            rows,
            total: 0,
            preview: None,
            style: PromptStyle::Prompt,
            anchor: None,
        }
    }

    /// The prompt drawn as a traditional menu at `anchor`.
    #[must_use]
    pub const fn with_menu(mut self, anchor: PromptAnchor) -> Self {
        self.style = PromptStyle::Menu;
        self.anchor = Some(anchor);
        self
    }

    /// The presentation the core asked for.
    #[must_use]
    pub const fn style(&self) -> PromptStyle {
        self.style
    }

    /// Whether the core asked for the traditional menu presentation.
    #[must_use]
    pub const fn is_menu(&self) -> bool {
        matches!(self.style, PromptStyle::Menu)
    }

    /// The point where a menu opens, or `None` for an anchored-off prompt.
    #[must_use]
    pub const fn anchor(&self) -> Option<PromptAnchor> {
        self.anchor
    }

    /// The prompt with the total number of matches before its limit.
    #[must_use]
    pub fn with_total(mut self, total: usize) -> Self {
        self.total = total;
        self
    }

    /// The prompt whose window starts at OFFSET in the whole match list.
    #[must_use]
    pub fn with_offset(mut self, offset: usize) -> Self {
        self.offset = offset;
        self
    }

    /// The prompt with a preview line.
    #[must_use]
    pub fn with_preview(mut self, preview: impl Into<String>) -> Self {
        self.preview = Some(preview.into());
        self
    }

    /// The prompt's title, for example `Open URL`.
    #[must_use]
    pub fn title(&self) -> &str {
        &self.title
    }

    /// The text the user has typed into the prompt so far.
    #[must_use]
    pub fn input(&self) -> &str {
        &self.input
    }

    /// The index of the selected row in [`Prompt::rows`].
    #[must_use]
    pub const fn selected(&self) -> usize {
        self.selected
    }

    /// The index in the whole match list of the first row in [`Prompt::rows`].
    ///
    /// The core scrolls the window as the selection moves, so
    /// `offset + selected` is the selected row's position in the list, and
    /// `total` is how many rows matched.
    #[must_use]
    pub const fn offset(&self) -> usize {
        self.offset
    }

    /// The rows the core rendered, in display order.
    #[must_use]
    pub fn rows(&self) -> &[PromptRow] {
        &self.rows
    }

    /// The number of matches before the core's limit, or 0 when it sent none.
    #[must_use]
    pub const fn total(&self) -> usize {
        self.total
    }

    /// The preview of the selected row, when the core has one.
    #[must_use]
    pub fn preview(&self) -> Option<&str> {
        self.preview.as_deref()
    }
}

/// One key under a half-typed prefix, as the which-key display shows it.
///
/// A group is a key that opens another prefix rather than running a command, so
/// the window can say there is more grammar behind it.  The row is a value the
/// host built from the core's compiled keymap; the core does not send a row per
/// keystroke.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct WhichKeyRow {
    key: String,
    #[serde(default)]
    command: String,
    #[serde(default)]
    group: bool,
}

impl WhichKeyRow {
    /// A row for `key`: the command it runs, or a group when `group` is true.
    #[must_use]
    pub fn new(key: impl Into<String>, command: impl Into<String>, group: bool) -> Self {
        Self {
            key: key.into(),
            command: command.into(),
            group,
        }
    }

    /// The next chord, without the prefix.
    #[must_use]
    pub fn key(&self) -> &str {
        &self.key
    }

    /// The command it runs, or the empty string for a group.
    #[must_use]
    pub fn command(&self) -> &str {
        &self.command
    }

    /// Whether the key opens another prefix.
    #[must_use]
    pub const fn group(&self) -> bool {
        self.group
    }
}

/// The which-key panel: the prefix that is pending and the keys under it.
///
/// The host builds this after a pause, from the compiled keymap it already has;
/// the window draws it and nothing else.  It is absent when no prefix is pending,
/// which is the state almost every frame has.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct WhichKey {
    prefix: String,
    rows: Vec<WhichKeyRow>,
    /// The most characters a which-key row may ask for before it wraps.
    #[serde(default = "default_which_key_max_chars", rename = "max-chars")]
    max_chars: u32,
    /// The most choices the panel draws before it says how many it left out.
    #[serde(default = "default_which_key_max_rows", rename = "max-rows")]
    max_rows: u32,
    /// The most lines the panel may draw, wrapped rows included.
    #[serde(default = "default_which_key_max_lines", rename = "max-lines")]
    max_lines: u32,
}

fn default_which_key_max_chars() -> u32 {
    72
}

fn default_which_key_max_rows() -> u32 {
    12
}

fn default_which_key_max_lines() -> u32 {
    14
}

impl WhichKey {
    /// A panel for `prefix` with `rows` and the core's default drawing caps.
    #[must_use]
    pub fn new(prefix: impl Into<String>, rows: Vec<WhichKeyRow>) -> Self {
        Self {
            prefix: prefix.into(),
            rows,
            max_chars: default_which_key_max_chars(),
            max_rows: default_which_key_max_rows(),
            max_lines: default_which_key_max_lines(),
        }
    }

    /// The panel with the core's three drawing caps (ADR-098).
    #[must_use]
    pub fn with_limits(mut self, max_chars: u32, max_rows: u32, max_lines: u32) -> Self {
        self.max_chars = max_chars;
        self.max_rows = max_rows;
        self.max_lines = max_lines;
        self
    }

    /// The most characters a row may ask for before it wraps.
    #[must_use]
    pub const fn max_chars(&self) -> u32 {
        self.max_chars
    }

    /// The most choices the panel draws before it says how many it left out.
    #[must_use]
    pub const fn max_rows(&self) -> u32 {
        self.max_rows
    }

    /// The most lines the panel may draw, wrapped rows included.
    #[must_use]
    pub const fn max_lines(&self) -> u32 {
        self.max_lines
    }

    /// The prefix the person has typed.
    #[must_use]
    pub fn prefix(&self) -> &str {
        &self.prefix
    }

    /// The keys under it, in the order the host built them.
    #[must_use]
    pub fn rows(&self) -> &[WhichKeyRow] {
        &self.rows
    }
}

/// The theme the core's faces sheet is drawn with (M3-06).
///
/// `system` is not resolved here: the core publishes both sheets and this type
/// records which one the configuration asked for, because only the window can see
/// the platform's dark-mode setting.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Theme {
    /// Follow the platform's preference; the window decides which sheet to use.
    #[default]
    System,
    /// The light sheet, whatever the platform prefers.
    Light,
    /// The dark sheet, whatever the platform prefers.
    Dark,
}

/// The stylesheets the core's faces render to, and the theme that chose them
/// (M3-06).
///
/// The core owns the palette (`defface` in Scheme) and sends both sheets, so a
/// window that follows the system can pick one without asking again.  Empty
/// sheets are the state before the core's `faces.changed` arrives, and a backend
/// must draw exactly as it did before rather than guess a colour.
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(default)]
pub struct Faces {
    theme: Theme,
    light: String,
    dark: String,
}

impl Faces {
    /// The theme the configuration asked for.
    #[must_use]
    pub fn theme(&self) -> Theme {
        self.theme
    }

    /// Whether the core has published no sheet at all.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.light.is_empty() && self.dark.is_empty()
    }

    /// The sheet to install for a window whose platform prefers (or does not
    /// prefer) dark text.
    #[must_use]
    pub fn css(&self, dark: bool) -> &str {
        if dark { &self.dark } else { &self.light }
    }

    /// The sheet a backend should install, or `None` when it already has it.
    ///
    /// @var{installed} is the `(css, dark)` pair the backend last loaded into the
    /// window, and @var{dark} is the platform's preference for a `system` theme.
    /// The pair is compared, and not only the CSS text: a theme flip that leaves
    /// the two sheets' text equal still has to reload the provider, because the
    /// window asked a different question and a later change of the text alone
    /// would otherwise be installed under the wrong answer.  An empty sheet is
    /// the state before `faces.changed` arrives, and nothing is installed for it,
    /// so a window that has never heard of faces draws exactly as before.
    #[must_use]
    pub fn to_install<'a>(
        &'a self,
        installed: Option<(&str, bool)>,
        dark: bool,
    ) -> Option<(bool, &'a str)> {
        if self.is_empty() {
            return None;
        }
        let css = self.css(dark);
        if installed.is_some_and(|(text, was_dark)| text == css && was_dark == dark) {
            return None;
        }
        Some((dark, css))
    }
}

/// The chrome's arrangement: the browser interface or the Emacs one.
///
/// The core owns the choice from its `interface` config row; a backend draws the
/// arrangement it names and never picks one.  The browser interface keeps the
/// horizontal strip above the page, and the Emacs interface hides the strip
/// unless the core's layout names a strip row.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Interface {
    /// The browser arrangement: a strip above the page and a bottom bar.
    #[default]
    Browser,
    /// The Emacs arrangement: no strip by default and an inverse mode line.
    Emacs,
}

/// Where the tab strip is drawn.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum StripPosition {
    /// A horizontal row above the page.
    #[default]
    Horizontal,
    /// A vertical column on the page's left.
    Left,
    /// A vertical column on the page's right.
    Right,
    /// No strip is drawn.
    Off,
}

/// Where a clickable history button (back or forward) is drawn (ADR-113).
///
/// The core's `back-button` and `forward-button` rows choose one of these per
/// button; the host draws the widget at that place and routes a click as the
/// same `back`/`forward` command the keyboard runs.  Off is the default, and it
/// is omitted from the serialized layout so a state from before the rows draws
/// exactly as it did.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum NavButtonPlacement {
    /// No button is drawn.
    #[default]
    Off,
    /// At the start of the tab strip.
    StripStart,
    /// At the end of the tab strip.
    StripEnd,
    /// At the start of the mode line.
    ModeLineStart,
    /// At the end of the mode line.
    ModeLineEnd,
    /// At the start of the echo area.
    EchoStart,
    /// At the end of the echo area.
    EchoEnd,
}

impl NavButtonPlacement {
    /// Whether this placement draws no button, so the field can be omitted.
    #[must_use]
    pub const fn is_off(&self) -> bool {
        matches!(self, Self::Off)
    }

    /// The placement's name as the wire and a report spell it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::StripStart => "strip-start",
            Self::StripEnd => "strip-end",
            Self::ModeLineStart => "mode-line-start",
            Self::ModeLineEnd => "mode-line-end",
            Self::EchoStart => "echo-start",
            Self::EchoEnd => "echo-end",
        }
    }
}

/// The chrome's layout: the interface and the strip's placement (M3-06's
/// appearance work).
///
/// The core publishes it as `chrome.layout`; the window draws it and decides
/// none of it.  The default is the browser interface with the horizontal strip
/// above the page, which is what a state from before `chrome.layout` draws.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(default, rename_all = "kebab-case")]
pub struct ChromeLayout {
    interface: Interface,
    strip_position: StripPosition,
    strip_width: u32,
    strip_title_max_chars: u32,
    strip_close_glyph: String,
    #[serde(skip_serializing_if = "NavButtonPlacement::is_off")]
    back_button: NavButtonPlacement,
    #[serde(skip_serializing_if = "NavButtonPlacement::is_off")]
    forward_button: NavButtonPlacement,
}

impl Default for ChromeLayout {
    fn default() -> Self {
        Self {
            interface: Interface::default(),
            strip_position: StripPosition::default(),
            strip_width: 20,
            strip_title_max_chars: 32,
            strip_close_glyph: "\u{00D7}".to_owned(),
            back_button: NavButtonPlacement::default(),
            forward_button: NavButtonPlacement::default(),
        }
    }
}

impl ChromeLayout {
    /// The layout the core's rows name, with the strip's drawing constants.
    #[must_use]
    pub fn new(
        interface: Interface,
        strip_position: StripPosition,
        strip_width: u32,
        strip_title_max_chars: u32,
        strip_close_glyph: impl Into<String>,
    ) -> Self {
        Self {
            interface,
            strip_position,
            strip_width,
            strip_title_max_chars,
            strip_close_glyph: strip_close_glyph.into(),
            back_button: NavButtonPlacement::default(),
            forward_button: NavButtonPlacement::default(),
        }
    }

    /// The interface the core chose.
    #[must_use]
    pub const fn interface(&self) -> Interface {
        self.interface
    }

    /// Where the tab strip goes.
    #[must_use]
    pub const fn strip_position(&self) -> StripPosition {
        self.strip_position
    }

    /// The vertical strip's width in columns.
    #[must_use]
    pub const fn strip_width(&self) -> u32 {
        self.strip_width
    }

    /// The most characters a tab title asks for before it is ellipsized.
    #[must_use]
    pub const fn strip_title_max_chars(&self) -> u32 {
        self.strip_title_max_chars
    }

    /// The glyph the tab close mark draws.
    #[must_use]
    pub fn strip_close_glyph(&self) -> &str {
        &self.strip_close_glyph
    }

    /// Where the clickable back button is drawn.
    #[must_use]
    pub const fn back_button(&self) -> NavButtonPlacement {
        self.back_button
    }

    /// Where the clickable forward button is drawn.
    #[must_use]
    pub const fn forward_button(&self) -> NavButtonPlacement {
        self.forward_button
    }

    /// The layout with the back button at `placement`.
    #[must_use]
    pub const fn with_back_button(mut self, placement: NavButtonPlacement) -> Self {
        self.back_button = placement;
        self
    }

    /// The layout with the forward button at `placement`.
    #[must_use]
    pub const fn with_forward_button(mut self, placement: NavButtonPlacement) -> Self {
        self.forward_button = placement;
        self
    }
}

/// Everything the chrome draws, as one comparable value.
///
/// Compare two of these and you have the answer to M0-08's question.  The type is
/// `Clone` because [`Chrome`](crate::Chrome) keeps the state it rendered and a caller
/// keeps the state it built; it has no interior mutability, no handle and no reference,
/// so "one writer per state" (invariant 4) is a property of the shape: whoever holds the
/// value is the writer, and the backends are handed a borrow.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ChromeState {
    mode_line: ModeLine,
    echo: Echo,
    #[serde(default)]
    tabs: TabStrip,
    /// The open prompt, or `None` when no prompt is showing.  Optional on the
    /// wire for the same reason `tabs` is: a state from a peer before M2-01 has
    /// no prompt to draw.
    #[serde(default)]
    prompt: Option<Prompt>,
    /// The faces sheet the core published, and the theme it chose (M3-06).
    /// Optional on the wire for the reason `tabs` and `prompt` are: a state from
    /// a peer before faces has no sheet to install.
    #[serde(default)]
    faces: Faces,
    /// The chrome's layout: the interface and the tab strip's placement.
    /// Optional on the wire so a state from before `chrome.layout` draws the
    /// browser arrangement.
    #[serde(default)]
    layout: ChromeLayout,
    /// The which-key panel, or `None` when no prefix is waiting.  Optional on the
    /// wire so a state from a peer before which-key still draws.
    #[serde(default)]
    which_key: Option<WhichKey>,
    /// The window's title, when the core named one (ADR-095).  The core owns the
    /// name -- it is the focused page's title and the browser's own, and it says
    /// what the window is showing -- so the window applies the string it was given
    /// and keeps its own name only until one arrives.  Optional on the wire and
    /// omitted when absent, so a state from a peer before the title still parses
    /// and two states that name no title compare equal.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    window_title: Option<String>,
}

impl ChromeState {
    /// The state of a buffer showing `url` with `title`, loading as `load`, and nothing
    /// echoed.
    ///
    /// This is M0-08's constructor: the three facts the host has from the engine's
    /// `view.*` events (README.md, the IPC), turned into a mode line in one place.
    /// The echo area is built empty; a caller that has a message uses
    /// [`ChromeState::with_message`] or [`ChromeState::with_error`], and a caller with a
    /// partly built chrome uses [`ChromeState::from_parts`].
    #[must_use]
    pub fn mode_line(url: &str, title: &str, load: LoadState) -> Self {
        Self {
            mode_line: ModeLine::from_facts(url, title, load),
            echo: Echo::nothing(),
            tabs: TabStrip::empty(),
            prompt: None,
            faces: Faces::default(),
            layout: ChromeLayout::default(),
            which_key: None,
            window_title: None,
        }
    }

    /// A state from a mode line and an echo area that a caller built itself.
    #[must_use]
    pub fn from_parts(mode_line: ModeLine, echo: Echo) -> Self {
        Self {
            mode_line,
            echo,
            tabs: TabStrip::empty(),
            prompt: None,
            faces: Faces::default(),
            layout: ChromeLayout::default(),
            which_key: None,
            window_title: None,
        }
    }

    /// The state with `title` as the window's title.
    #[must_use]
    pub fn with_window_title(mut self, title: Option<String>) -> Self {
        self.window_title = title;
        self
    }

    /// The window's title the core named, or `None` when it has named none.
    #[must_use]
    pub fn window_title(&self) -> Option<&str> {
        self.window_title.as_deref()
    }

    /// The state with `tabs` as its strip.
    #[must_use]
    pub fn with_tabs(mut self, tabs: TabStrip) -> Self {
        self.tabs = tabs;
        self
    }

    /// The horizontal tab strip.
    #[must_use]
    pub fn tabs(&self) -> &TabStrip {
        &self.tabs
    }

    /// The state with `prompt` as its open prompt, or with none.
    #[must_use]
    pub fn with_prompt(mut self, prompt: Option<Prompt>) -> Self {
        self.prompt = prompt;
        self
    }

    /// The state with `faces` as the stylesheet a window draws with.
    #[must_use]
    pub fn with_faces(mut self, faces: Faces) -> Self {
        self.faces = faces;
        self
    }

    /// The faces sheet and the theme that chose it.
    #[must_use]
    pub fn faces(&self) -> &Faces {
        &self.faces
    }

    /// The state with `layout` as the chrome's arrangement.
    #[must_use]
    pub fn with_layout(mut self, layout: ChromeLayout) -> Self {
        self.layout = layout;
        self
    }

    /// The chrome's layout: the interface, the tab strip's placement and its
    /// drawing constants.
    #[must_use]
    pub fn layout(&self) -> ChromeLayout {
        self.layout.clone()
    }

    /// The open prompt, or `None` when no prompt is showing.
    #[must_use]
    pub fn prompt(&self) -> Option<&Prompt> {
        self.prompt.as_ref()
    }

    /// The state with `which_key` as its prefix hint, or with none.
    #[must_use]
    pub fn with_which_key(mut self, which_key: Option<WhichKey>) -> Self {
        self.which_key = which_key;
        self
    }

    /// The which-key panel, or `None` when no prefix is waiting.
    #[must_use]
    pub fn which_key(&self) -> Option<&WhichKey> {
        self.which_key.as_ref()
    }

    /// The mode line's spans, in drawing order.
    #[must_use]
    pub fn mode_line_spans(&self) -> &[Span] {
        self.mode_line.spans()
    }

    /// The echo area.
    #[must_use]
    pub fn echo(&self) -> &Echo {
        &self.echo
    }

    /// The echo area's spans, in drawing order.
    #[must_use]
    pub fn echo_spans(&self) -> &[Span] {
        self.echo.spans()
    }

    /// How the echo area is to be read.
    #[must_use]
    pub fn echo_kind(&self) -> EchoKind {
        self.echo.kind()
    }

    /// The state with `echo` as its echo area.
    #[must_use]
    pub fn with_echo(mut self, echo: Echo) -> Self {
        self.echo = echo;
        self
    }

    /// The state with `text` echoed as an ordinary message.
    #[must_use]
    pub fn with_message(self, text: impl Into<String>) -> Self {
        self.with_echo(Echo::message(text))
    }

    /// The state with `text` echoed as an error.
    #[must_use]
    pub fn with_error(self, text: impl Into<String>) -> Self {
        self.with_echo(Echo::error(text))
    }
}
