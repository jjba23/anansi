// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The chrome as one value: rows of text and spans that a backend draws
//! (README.org, Section 3.4; task M0-08).
//!
//! Section 3.4 is the whole design of this crate in two sentences: *"Chrome is not a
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
//! [`chord`] is the fourth thing and it is deliberately tiny: the `C-x C-c` sequence of
//! M0-08, recognised as a *pure* function over a two-state machine.  It produces a
//! [`ChromeCommand`] and nothing else -- it does not quit, does not call a core, and does
//! not know what a command is.  [`window`] is the fifth: the one top-level window, a page
//! area that composites the frame the core laid out, and the bar at its bottom.  It
//! answers [`ChromeCommand::Quit`] by closing itself and telling its host, which is the
//! end of the session from the window's side.  [`page`] is what the page area reads: the
//! engine's frames, written by the host into one file per view, which the window imports
//! into cairo surfaces and draws into the panes (ADR-044).  [`page_input`] is what the
//! page area writes: the pointer, wheel, keys and text the window saw, each addressed to
//! one view, which the host forwards to that view's engine (ADR-045).  Its toolkit half
//! is `input`: GTK's event controllers, the helpers that turn one of its events into a
//! [`PageInput`], and the one `Outbox` they write through.
//!
//! # What this milestone does not model, on purpose
//!
//! Section 3.4 names the whole chrome tree: rows of text and spans, mode lines, the echo
//! area, *the prompt list, hint badges, and the tab strip in any of its four layouts,
//! including group headers, tree indentation and collapse triangles*.  M0-08 is the mode
//! line, the echo line and `C-x C-c`, and this crate models exactly that.  The rest is
//! absent rather than sketched, because a shape guessed now would be a shape the task
//! that owns it has to break:
//!
//! - the prompt list (rows, completion, attributes) is M2-01;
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
//! *No browser policy.*  README.org, Section 5.1 says the chrome modules "must never draw
//! page content, or decide which tab is current".  There is no buffer, tab, mode,
//! command, history, prompt or engine type here, no engine call, no Guile, no HTML, CSS
//! or pixel handling, no network, and no file I/O.  The one thing that could look like
//! policy -- the `C-x C-c` recogniser -- returns a value and stops.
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
//! use navigisto_chrome::{Chrome, ChromeState, HeadlessChrome};
//! use navigisto_view::LoadState;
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
pub mod chord;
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

pub use backend::{ChromeBackend, ChromeError};
pub use capabilities::{ChromeCapabilities, ChromeCapability};
pub use chord::{ChordRecogniser, ChromeCommand, KeyChord};
pub use headless::HeadlessChrome;
pub use native::NativeChrome;
pub use page::{PageFrame, PageSurface};
pub use page_input::{PageEvent, PageInput};
pub use repaint::{BoxedChrome, Chrome};
pub use state::{ChromeState, Echo, EchoKind, ModeLine, Span, SpanRole};
pub use window::{ChromeWindow, Pane, WindowState, run_window_process};

/// The name this crate answers to, in a report and in a sentence.
///
/// It is the package name spelled the way a log line and a JSON field would want it:
/// lowercase, hyphenated, and the same token the workspace's member list uses.
pub const NAME: &str = "navigisto-chrome";
