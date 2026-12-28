// anansi-ipc -- the wire codec: one message in, one line out.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The codec: a [`Message`] to the one line that crosses the socket, and a line
//! back to a [`Message`].
//!
//! There is no I/O here, no clock, no socket and no OS call.  A codec that could
//! block is a codec nobody can test exhaustively, and this one has to be tested
//! exhaustively because everything the two processes say passes through it: it
//! is pure, so a malformed line, an unknown method or an unsupported version is
//! provable by a function call rather than by a transcript.
//!
//! # What the codec guarantees, and why each rule exists
//!
//! - *One line per message.*  [`encode`] never returns a string with a newline in
//!   it: JSON escapes control characters, so a title with a line break inside is
//!   still one line on the wire.  That is the whole framing rule (README.md,
//!   The IPC), and it is what makes `socat` a valid debugging tool.
//! - *Schema order.*  The envelope's own keys are written in the order
//!   `protocol/schema.json` declares them, because a transcript that reads in
//!   the same order as the schema is a transcript a reader can compare with it.
//!   Only the fields of a payload keep JSON's own order, which no reader may
//!   depend on.
//! - *An unknown field is ignored, an unknown name is not.*  A newer peer may add
//!   a field to a message and an older peer still decodes it; a method or event
//!   name this version does not know is refused, because a peer that quietly
//!   accepts a call it cannot answer is harder to diagnose than one that says so
//!   (README.md, the IPC).  The names are closed lists that mirror the
//!   schema, and `tests/schema.rs` keeps the mirror honest.
//! - *A message is one of six envelopes and never a mixture.*  A line carrying
//!   both an `id` and an `event` would be neither a request nor an event, and a
//!   receiver that had to guess which it meant would answer one of them wrongly.
//! - *Size-bounded.*  Nothing is decoded before its length is checked, because a
//!   length check after an allocation is a length check that already cost the
//!   memory.

use std::fmt;

use serde_json::{Map, Value};

use crate::PROTOCOL_VERSION;

/// The largest line this codec will read or accept, in bytes: one mebibyte.
///
/// The bound exists because the peer is a process, not a trusted caller: without
/// it a peer could make the receiver allocate without limit by never sending a
/// newline, and a socket in a runtime directory is not a memory-exhaustion
/// strategy anybody planned for.  One mebibyte is chosen to be *generously*
/// above every message v0 has: the largest real payload is a batch of visit-tree
/// nodes or a screenshot's metadata, tens of kibibytes at most, so the bound
/// leaves an order of magnitude of headroom for a message this version has not
/// thought of.  It is also small enough to be a bound rather than a formality: a
/// receiver that hits it has a constant-size buffer, not a growing one, and the
/// number is low enough that the transport can drain and reject the line instead
/// of pretending to parse it.  Raising it is a protocol change, made in the
/// schema's own terms and in the same commit that needs the larger message.
pub const MAX_LINE_BYTES: usize = 1024 * 1024;

/// How many characters the handshake token has: 32 random bytes in lowercase hex.
///
/// The schema pins `handshakeToken` to `^[0-9a-f]{64}$`, and this is the same
/// rule rather than a looser copy of it: a codec that accepted more than the
/// contract would be a second, quieter contract.  The launcher mints the token
/// through [`crate::Endpoint`], which enforces it too, so a peer that gets this
/// wrong gets it wrong before anything reaches the wire.
const TOKEN_CHARS: usize = 64;

/// The keys that choose which envelope a line is.
///
/// The schema calls these fields reserved, and it is right to: they are what a
/// reader discriminates on, so a line that carries two sets of them is not two
/// messages and not one, and this codec refuses it rather than picking a
/// reading.  Every other key is a payload field or an unknown field, and an
/// unknown field is ignored.
const ENVELOPE_KEYS: [&str; 6] = ["hello", "hello-ack", "event", "id", "method", "ok"];

/// A method a request may name.
///
/// The names are the schema's, and the enum exists so that the Rust side cannot
/// misspell one: a call site writes `Method::ViewCreate` and the compiler checks
/// it, where a string would only fail once the peer read it.  Adding a method
/// means editing `protocol/schema.json`, [`crate::METHODS`] and this enum
/// together, and `tests/codec.rs` fails until they agree.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Method {
    /// `view.create`: ask the host for an engine view for a buffer.
    ViewCreate,
    /// `view.command`: send one command (navigate, reload, stop, evaluate) to one view.
    ViewCommand,
    /// `view.destroy`: release a view and everything the host holds for it.
    ViewDestroy,
    /// `tree.subtree`: the branch under one node of the derived index (M4-03).
    TreeSubtree,
    /// `tree.siblings`: the other children of one node's parent (M4-03).
    TreeSiblings,
    /// `tree.search`: search one tree's titles and URLs, best match first (M4-03).
    TreeSearch,
    /// `tree.rebuild`: rebuild the index's visit tree from the canonical file (M4-03).
    TreeRebuild,
    /// `job.start`: spawn a supervised background child (M3-09).
    JobStart,
    /// `job.cancel`: signal a running job and wait for its child to end (M3-09).
    JobCancel,
    /// `download.cancel`: ask the host to stop a download (M4-09).
    DownloadCancel,
    /// `download.open`: open a finished download with the desktop's opener (M4-09).
    DownloadOpen,
    /// `download.reveal`: show a finished download in the file manager (M4-09).
    DownloadReveal,
    /// `policy.set`: replace the policy bundle the host executes (M6-01).
    PolicySet,
    /// `quit`: ask the host to tear the window and its engines down.
    Quit,
}

impl Method {
    /// Every method, in the order the schema lists them.
    ///
    /// The array is what `tests/codec.rs` compares against [`crate::METHODS`], so
    /// a method added to one list and not the other fails the suite instead of
    /// becoming a name that only one side can spell.
    pub const ALL: [Self; 14] = [
        Self::ViewCreate,
        Self::ViewCommand,
        Self::ViewDestroy,
        Self::TreeSubtree,
        Self::TreeSiblings,
        Self::TreeSearch,
        Self::TreeRebuild,
        Self::JobStart,
        Self::JobCancel,
        Self::DownloadCancel,
        Self::DownloadOpen,
        Self::DownloadReveal,
        Self::PolicySet,
        Self::Quit,
    ];

    /// The method's name on the wire, exactly as the schema spells it.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ViewCreate => "view.create",
            Self::ViewCommand => "view.command",
            Self::ViewDestroy => "view.destroy",
            Self::TreeSubtree => "tree.subtree",
            Self::TreeSiblings => "tree.siblings",
            Self::TreeSearch => "tree.search",
            Self::TreeRebuild => "tree.rebuild",
            Self::JobStart => "job.start",
            Self::JobCancel => "job.cancel",
            Self::DownloadCancel => "download.cancel",
            Self::DownloadOpen => "download.open",
            Self::DownloadReveal => "download.reveal",
            Self::PolicySet => "policy.set",
            Self::Quit => "quit",
        }
    }

    /// The method a name on the wire means, or [`None`] if this version does not
    /// know it.
    ///
    /// A caller that gets `None` has to reject the message, not guess: that is
    /// the rule `unknown-method` exists to enforce.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|method| method.as_str() == name)
    }
}

impl fmt::Display for Method {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

/// An event in the protocol, in either direction.
///
/// Most events are coalescible, which is a property of the event, not of this
/// enum: the schema states it per event so that whoever drops an undelivered one
/// can justify it.  `Command` is reliable and may not be dropped: a keystroke the
/// user gave is not superseded by a later one.  The codec itself never coalesces
/// anything, and it does not enforce the direction on decode -- that belongs to
/// the side that received the line, which knows which direction it is
/// (`EventName::direction`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum EventName {
    /// `view.load-changed`: a view started, finished or failed a load.
    ViewLoadChanged,
    /// `view.title-changed`: the page in a view has a new title.
    ViewTitleChanged,
    /// `view.url-changed`: the view's current URL moved, without a load.
    ViewUrlChanged,
    /// `view.crashed`: the renderer behind a view ended.
    ViewCrashed,
    /// `view.find-changed`: the page's match count and active match for a find.
    ViewFindChanged,
    /// `command`: the host routed a key and the core must run the command.
    Command,
    /// `prompt.input`: the host routed text or a named key into the open prompt.
    PromptInput,
    /// `view.show`: the core placed or resized a view in its window.
    ViewShow,
    /// `view.focus`: the core moved focus to or away from a view.
    ViewFocus,
    /// `keymap.changed`: the core compiled a keymap for the host to route with.
    KeymapChanged,
    /// `faces.changed`: the core published the stylesheet its faces render to.
    FacesChanged,
    /// `chrome.layout`: the core published the chrome's interface and strip placement.
    ChromeLayout,
    /// `chrome.mode-line`: the core's mode line, as the spans a window draws.
    ChromeModeLine,
    /// `chrome.rows`: the core's echo area holds rows for the window to draw.
    ChromeRows,
    /// `view.new-tab-request`: the engine asked for a new tab.
    ViewNewTabRequest,
    /// `view.permission-request`: the engine is holding a page's permission request.
    ViewPermissionRequest,
    /// `view.permission-decision`: the core's answer to a page's permission request.
    ViewPermissionDecision,
    /// `view.context-menu`: the person asked for a context menu at a point.
    ViewContextMenu,
    /// `tab.click`: the person clicked a tab in the strip: activate it or close it.
    TabClick,
    /// `window.resized`: the window's page area changed size.
    WindowResized,
    /// `view.hide`: the core took a view out of the window without destroying it.
    ViewHide,
    /// `view.suspend`: the core released a view's engine surface but kept its handle.
    ViewSuspend,
    /// `view.resume`: the core rebuilt a suspended view under the same handle.
    ViewResume,
    /// `tab.strip`: the core's horizontal tab strip, in its current order.
    TabStrip,
    /// `prompt`: the core's open prompt, its rows, selection and preview.
    Prompt,
    /// `prompt.close`: the core closed its prompt.
    PromptClose,
    /// `job.progress`: a supervised job's progress, coalesced (M3-09).
    JobProgress,
    /// `job.finished`: a supervised job is over (M3-09).
    JobFinished,
    /// `download.progress`: a download the host is writing has new progress (M4-09).
    DownloadProgress,
    /// `download.finished`: a download is over (M4-09).
    DownloadFinished,
    /// `tree.append`: the core states nodes of one of its trees for the index (M4-03).
    TreeAppend,
}

/// Which way an event travels.
///
/// The direction is declared per event in the schema and mirrored here because a
/// receiver has to reject an event sent the wrong way: a core that received a
/// `view.show` would have nothing to apply it to, and a host that received a
/// `view.title-changed` would be hearing its own report read back.  It is one
/// enum rather than two lists so that a new event cannot be added without
/// answering the question.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum EventDirection {
    /// The host reports something the engine did; the core applies it.
    HostToCore,
    /// The core states something it owns; the host applies it.
    CoreToHost,
}

impl EventDirection {
    /// The direction's name in the schema and in a diagnostic.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::HostToCore => "host-to-core",
            Self::CoreToHost => "core-to-host",
        }
    }

    /// The direction a schema name means, or [`None`] for a name this version
    /// does not have.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        [Self::HostToCore, Self::CoreToHost]
            .into_iter()
            .find(|direction| direction.as_str() == name)
    }
}

impl fmt::Display for EventDirection {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

impl EventName {
    /// Every event, in the order the schema lists them.
    pub const ALL: [Self; 31] = [
        Self::ViewLoadChanged,
        Self::ViewTitleChanged,
        Self::ViewUrlChanged,
        Self::ViewCrashed,
        Self::ViewFindChanged,
        Self::Command,
        Self::PromptInput,
        Self::ViewShow,
        Self::ViewFocus,
        Self::KeymapChanged,
        Self::FacesChanged,
        Self::ChromeLayout,
        Self::ChromeModeLine,
        Self::ChromeRows,
        Self::ViewNewTabRequest,
        Self::ViewPermissionRequest,
        Self::ViewPermissionDecision,
        Self::ViewContextMenu,
        Self::TabClick,
        Self::WindowResized,
        Self::ViewHide,
        Self::ViewSuspend,
        Self::ViewResume,
        Self::TabStrip,
        Self::Prompt,
        Self::PromptClose,
        Self::JobProgress,
        Self::JobFinished,
        Self::DownloadProgress,
        Self::DownloadFinished,
        Self::TreeAppend,
    ];

    /// The event's name on the wire, exactly as the schema spells it.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ViewLoadChanged => "view.load-changed",
            Self::ViewTitleChanged => "view.title-changed",
            Self::ViewUrlChanged => "view.url-changed",
            Self::ViewCrashed => "view.crashed",
            Self::ViewFindChanged => "view.find-changed",
            Self::Command => "command",
            Self::PromptInput => "prompt.input",
            Self::ViewShow => "view.show",
            Self::ViewFocus => "view.focus",
            Self::KeymapChanged => "keymap.changed",
            Self::FacesChanged => "faces.changed",
            Self::ChromeLayout => "chrome.layout",
            Self::ChromeModeLine => "chrome.mode-line",
            Self::ChromeRows => "chrome.rows",
            Self::ViewNewTabRequest => "view.new-tab-request",
            Self::ViewPermissionRequest => "view.permission-request",
            Self::ViewPermissionDecision => "view.permission-decision",
            Self::ViewContextMenu => "view.context-menu",
            Self::TabClick => "tab.click",
            Self::WindowResized => "window.resized",
            Self::ViewHide => "view.hide",
            Self::ViewSuspend => "view.suspend",
            Self::ViewResume => "view.resume",
            Self::TabStrip => "tab.strip",
            Self::Prompt => "prompt",
            Self::PromptClose => "prompt.close",
            Self::JobProgress => "job.progress",
            Self::JobFinished => "job.finished",
            Self::DownloadProgress => "download.progress",
            Self::DownloadFinished => "download.finished",
            Self::TreeAppend => "tree.append",
        }
    }

    /// Which way this event travels, as the schema declares it.
    #[must_use]
    pub const fn direction(self) -> EventDirection {
        match self {
            Self::ViewLoadChanged
            | Self::ViewTitleChanged
            | Self::ViewUrlChanged
            | Self::ViewCrashed
            | Self::ViewFindChanged
            | Self::Command
            | Self::PromptInput
            | Self::ViewNewTabRequest
            | Self::ViewPermissionRequest
            | Self::ViewContextMenu
            | Self::TabClick
            | Self::WindowResized
            | Self::JobProgress
            | Self::JobFinished
            | Self::DownloadProgress
            | Self::DownloadFinished => EventDirection::HostToCore,
            Self::ViewShow
            | Self::ViewFocus
            | Self::KeymapChanged
            | Self::FacesChanged
            | Self::ChromeLayout
            | Self::ChromeModeLine
            | Self::ChromeRows
            | Self::ViewPermissionDecision
            | Self::ViewHide
            | Self::ViewSuspend
            | Self::ViewResume
            | Self::TabStrip
            | Self::Prompt
            | Self::PromptClose
            | Self::TreeAppend => EventDirection::CoreToHost,
        }
    }

    /// Every event that travels in `direction`, in [`EventName::ALL`]'s order.
    pub fn in_direction(direction: EventDirection) -> impl Iterator<Item = Self> {
        Self::ALL
            .into_iter()
            .filter(move |event| event.direction() == direction)
    }

    /// The event a name on the wire means, or [`None`] if this version does not
    /// know it.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|event| event.as_str() == name)
    }
}

impl fmt::Display for EventName {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

/// Why a request failed, as the small closed vocabulary the core switches on.
///
/// It is an enum rather than a string because the core has to *handle* each kind
/// differently, and a vocabulary nobody switches on is decoration.  A failure
/// that is none of these is a schema change, made in `protocol/schema.json`
/// first, never an invented string.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ErrorKind {
    /// The method is not in the schema's closed list.
    UnknownMethod,
    /// The line was not a message this version accepts, or was too large.
    Malformed,
    /// The host gave up waiting for the engine.
    Timeout,
    /// The peer declared a protocol version this side does not speak.
    UnsupportedVersion,
    /// The engine cannot do what was asked, named rather than emulated.
    CapabilityMissing,
    /// The derived index could not open, read or rebuild itself (M4-03).
    StoreFailed,
}

impl ErrorKind {
    /// Every kind, in the order the schema lists them.
    pub const ALL: [Self; 6] = [
        Self::UnknownMethod,
        Self::Malformed,
        Self::Timeout,
        Self::UnsupportedVersion,
        Self::CapabilityMissing,
        Self::StoreFailed,
    ];

    /// The kind's name on the wire, exactly as the schema spells it.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::UnknownMethod => "unknown-method",
            Self::Malformed => "malformed",
            Self::Timeout => "timeout",
            Self::UnsupportedVersion => "unsupported-version",
            Self::CapabilityMissing => "capability-missing",
            Self::StoreFailed => "store-failed",
        }
    }

    /// The kind a name on the wire means, or [`None`] if the vocabulary does not
    /// contain it.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.as_str() == name)
    }
}

impl fmt::Display for ErrorKind {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

/// The body of a failed answer: a kind, a sentence and the detail behind it.
///
/// The message is required and non-empty, because an error that says nothing is
/// a bug in the peer that produced it and the receiver cannot turn a bare code
/// into something a user reads.  The reason is optional, because whether there
/// is anything more to say -- the engine's own error string, the name of the
/// missing capability -- is the failing side's decision.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ErrorBody {
    /// Why the request failed.
    pub kind: ErrorKind,
    /// One sentence for a human, in plain English, saying what failed.
    pub message: String,
    /// The underlying detail, when the failing side has one.
    pub reason: Option<String>,
}

impl ErrorBody {
    /// A failure with a kind and a sentence, and nothing more to say.
    #[must_use]
    pub fn new(kind: ErrorKind, message: impl Into<String>) -> Self {
        Self {
            kind,
            message: message.into(),
            reason: None,
        }
    }

    /// The same failure with the detail a log line wants.
    #[must_use]
    pub fn with_reason(self, reason: impl Into<String>) -> Self {
        Self {
            reason: Some(reason.into()),
            ..self
        }
    }

    /// The closed kind a caller switches on.
    #[must_use]
    pub const fn kind(&self) -> ErrorKind {
        self.kind
    }
}

impl fmt::Display for ErrorBody {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.kind.as_str())?;
        formatter.write_str(": ")?;
        formatter.write_str(&self.message)?;
        if let Some(reason) = &self.reason {
            write!(formatter, " ({reason})")?;
        }
        Ok(())
    }
}

/// One message, as it crosses the socket.
///
/// The five envelopes are the schema's five, with `response` carrying its two
/// shapes as a [`Result`]: an answer is either a value or an error body, and a
/// type that says so makes the third case -- an answer that is neither -- a
/// decoding failure instead of a value somebody has to interpret.
#[derive(Clone, Debug, PartialEq)]
pub enum Message {
    /// The first line a peer sends: version, identity and the launcher's token.
    Hello {
        /// The protocol version the sender speaks.
        protocol: u32,
        /// The sender's own name, as a process listing and a log line spell it.
        name: String,
        /// The sender's own program version.  It is reported, never compared.
        version: String,
        /// The launcher's random token, echoed byte for byte.
        token: String,
    },
    /// The host's answer to [`Message::Hello`]: the version it agreed to and, when
    /// it drives one, the engine it can attach views from.
    HelloAck {
        /// The protocol version both sides will speak from here on.
        protocol: u32,
        /// The engine adapter this host drives, named as the schema's `$defs.engine`
        /// names it.  It is optional so that a host with no engine, or a peer written
        /// before the field existed, can still complete the handshake; a core that
        /// does not read it keeps its own default.
        engine: Option<String>,
    },
    /// A request: one named method, its named parameters, and an id to answer.
    Request {
        /// The caller's identifier, at least 1, unique among requests in flight.
        id: u64,
        /// The method to run.
        method: Method,
        /// The method's named parameters; always an object, `{}` when there are
        /// none, so no peer has to read an absent field as "defaults".
        params: Value,
    },
    /// An answer to a request, matched to it by id.
    Response {
        /// The id of the request being answered.
        id: u64,
        /// The value, or why there is none.
        result: Result<Value, ErrorBody>,
    },
    /// Something the host did that the core asked to hear about.
    Event {
        /// Which event happened.
        name: EventName,
        /// The event's fields, which sit at the top level of the line next to
        /// `event`.  It is always a JSON object, because an event's payload is
        /// named fields and not a single value.
        payload: Value,
    },
}

impl Message {
    /// The name of the envelope this message is, for an error sentence.
    ///
    /// A receiver that gets a message where another was expected has to say
    /// which one it got, and a name is what a log line and a `Protocol` error
    /// both need.
    #[must_use]
    pub const fn envelope(&self) -> &'static str {
        match self {
            Self::Hello { .. } => "hello",
            Self::HelloAck { .. } => "hello-ack",
            Self::Request { .. } => "request",
            Self::Response { .. } => "response",
            Self::Event { .. } => "event",
        }
    }
}

/// Why a line is not a message.
///
/// The variants are split the way a receiver has to act: `NotJson` and
/// `Malformed` mean "this line is not a message", `UnknownMethod` means "it is a
/// well-formed request for a method this version does not have", `TooLarge`
/// means the frame itself is unusable, and `UnsupportedVersion` means the two
/// sides disagree about the protocol rather than about this line.  A caller that
/// only had one error type would have to re-parse the sentence to tell them
/// apart, which is how a diagnostic becomes a guess.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DecodeError {
    /// The line is not JSON at all: a truncated or garbled frame.
    NotJson {
        /// What the JSON parser objected to, with its position.
        reason: String,
    },
    /// The line is JSON but not a message this contract accepts.
    Malformed {
        /// Which rule the line broke, in one sentence.
        reason: String,
    },
    /// The line names a method this version does not know.
    UnknownMethod {
        /// The name the peer used, kept verbatim so the diagnosis can quote it.
        name: String,
    },
    /// The line is longer than [`MAX_LINE_BYTES`].
    TooLarge {
        /// How long the line was, so the report can name both numbers.
        len: usize,
    },
    /// The handshake declares a protocol version this side does not speak.
    UnsupportedVersion {
        /// The version the peer declared.
        got: u32,
        /// The version this side speaks.
        expected: u32,
    },
}

impl DecodeError {
    /// The error kind a receiver should report for this failure.
    ///
    /// The mapping is here rather than at the call site so that a peer sending an
    /// unknown method is *answered* as `unknown-method` everywhere, and every
    /// other decoding failure as `malformed`, without each server inventing its
    /// own table.
    #[must_use]
    pub const fn kind(&self) -> ErrorKind {
        match self {
            Self::UnknownMethod { .. } => ErrorKind::UnknownMethod,
            Self::UnsupportedVersion { .. } => ErrorKind::UnsupportedVersion,
            Self::NotJson { .. } | Self::Malformed { .. } | Self::TooLarge { .. } => {
                ErrorKind::Malformed
            }
        }
    }

    /// A malformed line, built from a sentence.
    fn malformed(reason: impl Into<String>) -> Self {
        Self::Malformed {
            reason: reason.into(),
        }
    }
}

impl fmt::Display for DecodeError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotJson { reason } => write!(formatter, "the line is not JSON: {reason}"),
            Self::Malformed { reason } => write!(formatter, "the line is not a message: {reason}"),
            Self::UnknownMethod { name } => {
                write!(formatter, "the method {name} is not one this version knows")
            }
            Self::TooLarge { len } => write!(
                formatter,
                "the line is {len} bytes, over the {MAX_LINE_BYTES}-byte bound"
            ),
            Self::UnsupportedVersion { got, expected } => write!(
                formatter,
                "the peer speaks protocol {got} and this side speaks {expected}"
            ),
        }
    }
}

impl std::error::Error for DecodeError {}

/// Encode one message as the single line that crosses the socket.
///
/// The line carries no trailing newline: the transport adds exactly one, which
/// keeps "one message is one line" a property of one function instead of a
/// convention two layers have to remember.
///
/// # Panics
///
/// Panics if a hand-built message cannot be a message: a request whose `params`
/// is not an object, a success whose `value` is neither an object nor `null`, or
/// an event whose payload is not an object.  Decoding always produces messages
/// that satisfy these rules, so the panic is only reachable from a caller that
/// assembled a [`Message`] by hand and got it wrong; refusing to put it on the
/// wire is better than sending a line the peer must reject.
#[must_use]
pub fn encode(message: &Message) -> String {
    let mut line = String::with_capacity(96);
    match message {
        Message::Hello {
            protocol,
            name,
            version,
            token,
        } => {
            line.push_str("{\"hello\":{\"protocol\":");
            line.push_str(&protocol.to_string());
            line.push_str(",\"name\":");
            line.push_str(&quoted(name));
            line.push_str(",\"version\":");
            line.push_str(&quoted(version));
            line.push_str(",\"token\":");
            line.push_str(&quoted(token));
            line.push_str("}}");
        }
        Message::HelloAck { protocol, engine } => {
            line.push_str("{\"hello-ack\":{\"protocol\":");
            line.push_str(&protocol.to_string());
            if let Some(engine) = engine {
                line.push_str(",\"engine\":");
                line.push_str(&quoted(engine));
            }
            line.push_str("}}");
        }
        Message::Request { id, method, params } => {
            assert!(
                params.is_object(),
                "a request's params must be a JSON object: the protocol always carries params, and an empty object is how a method without parameters says so"
            );
            line.push_str("{\"id\":");
            line.push_str(&id.to_string());
            line.push_str(",\"method\":");
            line.push_str(&quoted(method.as_str()));
            line.push_str(",\"params\":");
            line.push_str(&params.to_string());
            line.push('}');
        }
        Message::Response { id, result } => {
            line.push_str("{\"id\":");
            line.push_str(&id.to_string());
            match result {
                Ok(value) => {
                    assert!(
                        value.is_object() || value.is_null(),
                        "a successful answer's value is an object or null: a bare scalar would need a second answer shape"
                    );
                    line.push_str(",\"ok\":true,\"value\":");
                    line.push_str(&value.to_string());
                }
                Err(error) => {
                    line.push_str(",\"ok\":false,\"error\":{\"kind\":");
                    line.push_str(&quoted(error.kind.as_str()));
                    line.push_str(",\"message\":");
                    line.push_str(&quoted(&error.message));
                    if let Some(reason) = &error.reason {
                        line.push_str(",\"reason\":");
                        line.push_str(&quoted(reason));
                    }
                    line.push('}');
                }
            }
            line.push('}');
        }
        Message::Event { name, payload } => {
            let Some(fields) = payload.as_object() else {
                panic!(
                    "an event's payload must be a JSON object: an event's fields sit at the top level of the line"
                );
            };
            line.push_str("{\"event\":");
            line.push_str(&quoted(name.as_str()));
            for (key, value) in fields {
                line.push(',');
                line.push_str(&quoted(key));
                line.push(':');
                line.push_str(&value.to_string());
            }
            line.push('}');
        }
    }
    line
}

/// Decode one line, without its newline, into a message.
///
/// The length is checked before the line is parsed, so a peer cannot buy an
/// allocation with a line this side has already decided not to read.  Everything
/// the schema's envelopes require is required here, and everything it ignores is
/// ignored here: the point of a decoder beside a schema is that both processes
/// get the same answer without either of them shipping a validator.
pub fn decode_line(line: &str) -> Result<Message, DecodeError> {
    if line.len() > MAX_LINE_BYTES {
        return Err(DecodeError::TooLarge { len: line.len() });
    }
    let value: Value = serde_json::from_str(line).map_err(|error| DecodeError::NotJson {
        reason: error.to_string(),
    })?;
    let Value::Object(object) = value else {
        return Err(DecodeError::malformed(
            "a message is a JSON object, and this line is not one",
        ));
    };

    if object.contains_key("hello") {
        only_envelope(&object, "hello", &["hello"])?;
        let hello = object
            .get("hello")
            .and_then(Value::as_object)
            .ok_or_else(|| DecodeError::malformed("\"hello\" must be an object"))?;
        return Ok(Message::Hello {
            protocol: protocol(hello.get("protocol"))?,
            name: text(hello.get("name"), "hello.name")?,
            version: text(hello.get("version"), "hello.version")?,
            token: token(hello.get("token"))?,
        });
    }

    if object.contains_key("hello-ack") {
        only_envelope(&object, "hello-ack", &["hello-ack"])?;
        let ack = object
            .get("hello-ack")
            .and_then(Value::as_object)
            .ok_or_else(|| DecodeError::malformed("\"hello-ack\" must be an object"))?;
        let engine = match ack.get("engine") {
            Some(value) => Some(text(Some(value), "hello-ack.engine")?),
            None => None,
        };
        return Ok(Message::HelloAck {
            protocol: protocol(ack.get("protocol"))?,
            engine,
        });
    }

    if object.contains_key("event") {
        only_envelope(&object, "event", &["event"])?;
        let name = text(object.get("event"), "event")?;
        let event = match EventName::from_name(&name) {
            Some(event) => event,
            None => {
                return Err(DecodeError::malformed(format!(
                    "the event {name:?} is not one this version knows, and an unknown event name is a malformed message"
                )));
            }
        };
        let mut payload = object;
        payload.remove("event");
        return Ok(Message::Event {
            name: event,
            payload: Value::Object(payload),
        });
    }

    let Some(id) = object.get("id") else {
        return Err(DecodeError::malformed(
            "the line is not one of the protocol's envelopes: it carries none of \"hello\", \"hello-ack\", \"event\" or \"id\"",
        ));
    };
    let id = request_id(id)?;
    match (object.contains_key("method"), object.contains_key("ok")) {
        (true, true) => Err(DecodeError::malformed(
            "the line carries both \"method\" and \"ok\", so it is neither a request nor an answer",
        )),
        (true, false) => {
            only_envelope(&object, "request", &["id", "method"])?;
            let name = text(object.get("method"), "method")?;
            let method = match Method::from_name(&name) {
                Some(method) => method,
                None => return Err(DecodeError::UnknownMethod { name }),
            };
            let params = match object.get("params") {
                Some(params) if params.is_object() => params.clone(),
                Some(_) => {
                    return Err(DecodeError::malformed(
                        "\"params\" is an object, because a request always says what it was given",
                    ));
                }
                None => {
                    return Err(DecodeError::malformed(
                        "a request always carries \"params\", an empty object when the method takes none",
                    ));
                }
            };
            Ok(Message::Request { id, method, params })
        }
        (false, true) => {
            only_envelope(&object, "response", &["id", "ok"])?;
            let result = match object.get("ok") {
                Some(Value::Bool(true)) => {
                    let value = object.get("value").ok_or_else(|| {
                        DecodeError::malformed(
                            "a successful answer carries \"value\", null when there is nothing to say",
                        )
                    })?;
                    if !(value.is_object() || value.is_null()) {
                        return Err(DecodeError::malformed(
                            "\"value\" is an object or null, and this one is neither",
                        ));
                    }
                    Ok(value.clone())
                }
                Some(Value::Bool(false)) => Err(error_body(object.get("error"))?),
                Some(_) => {
                    return Err(DecodeError::malformed(
                        "\"ok\" is literally true or false, and this line says something else",
                    ));
                }
                None => {
                    return Err(DecodeError::malformed("an answer carries \"ok\""));
                }
            };
            Ok(Message::Response { id, result })
        }
        (false, false) => Err(DecodeError::malformed(
            "a line with an \"id\" carries either \"method\" (a request) or \"ok\" (an answer), and this one carries neither",
        )),
    }
}

/// The id a line can still be answered to, if it names one.
///
/// A receiver that cannot read a line is not always unable to *answer* it: a peer
/// that sent a well-framed request with one broken field still has an id in
/// flight, and telling it `malformed` is far better than silence, which it would
/// have to read as a timeout.  This is the lookup that decides which of the two
/// honest reactions a receiver owes the peer, and it is deliberately separate
/// from [`decode_line`] because it is about the reply channel, not about the
/// message.  A line that is not JSON, or has no usable id, returns [`None`] and
/// the connection has to close.
#[must_use]
pub fn candidate_id(line: &str) -> Option<u64> {
    let value: Value = serde_json::from_str(line).ok()?;
    value.as_object()?.get("id")?.as_u64().filter(|id| *id >= 1)
}

/// Refuse a line that carries envelope keys belonging to another envelope.
fn only_envelope(
    object: &Map<String, Value>,
    envelope: &str,
    owned: &[&str],
) -> Result<(), DecodeError> {
    for key in ENVELOPE_KEYS {
        if !owned.contains(&key) && object.contains_key(key) {
            return Err(DecodeError::malformed(format!(
                "the line is a {envelope} and also carries {key:?}, which belongs to another envelope"
            )));
        }
    }
    Ok(())
}

/// A protocol version, checked against the one this tree speaks.
fn protocol(value: Option<&Value>) -> Result<u32, DecodeError> {
    let Some(value) = value else {
        return Err(DecodeError::malformed("the handshake has no \"protocol\""));
    };
    let Some(number) = value.as_u64() else {
        return Err(DecodeError::malformed(
            "\"protocol\" is an integer, and this line says something else",
        ));
    };
    let Ok(got) = u32::try_from(number) else {
        return Err(DecodeError::malformed(format!(
            "\"protocol\" {number} is not a version number this side can read"
        )));
    };
    if got != PROTOCOL_VERSION {
        return Err(DecodeError::UnsupportedVersion {
            got,
            expected: PROTOCOL_VERSION,
        });
    }
    Ok(got)
}

/// A required non-empty string field.
fn text(value: Option<&Value>, field: &str) -> Result<String, DecodeError> {
    match value.and_then(Value::as_str) {
        Some(text) if !text.is_empty() => Ok(text.to_owned()),
        Some(_) => Err(DecodeError::malformed(format!(
            "{field:?} must not be empty, because an empty one says nothing"
        ))),
        None => Err(DecodeError::malformed(format!(
            "{field:?} is missing or is not a string"
        ))),
    }
}

/// The handshake token, exactly as the schema pins it.
///
/// The schema's `handshakeToken` is 32 random bytes written as 64 lowercase hex
/// characters, so that is what a hello carries: a token of another length or
/// another alphabet is refused here, at the decode, rather than at the
/// comparison, because a codec that accepted it would be reading a message the
/// contract does not describe.
fn token(value: Option<&Value>) -> Result<String, DecodeError> {
    let token = text(value, "hello.token")?;
    let lowercase_hex = token
        .bytes()
        .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte));
    if token.len() != TOKEN_CHARS || !lowercase_hex {
        return Err(DecodeError::malformed(format!(
            "the handshake token is {} characters, and the protocol's is {TOKEN_CHARS} lowercase hex characters",
            token.len()
        )));
    }
    Ok(token)
}

/// A request id: an integer of at least 1.
fn request_id(value: &Value) -> Result<u64, DecodeError> {
    match value.as_u64() {
        Some(id) if id >= 1 => Ok(id),
        _ => Err(DecodeError::malformed(
            "an \"id\" is an integer of at least 1, because 0 is not a request a peer can tell from an absent one",
        )),
    }
}

/// The error body of a failed answer.
fn error_body(value: Option<&Value>) -> Result<ErrorBody, DecodeError> {
    let object = value
        .and_then(Value::as_object)
        .ok_or_else(|| DecodeError::malformed("a failed answer carries an \"error\" object"))?;
    let name = text(object.get("kind"), "error.kind")?;
    let kind = ErrorKind::from_name(&name).ok_or_else(|| {
        DecodeError::malformed(format!(
            "the error kind {name:?} is not in the protocol's vocabulary"
        ))
    })?;
    let message = text(object.get("message"), "error.message")?;
    let reason = match object.get("reason") {
        Some(Value::String(reason)) => Some(reason.clone()),
        Some(_) => {
            return Err(DecodeError::malformed(
                "\"error.reason\" is a string when it is there",
            ));
        }
        None => None,
    };
    Ok(match reason {
        Some(reason) => ErrorBody::new(kind, message).with_reason(reason),
        None => ErrorBody::new(kind, message),
    })
}

/// `text` as a JSON string literal, quotes included.
fn quoted(text: &str) -> String {
    serde_json::to_string(text).expect("a Rust string always serialises as JSON")
}
