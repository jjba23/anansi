// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The chrome as one value: rows of text and spans that a backend draws
//! (README.md, the chrome state; task M0-08).
//!
//! The chrome state is the whole design of this crate in two sentences: *"Chrome is not a
//! toolkit.  It is a declarative tree from the core [...].  A `ChromeBackend` draws
//! it."*  Invariant 10 adds the reason it is a tree and not a list of draw calls: the
//! chrome state is a *diff*, so "did anything change?" is a comparison of two values and
//! never a guess about what a toolkit did.  This crate is the value, the contract that
//! draws it, and the proof that a repaint happens only when the value changes.
//!
//! # Three ideas, in this order
//!
//! 1. [`ChromeState`] is the state: a mode line ([`ModeLine`], a row of [`Span`]s) and an
//!    echo area ([`Echo`], a line of spans that may be empty, plus an [`EchoKind`] that
//!    says whether the text is a message or an error).  It is a plain value: no pointer,
//!    no closure, no toolkit type, and a total [`PartialEq`], so two of them compare equal
//!    exactly when they would draw the same picture.
//! 2. [`ChromeBackend`] is the contract: `render` is given the state, `present` hands it
//!    to the display, `capabilities` says what the backend can do and `name` says which
//!    one it is.  [`native`] draws it with GTK 4 and [`headless`] records it, which is how
//!    tests run with no display.
//! 3. [`Chrome`] is the writer: [`update`](Chrome::update) keeps the last state it
//!    rendered and calls the backend only when the new one differs.
//!    [`render_count`](Chrome::render_count) makes that property observable, which is what
//!    M0-08's "done when" asks for.
//!
//! [`window`] is the fourth thing: the one top-level window, a page area that composites
//! the frame the core laid out, and the bar at its bottom.  It has no keyboard grammar of
//! its own once a page is focused: every key reaches the host, whose compiled keymap
//! routes it, and `C-x C-c` is the core's `quit` like every other binding (ADR-048).
//! The one exception is an empty window, where there is no view to address and `C-x C-c`
//! closes it locally so a session with no page can still end.  [`page`] is what the page area
//! reads: the
//! engine's frames, written by the host into one file per view, which the window imports
//! into cairo surfaces and draws into the panes (ADR-044).  [`page_input`] is what the
//! page area writes: the pointer, wheel, keys and text the window saw, each addressed to
//! one view, which the host forwards to that view's engine (ADR-045).  Its toolkit half
//! is `input`: GTK's event controllers, the helpers that turn one of its events into a
//! [`PageInput`], and the one `Outbox` they write through.
//!
//! # What this milestone does not model, on purpose
//!
//! The chrome state names the whole chrome tree: rows of text and spans, mode lines, the echo
//! area, *the prompt list, hint badges, and the tab strip in any of its four layouts,
//! including group headers, tree indentation and collapse triangles*.  This crate models
//! the mode line, the echo line, the prompt list and the page area; keys are the host's
//! compiled map, not a chrome grammar (ADR-048).  The rest is absent rather than
//! sketched, because a shape guessed now would be a shape the task that owns it has to
//! break:
//!
//! - hint badges (labels over element rectangles) are M2-05;
//! - the tab strip, its four layouts, group headers and collapse triangles are M1-09
//!   (tabs v0) and M2-09 (vertical and tree tabs).
//!
//! When one of those lands it adds a field to [`ChromeState`] and a match arm to each
//! backend's `render`, and the repaint rule of idea 3 keeps working unchanged, because it
//! compares the whole value.
//!
//! # What is never in this crate
//!
//! *No browser policy.*  README.md, the modules say the chrome modules "must never draw
//! page content, or decide which tab is current".  There is no buffer, tab, mode,
//! command, history, prompt or engine type here, no engine call, no Guile, no HTML, CSS
//! or pixel handling, no network, and no file I/O.  Even a key is translated, not
//! interpreted: the host decides whether it is a command or the page's.
//!
//! *No OS conditional, no `unsafe`.*  Portability is structural (invariant 12) and
//! `chrome-*` is not on the portability lint's allow-list, so this crate must not contain
//! a `cfg` that selects an operating system.  The one platform-facing part is [`native`],
//! which is GTK 4 and nothing else: it is one module, it is documented as the
//! platform-facing one, and it selects no OS because GTK is what it is on every tier that
//! has a display.
//!
//! *No Lisp in the frame loop* (invariant 2).  `render` takes a value and returns
//! nothing a caller has to answer; `present` takes nothing; no method in this crate
//! accepts a callback, a handler or a policy object.  A host that wanted Scheme on the
//! repaint path would have to add a method to [`ChromeBackend`], which every backend and
//! every test would see.
//!
//! # Example: the milestone's property, in one test's worth of code
//!
//! ```
//! use anansi_chrome::{Chrome, ChromeState, HeadlessChrome};
//! use anansi_view::LoadState;
//!
//! let mut chrome = Chrome::new(HeadlessChrome::new());
//! let state = ChromeState::mode_line("https://example.org/", "Example Domain", LoadState::Finished);
//!
//! // The first update draws.
//! assert!(chrome.update(state.clone()).expect("the headless backend never fails"));
//! assert_eq!(chrome.render_count(), 1);
//!
//! // The same state again draws nothing, because nothing changed.
//! assert!(!chrome.update(state).expect("the headless backend never fails"));
//! assert_eq!(chrome.render_count(), 1);
//!
//! // A changed title changes the state, so the backend is called again.
//! let renamed = ChromeState::mode_line("https://example.org/", "Example", LoadState::Finished);
//! assert!(chrome.update(renamed).expect("the headless backend never fails"));
//! assert_eq!(chrome.render_count(), 2);
//! ```

#![deny(missing_docs)]
#![forbid(unsafe_code)]

pub mod backend;
pub mod capabilities;
pub mod claims;
pub mod display;
mod engine_host;
pub mod engine_wire;
pub mod headless;
mod inbox;
mod input;
pub mod native;
pub mod page;
pub mod page_input;
pub mod repaint;
pub mod state;
mod state_pipe;
mod textures;
pub mod window;
pub mod window_engine;

pub use backend::{ChromeBackend, ChromeError};
pub use capabilities::{ChromeCapabilities, ChromeCapability};
pub use claims::KeyClaims;
pub use display::{DisplayInfo, Monitor};
pub use headless::HeadlessChrome;
pub use native::NativeChrome;
pub use page::{PageFrame, PageSurface};
pub use page_input::{PageEvent, PageInput};
pub use repaint::{BoxedChrome, Chrome};
pub use state::{
    ChromeLayout, ChromeState, Echo, EchoKind, Faces, Interface, ModeLine, NavButtonPlacement,
    Prompt, PromptAnchor, PromptRow, PromptStyle, Span, SpanRole, StripPosition, TabKind,
    TabLifecycle, TabRow, TabStrip, Theme, WhichKey, WhichKeyRow,
};
pub use window::{
    ChromeWindow, Pane, TabAction, TabPlacement, WINDOW_STATE_VERSION, WindowInput, WindowState,
    run_window_process,
};
pub use window_engine::{HOSTED_ENGINE_NAME, HostedEngine, WindowEngine};

/// The name this crate answers to, in a report and in a sentence.
///
/// It is the package name spelled the way a log line and a JSON field would want it:
/// lowercase, hyphenated, and the same token the workspace's member list uses.
pub const NAME: &str = "anansi-chrome";
