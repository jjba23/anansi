// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The browser window: the frame the core laid out, the chrome, and nothing else
//! (README.md, the display backends-3.4; ADR-043).
//!
//! Until this module existed the chrome backend could build a window, but no process
//! ever did: `maak demo` printed a mode line and `maak browse` ended when the page
//! settled, because there was nothing on screen for a user to be at.  This module is
//! that window, and it is deliberately the *smallest* thing that can be called one:
//!
//! - a page area, which composites the engine's frame of each view into the rectangle
//!   the core placed it at (`view.show`) and marks the one that has the keyboard
//!   (`view.focus`);
//! - the horizontal tab strip above the page, drawn from the core's `tab.strip`
//!   state (the window assembly is [`NativeChrome::page_window`]);
//! - the chrome bar ([`NativeChrome::bar`]) below the page, which draws the mode
//!   line and the echo area from the same [`ChromeState`] the crate already had.
//!
//! # A process, and why it has to be one
//!
//! GTK 4 and the CEF engine cannot share a process here, and the reason is a single
//! thread of ownership that starts with GLib.  GTK's frame clock requires the *default*
//! GLib main context to be iterated (GTK's own threading documentation says so), and the
//! `gtk4` crate's `gtk::init` does more than that: it calls `g_main_context_acquire` on
//! the default context and leaks the acquisition, and it records the *calling thread* as
//! the process's GTK main thread.  Chromium's Linux message pump is GLib-based as well,
//! and it runs on the thread CEF was initialised on (ADR-042) -- the one thread the
//! engine may be called from.  Two toolkits that each need the default context's one
//! owner on the main thread cannot both have it, and no amount of locking changes that:
//! whichever one is not the owner dispatches the other's sources, and CEF's thread checks
//! are the first thing to notice.
//!
//! So the window gets a process of its own.  Each process then has exactly one main
//! thread and one owner of the default context: the host's is CEF's, and the window's is
//! GTK's.  It also puts the toolkit at arm's length in the way the rest of the tree
//! already is -- the core has its process, the host has its own, and a GTK crash cannot
//! take the engine down with it.
//!
//! # The whole interface is a line of JSON
//!
//! The host starts `anansi-window` (a binary beside it) with a pipe in each direction
//! and writes one [`WindowState`] per line to its stdin.  The window writes three kinds
//! of line back:
//!
//! - `ready`, once, after it is on screen.  The host does not accept a session until
//!   this line arrives, so a machine with no display fails with GTK's sentence before
//!   anybody is told to connect (the platform model and tiers).
//! - `closed`, once, when the user closes the window.  That is the clean end from the
//!   user's side: the host ends the session, the socket closes, and the core stops
//!   through its own `closed` path.  A host that goes away first ends the loop without
//!   writing `closed`, because there is no host left to read it.
//! - `input <json>`, one per page event, prefixed so the words stay words: the view and
//!   the event, for the host to hand to that view's engine.  The page's input path has
//!   its own section below.
//!
//! The state crosses as itself rather than as a draw list: the same [`ChromeState`] the
//! bar draws, and the frame's panes as rectangles.  A window cannot draw a mode line from
//! one moment beside panes from another, because one line carries both.
//!
//! The window keeps at most one state waiting.  Its reader thread replaces the pending
//! state instead of queueing it, so a GTK loop that stops leaves one state, not a
//! backlog (ADR-047); the line that ends the input follows the last state, so the window
//! still has the last picture it was sent before it ends.
//!
//! # What is on the page area
//!
//! The engine's frame of each view, under the frame's rectangles and focus.  The pixels
//! are the engine's (invariant 1: this window never parses HTML and never draws a page
//! itself); the `textures` module imports a frame the state names and draws it into that
//! view's pane, scaled (ADR-044).  A pane with no frame yet is the dark rectangle an
//! empty page is, and the focus ring is drawn over the page because it is the one thing
//! the frame says that the page cannot.
//!
//! # The page's input
//!
//! The page area is also where the page is *used*.  The `input` module's controllers see
//! a motion, a click, a wheel notch, a key and the text a key commits, and each becomes
//! one [`PageInput`] line addressed to the view under the pointer or the view the core
//! focused, written through the one `Outbox` that module owns (ADR-045).  The window does
//! not interpret any of it: no keymap, no mode, no command (invariant 3, ADR-048).
//! Coordinates are the frame's own points -- the page area draws the frame without a
//! scale, so subtracting [`Placement`]'s origin is the whole translation between the two
//! spaces -- which is what makes a click land on the element the user sees under the
//! pointer in a window of any size.
//!
//! # No browser policy
//!
//! There is no buffer, tab, mode or command type here, no engine call, no Guile, no
//! socket and no path.  The window draws the state it is handed and reports that it was
//! closed; which view is focused and what the mode line says are decided before a state
//! reaches it.

use std::cell::{Cell, RefCell};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, ExitCode, Stdio};
use std::rc::Rc;
use std::sync::mpsc::{self, RecvTimeoutError, SyncSender};
use std::sync::{Arc, PoisonError};
use std::time::Duration;

use gtk::prelude::*;
use gtk4 as gtk;
use serde::{Deserialize, Serialize};

use anansi_view::{Cursor, FrameSerial, Rect, Size, ViewId};

use crate::backend::ChromeError;
use crate::claims::KeyClaims;
use crate::display::{self, DisplayInfo};
use crate::engine_host::{EngineHost, EngineQueue};
use crate::engine_wire::ENGINE_PREFIX;
use crate::inbox::{Inbox, Message};
use crate::input::{
    BACK_LINE, DISPLAY_PREFIX, FORWARD_LINE, INPUT_PREFIX, NEW_TAB_LINE, Outbox,
    PROMPT_HOVER_PREFIX, PROMPT_PREFIX, Pointer, SIZE_PREFIX, Surface, TAB_PREFIX,
    connect_controllers, refresh_cursor,
};
use crate::native::{NativeChrome, NavChoice, PromptChoice, TabChoice, WHICH_KEY_INSET};
use crate::page::{PageFrame, PageSurface};
use crate::page_input::PageInput;
use crate::repaint::Chrome;
use crate::state::ChromeState;
use crate::state_pipe::StatePipe;
use crate::textures::{Textures, draw_page, stroke_panes};
use crate::window_engine::{
    EngineWire, HOSTED_ENGINE_NAME, HostedEngine, SharedStdin, WindowEngine,
};

/// The window's title: the chrome's own, never the page's.
///
/// A page title in the window's decoration would be the chrome deciding which page the
/// window is *about*, and the mode line already says what the page reported -- in the
/// core's words, not the window manager's.
pub const WINDOW_TITLE: &str = "anansi";

/// The window program: a binary beside the host (`target/debug/anansi-window`).
const WINDOW_PROGRAM: &str = "anansi-window";

/// One thing the window process saw and the host routes.
///
/// Most of these are page input, addressed to a view.  A prompt row is not: the
/// prompt is drawn in the chrome, the row widgets did the hit test, and the core
/// owns the row's action.  Keeping the two kinds one value is what lets one reader
/// preserve the order in which the person typed and clicked.
#[derive(Clone, Debug, PartialEq)]
pub enum WindowInput {
    /// The page area saw this event, for one view.
    Page(PageInput),
    /// The person clicked the prompt row with this id.
    PromptRow(String),
    /// The pointer entered the prompt row with this id.
    PromptHover(String),
    /// The person clicked the chrome outside every prompt row, so the prompt closes.
    PromptOutside,
    /// The window reported its display: the monitors, and the scale its surface draws
    /// at.  The host uses the scale to attach and present pages at the resolution the
    /// window really has (M7-04).
    Display(DisplayInfo),
    /// The page area's logical size in points, whenever it changed.
    Resized {
        /// The page area's width in logical points.
        width: u32,
        /// The page area's height in logical points.
        height: u32,
    },
    /// The person acted on a tab-strip row: activate, close, collapse or move it.
    TabClick {
        /// The core's tab or group id, the same id the tab strip row carried.
        id: u64,
        /// What the gesture asked for.
        action: TabAction,
        /// The destination row for a move; `None` is the top-level end.
        target: Option<u64>,
        /// Where a move places the branch relative to the target.
        placement: Option<TabPlacement>,
    },
    /// The person clicked the + button at the end of the tab strip.
    NewTab,
    /// The person clicked the clickable back history button.
    Back,
    /// The person clicked the clickable forward history button.
    Forward,
}

/// What a tab-strip click asked for, as the window's line spells it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum TabAction {
    /// A primary click: make the tab active, or toggle a group's collapse.
    Activate,
    /// A middle click or close mark: close the row's whole branch.
    Close,
    /// Click the collapse marker: toggle the row's collapsed state.
    Collapse,
    /// Drag the branch onto a target row with a placement.
    Move,
}

/// Where a dragged tab branch lands relative to the target row.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TabPlacement {
    /// Make the branch the target's previous sibling.
    Before,
    /// Make the branch the target's next sibling.
    After,
    /// Make the branch a child of the target, for example inside a group.
    Into,
}

impl TabPlacement {
    /// The placement as the wire and the core spell it.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Before => "before",
            Self::After => "after",
            Self::Into => "into",
        }
    }
}

/// One tab-strip gesture as it crosses the window's output pipe.
#[derive(Debug, Deserialize, Serialize)]
struct TabLine {
    tab: u64,
    action: TabAction,
    #[serde(default)]
    target: Option<u64>,
    #[serde(default)]
    placement: Option<TabPlacement>,
}

/// The page area's size as it crosses the window's output pipe.
#[derive(Debug, Deserialize, Serialize)]
struct SizeLine {
    width: u32,
    height: u32,
}

/// The argument that names the engine the window is asked to host (ADR-080).
///
/// It travels as an argument and not as an environment variable because it is one fact
/// for the whole session, decided by the host that starts the window, and a window that
/// read the environment would be a second place that decided which engine the session
/// runs.
const ENGINE_ARGUMENT: &str = "--engine";

/// The argument that names the directory the host's page surfaces live in.
///
/// It travels as an argument and not in every state line: it is one fact for the whole
/// session, and a path repeated at 30 frames a second would be the largest thing on the
/// wire (ADR-044).  A window started without it -- `ANANSI_WINDOW=1 maak demo`, whose
/// engine paints nothing -- draws the frame and no page.
const PAGE_ARGUMENT: &str = "--page";

/// How large the page area is, in logical points.
///
/// It is the frame's default size (`core/anansi/frame.scm`: 1280 by 800), and it is the
/// size the page area asks for, so the window opens at the frame's size and a window
/// manager that hands out less clips the frame rather than inventing a layout the core
/// never made.  The window itself is resizable (see `NativeChrome::page_window`): a
/// window that refused to be resized would be a fixed-size window, and a scrolling
/// tiling compositor floats those instead of tiling them, which is the one thing a
/// browser window must not ask for.  Extra room in a bigger window is
/// [`Placement`]'s: the frame is drawn one point per point and centred in it.
const PAGE_WIDTH: i32 = 1280;

/// The page area's height, in logical points: the frame's default height.
const PAGE_HEIGHT: i32 = 800;

/// Where the core's frame sits in the page area.
///
/// The frame is the core's -- 1280 by 800 logical points, laid out by `(anansi frame)' --
/// and the page area draws it one point per point, never scaled: the pixels are the
/// engine's (invariant 1), and a host that stretched them would be the one place that
/// decided how large a page's text is.  What the window decides is only where the frame's
/// origin lands in the space it was given: centred when the window has room around it
/// (a tiled window is usually taller or wider than the frame), and at the top left when it
/// has less, in which case cairo clips the panes outside the area.
///
/// The same value is how a toolkit point becomes a frame point again, which is what keeps
/// a click on the pixel the person saw under the pointer in a window of any size: the
/// controllers hit-test in frame coordinates (ADR-045), and [`Placement::to_frame`] is the
/// one subtraction between the two spaces.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Placement {
    /// The frame's origin, in the page area's points.
    x: i32,
    y: i32,
}

impl Placement {
    /// The placement of the frame in a page area of `width` by `height` points.
    ///
    /// An area smaller than the frame places the frame at `(0, 0)` and lets the drawing
    /// clip it; an area larger than the frame centres it, so the room a compositor gave
    /// the window is shared on both sides instead of being a margin at the bottom right.
    pub(crate) fn new(width: i32, height: i32) -> Self {
        Self {
            x: (width - PAGE_WIDTH).max(0) / 2,
            y: (height - PAGE_HEIGHT).max(0) / 2,
        }
    }

    /// The frame's origin, in the page area's points.
    pub(crate) fn origin(&self) -> (f64, f64) {
        (f64::from(self.x), f64::from(self.y))
    }

    /// The frame point that `(x, y)` -- a point in the page area's points -- is over.
    pub(crate) fn point_in_frame(self, x: f64, y: f64) -> (f64, f64) {
        (x - f64::from(self.x), y - f64::from(self.y))
    }
}

/// The margins that put the which-key panel at `pane`'s bottom-left.
///
/// The panel is an overlay child of the page area, anchored to the area's start
/// and end; the frame is centred by [`Placement`], so a margin measured from
/// the area's corner is not the page's corner.  The left margin is the pane's
/// left in area points plus the panel's inset, and the bottom margin is the
/// room between the pane's bottom and the area's bottom plus the same inset.  A
/// pane clipped by a smaller area gives a non-negative margin, so the panel
/// stays at the edge that is still visible.
fn which_key_margins(width: i32, height: i32, pane: Rect) -> (i32, i32) {
    let (x, y) = Placement::new(width, height).origin();
    let left = x as i32 + pane.x + WHICH_KEY_INSET;
    let bottom = height - (y as i32 + pane.y + pane.height() as i32) + WHICH_KEY_INSET;
    (left.max(0), bottom.max(0))
}

/// Whether a new state must repaint the page area: the panes it draws differ from the
/// ones the area last painted -- a view moved, changed focus, or arrived with a frame.
///
/// A state that only changed the chrome does not repaint the page: the chrome widgets
/// redraw themselves, and re-checking and repainting every pane's pixels because a mode
/// line or an echo changed would be a frame the engine's work did not need.  Extracted
/// so the rule can be asserted without a display.
fn page_needs_redraw(previous: &[Pane], next: &[Pane]) -> bool {
    previous != next
}

/// How often a window that hosts an engine looks for a call and a state, in milliseconds.
///
/// Every call the host makes into the engine the window hosts waits for this loop to pick
/// it up (ADR-080), and a call is what a keypress turns into, so this is shorter than
/// [`POLL`]: four milliseconds is under a frame at sixty hertz and costs a timer wake on a
/// process that is drawing a page anyway.
const ENGINE_POLL: Duration = Duration::from_millis(4);

/// How often the window looks for a new state, in milliseconds.
///
/// It polls a channel, it is not a frame budget: an unchanged state costs one comparison,
/// so the cost is a comparison at 60 Hz, and the window's own painting still happens on
/// GTK's frame clock.
const POLL: Duration = Duration::from_millis(16);

/// How long [`ChromeWindow::open`] waits for the window program to say it is on screen.
///
/// GTK either initialises and builds one window in milliseconds or fails with a sentence;
/// a program that has not answered in this long is not going to, and a host that waited
/// forever would be a browser that never said why there is no window.
const OPEN_DEADLINE: Duration = Duration::from_secs(5);

/// The version of the state line this host writes and this window reads.
///
/// The state line is the port contract a chrome backend written for another
/// platform implements (M8-03, `docs/port-contract.md`): the chrome state plus
/// the frame's panes, one JSON object per line.  A receiver refuses a version it
/// does not speak by name rather than guessing at a shape, and unknown fields are
/// ignored so an additive change within this version does not need a bump.
pub const WINDOW_STATE_VERSION: u32 = 1;

/// What the window program writes when it is on screen.
const READY: &str = "ready";

/// What the window program writes when the user closed it.
const CLOSED: &str = "closed";

/// One pane of the frame, as the window draws it: which view it shows, where the core put
/// it, whether it has the keyboard, and which of the engine's frames it is showing.
///
/// The rectangle is in the frame's own logical points, the same space `view.show` carries
/// and the same space the page area is sized in, so drawing it is a copy and not a
/// conversion.  The view id is how the window finds that view's page surface, and the
/// frame is `None` until the engine has painted one: a pane before its first paint is an
/// empty page, not a pane with no view.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pane {
    view: ViewId,
    rect: Rect,
    focused: bool,
    buffer: Option<String>,
    frame: Option<PageFrame>,
    cursor: Option<Cursor>,
}

impl Pane {
    /// The pane showing `view` at `rect`, focused or not, with no frame yet.
    #[must_use]
    pub fn new(view: ViewId, rect: Rect, focused: bool) -> Self {
        Self {
            view,
            rect,
            focused,
            buffer: None,
            frame: None,
            cursor: None,
        }
    }

    /// The pane with `cursor` as the pointer shape its page asked for.
    ///
    /// `None` is a pane whose engine has not named a shape yet, which the window
    /// draws as its default arrow.
    #[must_use]
    pub const fn with_cursor(mut self, cursor: Option<Cursor>) -> Self {
        self.cursor = cursor;
        self
    }

    /// The pointer shape this pane's page asked for, or `None` before the engine
    /// named one.
    #[must_use]
    pub const fn cursor(&self) -> Option<Cursor> {
        self.cursor
    }

    /// The pane as the window draws it once the engine has produced `frame`.
    ///
    /// `None` is a pane whose engine has not painted yet, which is what a page that is
    /// still loading looks like; it is also how the host says "the page is blank",
    /// because a frame with no pixels is not a picture (invariant 1).
    #[must_use]
    pub fn showing(mut self, frame: Option<PageFrame>) -> Self {
        self.frame = frame;
        self
    }

    /// The pane with the core buffer id it shows, when the core has named one.
    ///
    /// Two visible panes with different ids show different pages, which is what the
    /// window draws as an independent split; two with the same id are one page
    /// looked at twice.  `None` is a pane whose buffer the core has not named yet.
    #[must_use]
    pub fn with_buffer(mut self, buffer: Option<String>) -> Self {
        self.buffer = buffer;
        self
    }

    /// The view this pane shows.
    #[must_use]
    pub const fn view(&self) -> ViewId {
        self.view
    }

    /// Where the pane sits in the frame.
    #[must_use]
    pub const fn rect(&self) -> Rect {
        self.rect
    }

    /// Whether the keyboard belongs to this pane.
    #[must_use]
    pub const fn focused(&self) -> bool {
        self.focused
    }

    /// The id of the core buffer this pane shows, or `None` before the core named one.
    #[must_use]
    pub fn buffer(&self) -> Option<&str> {
        self.buffer.as_deref()
    }

    /// The engine's frame this pane is showing, or `None` before the first paint.
    #[must_use]
    pub const fn frame(&self) -> Option<PageFrame> {
        self.frame
    }
}

/// Everything the window draws, as one value.
///
/// It is the chrome's own [`ChromeState`] plus the frame's panes: two things the host
/// already has from the core's events and the engine's, put in one message so that a
/// window can never draw a mode line from one moment beside panes from another.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WindowState {
    chrome: ChromeState,
    panes: Vec<Pane>,
    claims: KeyClaims,
}

impl WindowState {
    /// A window showing `chrome` over `panes`, with no chord claimed by the core.
    ///
    /// The host adds the core's claim set with [`WindowState::with_claims`]; a state
    /// built without one is a window whose keys all belong to the page.
    #[must_use]
    pub fn new(chrome: ChromeState, panes: Vec<Pane>) -> Self {
        Self {
            chrome,
            panes,
            claims: KeyClaims::none(),
        }
    }

    /// The state with `claims` as the chords the core's compiled grammar owns.
    ///
    /// This is the two-pass input method's first pass: the host derives the set from
    /// the router and the window consults it before its input method sees a key.
    #[must_use]
    pub fn with_claims(mut self, claims: KeyClaims) -> Self {
        self.claims = claims;
        self
    }

    /// The chrome the bar draws.
    #[must_use]
    pub fn chrome(&self) -> &ChromeState {
        &self.chrome
    }

    /// The frame's panes, in the order the host holds the views.
    #[must_use]
    pub fn panes(&self) -> &[Pane] {
        &self.panes
    }

    /// The chords the core's compiled grammar claims at this state.
    #[must_use]
    pub const fn claims(&self) -> &KeyClaims {
        &self.claims
    }
}

/// A state as it crosses the pipe: the chrome exactly as the bar draws it, and the panes
/// as numbers, because a [`Rect`] belongs to the engine's vocabulary and is not expected to
/// learn a serialisation format for the chrome's sake.
///
/// It is private on purpose.  The wire is an implementation detail of one process talking
/// to another; a caller in this tree uses [`WindowState`] and never the format.
#[derive(Debug, Deserialize, Serialize)]
struct WireState {
    /// The contract version, [`WINDOW_STATE_VERSION`].
    ///
    /// It comes first so a reader sees what shape it is looking at before the
    /// shape; the reader refuses a version it does not speak (`read_states`).
    version: u32,
    chrome: ChromeState,
    panes: Vec<WirePane>,
    /// The chords the core's grammar claims right now.  Additive within version 1: a
    /// state from a host that does not send it claims nothing, so the window's input
    /// method composes every unclaimed letter exactly as before (M7-04, ADR-083).
    #[serde(default, skip_serializing_if = "KeyClaims::is_empty")]
    claims: KeyClaims,
}

/// One pane as it crosses the pipe.
///
/// The numbers are the view's id, the rectangle in the frame's points, the focus and the
/// frame the pane is showing -- no pixels: those are in the page surface, and the line
/// that names the serial is what makes them readable (ADR-044).
#[derive(Clone, Debug, Deserialize, Serialize)]
struct WirePane {
    view: u64,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    focused: bool,
    /// The core buffer this pane shows, when the core named one.  Additive within
    /// version 1: a state from a host that does not know it still parses, and a pane
    /// without one is drawn without the independent-split highlight.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    buffer: Option<String>,
    /// The pointer shape the pane's page asked for, as its cursor name.  Additive
    /// within version 1: absent means the default arrow.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    cursor: Option<String>,
    frame: Option<WireFrame>,
}

/// One frame as it crosses the pipe: which serial and how large.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
struct WireFrame {
    serial: u64,
    width: u32,
    height: u32,
}

impl WireState {
    /// The wire form of `state`.
    fn new(state: &WindowState) -> Self {
        Self {
            version: WINDOW_STATE_VERSION,
            chrome: state.chrome.clone(),
            claims: state.claims.clone(),
            panes: state
                .panes
                .iter()
                .map(|pane| WirePane {
                    view: pane.view.get(),
                    x: pane.rect.x,
                    y: pane.rect.y,
                    width: pane.rect.width(),
                    height: pane.rect.height(),
                    focused: pane.focused,
                    buffer: pane.buffer.clone(),
                    cursor: pane.cursor().map(|cursor| cursor.name().to_owned()),
                    frame: pane.frame.map(|frame| WireFrame {
                        serial: frame.serial().get(),
                        width: frame.size().width,
                        height: frame.size().height,
                    }),
                })
                .collect(),
        }
    }

    /// The state this line describes.
    fn into_state(self) -> WindowState {
        WindowState::new(
            self.chrome,
            self.panes
                .into_iter()
                .map(|pane| {
                    Pane::new(
                        ViewId::new(pane.view),
                        Rect::new(pane.x, pane.y, Size::new(pane.width, pane.height)),
                        pane.focused,
                    )
                    .with_buffer(pane.buffer)
                    .with_cursor(pane.cursor.as_deref().map(Cursor::from_name))
                    .showing(pane.frame.map(|frame| {
                        PageFrame::new(
                            FrameSerial::new(frame.serial),
                            Size::new(frame.width, frame.height),
                        )
                    }))
                })
                .collect(),
        )
        .with_claims(self.claims)
    }
}

/// The host's handle to the window process.
///
/// Opening it starts the program and waits for `ready`; showing it queues a state when it
/// differs from the last one given, so an unchanged picture costs neither a serialization
/// nor a pipe write, and a window that has stopped reading costs the host nothing at all
/// (ADR-046); dropping it closes the program, which is what makes the handle's lifetime
/// the session's.
#[derive(Debug)]
pub struct ChromeWindow {
    child: Child,
    states: StatePipe,
    last: RefCell<Option<WindowState>>,
    pages: PageSurface,
    /// The engine this window hosts, when the session asked it to (ADR-080).
    engine: Option<WindowEngine>,
}

impl ChromeWindow {
    /// Start the window program and answer the handle the host draws with.
    ///
    /// `pages_root` is the directory the session's page surface lives in: the host names
    /// the session's runtime directory, which the launcher creates owner-only, so the
    /// page is as private as the socket beside it (ADR-044).  `on_close` is called once,
    /// on the reader thread, when the user closes the window, when the program exits, or
    /// when its output ends; `on_input` is called there for every event the page area
    /// produced, in the order the window saw it (ADR-045).  Neither may block: the host's
    /// callbacks send on channels.
    ///
    /// # Errors
    ///
    /// [`ChromeError::ToolkitUnavailable`] when the page surface cannot be created, when
    /// the program is not beside the host, cannot be started, or reports that GTK could
    /// not open a window -- with the toolkit's own sentence when there is one.  The
    /// error is reported *before* this function returns, so a host can refuse the session
    /// instead of serving one nobody can see.
    pub fn open(
        pages_root: &Path,
        engine: Option<HostedEngine>,
        on_close: impl FnOnce() + Send + 'static,
        on_input: impl Fn(WindowInput) + Send + 'static,
    ) -> Result<Self, ChromeError> {
        let program = window_program()?;
        // The page surfaces come first: the window is told where to read its frames in
        // the same breath that starts it, so there is no moment in which a window exists
        // and a frame has nowhere to go.
        let pages = PageSurface::create_in(pages_root).map_err(|error| {
            ChromeError::toolkit_unavailable(format!(
                "the page surface the window draws from could not be created: {error}"
            ))
        })?;
        let mut command = Command::new(&program);
        command
            .arg(PAGE_ARGUMENT)
            .arg(pages.directory())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped());
        if let Some(hosted) = engine {
            // The engine the window hosts, by the name the session asked for: the window
            // builds the adapter and answers the host's calls on its own GTK main loop
            // (ADR-080).
            command.arg(ENGINE_ARGUMENT).arg(hosted.name);
        }
        let mut child = command.spawn().map_err(|error| {
            ChromeError::toolkit_unavailable(format!(
                "the window program {} could not be started: {error}",
                program.display()
            ))
        })?;
        // A program started without the two pipes is a program this handle cannot talk
        // to: it is killed before the error leaves here, so no window outlives the
        // failure to own it.
        let input = match child.stdin.take() {
            Some(input) => input,
            None => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(ChromeError::toolkit_unavailable(
                    "the window program was started without a pipe to write to".to_owned(),
                ));
            }
        };
        let output = match child.stdout.take() {
            Some(output) => output,
            None => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(ChromeError::toolkit_unavailable(
                    "the window program was started without a pipe to read".to_owned(),
                ));
            }
        };
        // The window's side of the pipe is taken before the wait for `ready`, so a
        // window that never answers is one the host already owns the pipe of and can
        // close.  The writer is what makes showing a state an offer and not a wait: a
        // window that stopped reading fills the slot, never the session (ADR-046).
        //
        // The pipe now carries two kinds of line -- the states and, when the window
        // hosts the engine, its calls -- so both go through one shared write end and one
        // lock: a line is a line (ADR-080).
        let pipe = SharedStdin::new(input);
        let state_writer = Arc::clone(&pipe);
        let states =
            StatePipe::spawn(move |line| state_writer.write_line(line)).map_err(|error| {
                let _ = child.kill();
                let _ = child.wait();
                ChromeError::toolkit_unavailable(format!(
                    "the window program's state writer could not be started: {error}"
                ))
            })?;
        let wire = EngineWire::default();
        let reader_wire = wire.clone();
        let (ready, outcome) = mpsc::sync_channel(1);
        let reader = std::thread::Builder::new()
            .name("anansi-window-reader".to_owned())
            .spawn(move || watch(output, ready, on_close, on_input, reader_wire));
        if let Err(error) = reader {
            let _ = child.kill();
            let _ = child.wait();
            return Err(ChromeError::toolkit_unavailable(format!(
                "the window program's reader could not be started: {error}"
            )));
        }
        let handle = match outcome.recv_timeout(OPEN_DEADLINE) {
            Ok(Ok(())) => Self {
                child,
                states,
                last: RefCell::new(None),
                pages,
                engine: engine.map(|engine| WindowEngine::new(engine, pipe, wire)),
            },
            Ok(Err(reason)) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(ChromeError::toolkit_unavailable(reason));
            }
            Err(RecvTimeoutError::Timeout) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(ChromeError::toolkit_unavailable(
                    "the window program did not answer within five seconds, so there is \
                     no window to draw into"
                        .to_owned(),
                ));
            }
            Err(RecvTimeoutError::Disconnected) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(ChromeError::toolkit_unavailable(
                    "the window program stopped before it reported a window".to_owned(),
                ));
            }
        };
        Ok(handle)
    }

    /// The engine this window hosts, when the session asked it to (ADR-080).
    ///
    /// `None` is a window that draws what the host sends and nothing else: a session
    /// whose engine lives in the host -- Chromium through CEF, the scripted double, or
    /// WebKit off-screen because there is no window at all.
    #[must_use]
    pub fn engine(&self) -> Option<WindowEngine> {
        self.engine.clone()
    }

    /// The page surface this window draws from, for the host that writes it.
    ///
    /// It is a handle and not a path: the host writes a frame into it without knowing
    /// which directory the session named, and the directory lives exactly as long as one
    /// handle does -- the window's, or the host's, whichever is last.
    #[must_use]
    pub fn pages(&self) -> PageSurface {
        self.pages.clone()
    }

    /// Show `state`, or drop it when the window is gone.
    ///
    /// A state equal to the last one given is not given again: the window's own `Chrome`
    /// dedupes draws, and this dedupes the serialization.  A state a stalled window has
    /// not read yet is replaced by the next one -- a person can only look at the newest
    /// -- so showing is a slot and a wake and never a write the window can hold up
    /// (ADR-046).  A closed window is not an error: the close has already told the host
    /// to end the session, and a state produced after it has nowhere to go and nothing
    /// to change.
    pub fn show(&self, state: WindowState) {
        if self.last.borrow().as_ref() == Some(&state) {
            return;
        }
        let Ok(line) = serde_json::to_string(&WireState::new(&state)) else {
            return;
        };
        self.states.send(line);
        *self.last.borrow_mut() = Some(state);
    }
}

impl Drop for ChromeWindow {
    /// A window handle that is dropped is a session that ended: the program goes with it,
    /// so no window outlives the host that owns it.
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The window program beside this executable.
///
/// The suffix is the platform's, from `std::env::consts` and not from a conditional: this
/// crate is the one platform-facing module in the tree and the portability lint does not
/// allow a `cfg` here (invariant 12).
fn window_program() -> Result<PathBuf, ChromeError> {
    let executable = std::env::current_exe().map_err(|error| {
        ChromeError::toolkit_unavailable(format!(
            "this host does not know where its own program is, so it cannot find the \
             window program beside it: {error}"
        ))
    })?;
    let program =
        executable.with_file_name(format!("{WINDOW_PROGRAM}{}", std::env::consts::EXE_SUFFIX));
    if program.is_file() {
        Ok(program)
    } else {
        Err(ChromeError::toolkit_unavailable(format!(
            "the window program {} is not beside this host; build the workspace's \
             binaries, not only this one",
            program.display()
        )))
    }
}

/// One line of the window program's output.
#[derive(Debug)]
enum WindowLine {
    /// The window is on screen.
    Ready,
    /// The user closed the window.
    Closed,
    /// An input event from the page area, or a prompt row a click chose.
    Input(WindowInput),
    /// An `input ` line this host cannot read, with what it said.
    ///
    /// It is not an unknown word: the window said it was an event, so a mismatch here is
    /// a bug in the wire, and the reader says so rather than letting typing silently do
    /// nothing (ADR-045).
    Malformed(String),
}

/// Read one of the window program's lines.
///
/// `None` is a line this host does not know -- an `error …` sentence, or something a
/// later version of the window says -- and is ignored by the reader: a program of its
/// own must be able to add a line without this one ending the session on the first one
/// it sends.  An `input ` line that does not parse is not one of those: it is a wire
/// that disagrees with itself, and [`WindowLine::Malformed`] carries it to the reader's
/// diagnostic.
fn parse_line(line: &str) -> Option<WindowLine> {
    let line = line.trim();
    match line {
        READY => Some(WindowLine::Ready),
        CLOSED => Some(WindowLine::Closed),
        NEW_TAB_LINE => Some(WindowLine::Input(WindowInput::NewTab)),
        BACK_LINE => Some(WindowLine::Input(WindowInput::Back)),
        FORWARD_LINE => Some(WindowLine::Input(WindowInput::Forward)),
        _ => {
            if let Some(json) = line.strip_prefix(INPUT_PREFIX) {
                return Some(
                    serde_json::from_str::<PageInput>(json)
                        .map(|input| WindowLine::Input(WindowInput::Page(input)))
                        .unwrap_or_else(|error| WindowLine::Malformed(format!("{error}: {json}"))),
                );
            }
            if let Some(json) = line.strip_prefix(TAB_PREFIX) {
                return Some(
                    serde_json::from_str::<TabLine>(json)
                        .map(|click| {
                            WindowLine::Input(WindowInput::TabClick {
                                id: click.tab,
                                action: click.action,
                                target: click.target,
                                placement: click.placement,
                            })
                        })
                        .unwrap_or_else(|error| {
                            WindowLine::Malformed(format!("{error}: tab {json}"))
                        }),
                );
            }
            if let Some(json) = line.strip_prefix(DISPLAY_PREFIX) {
                return Some(
                    serde_json::from_str::<DisplayInfo>(json)
                        .map(|info| WindowLine::Input(WindowInput::Display(info)))
                        .unwrap_or_else(|error| {
                            WindowLine::Malformed(format!("{error}: display {json}"))
                        }),
                );
            }
            if let Some(json) = line.strip_prefix(SIZE_PREFIX) {
                return Some(
                    serde_json::from_str::<SizeLine>(json)
                        .map(|size| {
                            WindowLine::Input(WindowInput::Resized {
                                width: size.width,
                                height: size.height,
                            })
                        })
                        .unwrap_or_else(|error| {
                            WindowLine::Malformed(format!("{error}: size {json}"))
                        }),
                );
            }
            if let Some(json) = line.strip_prefix(PROMPT_HOVER_PREFIX) {
                return Some(match serde_json::from_str::<String>(json.trim()) {
                    Ok(id) => WindowLine::Input(WindowInput::PromptHover(id)),
                    Err(error) => WindowLine::Malformed(format!("{error}: prompt.hover {json}")),
                });
            }
            line.strip_prefix(PROMPT_PREFIX).map(|choice| {
                let choice = choice.trim();
                if choice == "outside" {
                    return WindowLine::Input(WindowInput::PromptOutside);
                }
                match serde_json::from_str::<String>(choice) {
                    Ok(id) => WindowLine::Input(WindowInput::PromptRow(id)),
                    Err(error) => WindowLine::Malformed(format!("{error}: prompt {choice}")),
                }
            })
        }
    }
}

/// Read the window program's side of the pipe.
///
/// The first line is the answer to opening; after it, `closed` (or the end of the pipe)
/// means the window is gone, which is the host's cue to end the session, and an `input `
/// line is an event the page area produced, handed to `on_input` in the order the window
/// wrote it (ADR-045).  Other lines are ignored, so a later version of the program can
/// say more without breaking this one.
fn watch(
    output: ChildStdout,
    ready: SyncSender<Result<(), String>>,
    on_close: impl FnOnce(),
    on_input: impl Fn(WindowInput),
    wire: EngineWire,
) {
    let mut lines = BufReader::new(output).lines();
    match lines.next() {
        Some(Ok(line)) if line.trim() == READY => {
            let _ = ready.send(Ok(()));
        }
        Some(Ok(line)) => {
            let _ = ready.send(Err(format!(
                "the window program refused to open: {}",
                line.trim()
            )));
            return;
        }
        Some(Err(error)) => {
            let _ = ready.send(Err(format!(
                "the window program's answer could not be read: {error}"
            )));
            return;
        }
        None => {
            let _ = ready.send(Err(
                "the window program exited before it opened a window".to_owned()
            ));
            return;
        }
    }
    for line in lines {
        match line {
            Ok(line) => {
                // The engine's traffic first: an answer routes by its call's id and an
                // event joins the queue the host's tick drains (ADR-080).
                if wire.route(&line) {
                    continue;
                }
                match parse_line(&line) {
                    Some(WindowLine::Closed) => break,
                    Some(WindowLine::Input(input)) => on_input(input),
                    Some(WindowLine::Malformed(problem)) => {
                        eprintln!(
                            "anansi-host: dropped a page input line it could not read: {problem}"
                        )
                    }
                    Some(WindowLine::Ready) | None => {}
                }
            }
            Err(_) => break,
        }
    }
    // Whatever ended the reading, the window is gone: a call in flight wakes with the
    // disconnection instead of waiting for its deadline.
    wire.gone();
    on_close();
}

/// The window program: draw the states the host sends, until the user closes it.
///
/// It is the body of the `anansi-window` binary and it must run on the process's main
/// thread, because that is the thread GTK initialises on and the one it insists on.  It
/// writes `ready` when the window is on screen, `closed` when the user closed it, and an
/// `error …` line when it cannot start; anything the host should know is on that pipe, and
/// everything a person should know is in the window.
///
/// No `#[must_use]`: `ExitCode` already carries it, and clippy's
/// `double_must_use` is denied in the gate.
pub fn run_window_process() -> ExitCode {
    let outbox = Rc::new(Outbox::new());
    let pages = page_directory(std::env::args().skip(1));
    if let Err(error) = gtk::init() {
        let _ = outbox.line(&format!("error {error}"));
        return ExitCode::FAILURE;
    }
    let main_loop = gtk::glib::MainLoop::new(None, false);
    let closed = Rc::new(Cell::new(false));
    let failure: Rc<RefCell<Option<String>>> = Rc::new(RefCell::new(None));
    let engine = hosted_engine(std::env::args().skip(1));
    let engineering = engine.is_some();
    let (window, mut chrome, panes, area, textures, claims, hosted, pointer) = match build(
        &closed,
        &main_loop,
        pages.as_deref(),
        Rc::clone(&outbox),
        engine.as_deref(),
    ) {
        Ok(built) => built,
        Err(reason) => {
            // A window that cannot be built or cannot host the engine it was asked for
            // is refused before `ready`: the host waits for a window on screen, and a
            // window with no engine behind it would be a page that never draws.
            let _ = outbox.line(&format!("error {reason}"));
            return ExitCode::FAILURE;
        }
    };

    let inbox = Arc::new(Inbox::new());
    let reader_inbox = Arc::clone(&inbox);
    let reader_queue = hosted.as_ref().map(|hosted| Arc::clone(&hosted.queue));
    let reader = std::thread::Builder::new()
        .name("anansi-window-input".to_owned())
        .spawn(move || {
            // The guard ends the window even if this thread stops without saying so: a
            // reader that panicked used to close the channel, and the window must not
            // go on drawing a stale picture because its only reader died.
            let _gone = ReportGone(Arc::clone(&reader_inbox));
            let stdin = std::io::stdin();
            read_states(stdin.lock(), &reader_inbox, reader_queue.as_ref());
        });
    if let Err(error) = reader {
        let _ = outbox.line(&format!(
            "error the window could not read its host: {error}"
        ));
        return ExitCode::FAILURE;
    }

    // The window is on screen before it says so: the host treats `ready` as "there is a
    // window", and a window that is still being mapped would be a lie in one direction or
    // the other.
    window.present();
    if outbox.line(READY).is_err() {
        return ExitCode::FAILURE;
    }

    // The display the window is on: its monitors and the scale of its surface.  The
    // host attaches and presents every page at this scale (M7-04, ADR-083).  One line
    // after `ready`, and one more whenever the display changes -- a monitor hotplug, an
    // output's scale, or the window entering another monitor.
    let last_display: Rc<RefCell<Option<DisplayInfo>>> = Rc::new(RefCell::new(None));
    let send_display: Rc<dyn Fn()> = {
        let outbox = Rc::clone(&outbox);
        let area = area.clone();
        let last_display = Rc::clone(&last_display);
        Rc::new(move || {
            let info = display::collect(&area);
            if last_display.borrow().as_ref() != Some(&info) {
                outbox.display(&info);
                *last_display.borrow_mut() = Some(info);
            }
        })
    };
    send_display();
    {
        let send_display = Rc::clone(&send_display);
        area.connect_scale_factor_notify(move |_| send_display());
    }
    if let Some(surface) = gtk::prelude::NativeExt::surface(&window) {
        let on_scale = Rc::clone(&send_display);
        surface.connect_scale_notify(move |_| on_scale());
        let on_enter = Rc::clone(&send_display);
        surface.connect_enter_monitor(move |_, _| on_enter());
        let on_leave = Rc::clone(&send_display);
        surface.connect_leave_monitor(move |_, _| on_leave());
    }
    {
        use gtk::gio::prelude::ListModelExt as _;
        let send_display = Rc::clone(&send_display);
        area.display()
            .monitors()
            .connect_items_changed(move |_, _, _, _| {
                send_display();
            });
    }
    {
        // Monitors can change their own scale or geometry without the display's list
        // changing: a low-frequency check catches that without recomputing a display's
        // layout on every frame tick.
        let send_display = Rc::clone(&send_display);
        gtk::glib::timeout_add_seconds_local(2, move || {
            send_display();
            gtk::glib::ControlFlow::Continue
        });
    }

    let mut last: Option<Box<WindowState>> = None;
    // A window that hosts an engine polls faster than one that only draws: every call the
    // host makes waits for this loop to pick it up, and a call is what a keypress turns
    // into (ADR-080).
    let poll = if engineering { ENGINE_POLL } else { POLL };
    {
        let failure = Rc::clone(&failure);
        let main_loop = main_loop.clone();
        let area = area.clone();
        let cursor_panes = Rc::clone(&panes);
        let cursor_pointer = pointer.clone();
        let page_size_outbox = Rc::clone(&outbox);
        let last_size: Rc<Cell<(i32, i32)>> = Rc::new(Cell::new((0, 0)));
        gtk::glib::timeout_add_local(poll, move || {
            let size = (area.width(), area.height());
            if size.0 > 0 && size.1 > 0 && size != last_size.get() {
                last_size.set(size);
                page_size_outbox.page_size(size.0, size.1);
            }
            if let Some(hosted) = hosted.as_ref() {
                // The adapter's synchronous calls pump the context (a print nests a GTK
                // loop, a snapshot waits for its pixels).  A tick that fires inside that
                // pump is the same loop re-entered, and borrowing the host here would be a
                // second borrow of the call that already owns it: the outer tick finishes
                // the call and drains what arrived.
                if hosted.busy.get() {
                    return gtk::glib::ControlFlow::Continue;
                }
                // Where the frame sits in the page area, so every pane's widget lands
                // where the drawing area would draw that pane.
                let placement = Placement::new(area.width(), area.height());
                let (x, y) = placement.origin();
                let mut host = hosted.host.borrow_mut();
                host.set_origin(x as i32, y as i32);
                host.serve(&hosted.queue);
            }
            if let Some(message) = inbox.take() {
                match message {
                    Message::State(state) => {
                        // The host's claim set travels with every state and is read on
                        // the next key press (ADR-083).  It is updated even when the
                        // rest of the state is unchanged: a prefix alone can change it.
                        {
                            let next = state.claims();
                            let changed = &*claims.borrow() != next;
                            if changed {
                                *claims.borrow_mut() = next.clone();
                            }
                        }
                        if last.as_ref() != Some(&state) {
                            // The chrome has its own diff; this one keeps the panes from
                            // causing a redraw of a page nothing moved on.
                            let _ = chrome.update(state.chrome.clone());
                            // A pane the core hid is not drawn over the one it shows: the
                            // engine's widgets follow the panes the window was sent.
                            if let Some(hosted) = hosted.as_ref() {
                                let views: Vec<ViewId> =
                                    state.panes.iter().map(Pane::view).collect();
                                hosted.host.borrow_mut().show_only(&views);
                            }
                            // A state that only changed the chrome -- a mode line, an
                            // echo, the tab strip, a prompt -- leaves the page's pixels
                            // as they are, so the engine's frames are not re-checked and
                            // the page area is not repainted for it.  The chrome widgets
                            // invalidate themselves when their text or visibility changes
                            // and `present` redraws the bar, so the page area waits for a
                            // pane that actually moved or a frame that arrived.
                            if page_needs_redraw(&panes.borrow(), &state.panes) {
                                if let Some(problem) = textures.borrow_mut().refresh(&state.panes) {
                                    // The state still draws: a page that could not be
                                    // imported is an empty pane, not a window that should
                                    // stop being one.  stderr is the only channel that
                                    // neither ends the session nor rides the state pipe.
                                    eprintln!("{WINDOW_TITLE}: {problem}");
                                }
                                *panes.borrow_mut() = state.panes.clone();
                                refresh_cursor(
                                    &area,
                                    &cursor_panes.borrow(),
                                    cursor_pointer.hovered.borrow().as_ref(),
                                    &cursor_pointer.cursor,
                                );
                                area.queue_draw();
                            }
                            last = Some(state);
                        }
                    }
                    Message::HostGone => {
                        // Nobody is left to draw for; this is not a user closing a window,
                        // so no `closed` is written.
                        main_loop.quit();
                        return gtk::glib::ControlFlow::Break;
                    }
                    Message::Invalid(reason) => {
                        *failure.borrow_mut() = Some(reason);
                        main_loop.quit();
                        return gtk::glib::ControlFlow::Break;
                    }
                }
            }
            gtk::glib::ControlFlow::Continue
        });
    }

    main_loop.run();

    let reason = failure.borrow_mut().take();
    if let Some(reason) = reason {
        let _ = outbox.line(&format!("error {reason}"));
        return ExitCode::FAILURE;
    }
    if closed.get() {
        let _ = outbox.line(CLOSED);
    }
    ExitCode::SUCCESS
}

/// The ending a reader thread leaves behind however it stops.
///
/// [`read_states`] offers `HostGone` when the input ends and the parser's reason when a
/// line is not a state; this guard covers the third way out, a thread that unwinds or is
/// torn down before either.  The window then quits instead of drawing the last state
/// forever, which is what the channel's disconnection arm used to do (ADR-047).  The
/// first ending wins, so on the two normal paths this changes nothing.
struct ReportGone(Arc<Inbox>);

impl Drop for ReportGone {
    fn drop(&mut self) {
        self.0.offer(Message::HostGone);
    }
}

/// Read one state per line from the host, until the pipe ends.
///
/// The newest state replaces one nobody has taken, so a window loop that stops reading
/// leaves one state rather than a queue (ADR-047).  A line that is not a state is the
/// end of the input here: the window quits with the parser's reason rather than reading
/// past a protocol it does not understand.  The end of the pipe follows the last state,
/// which the window draws before it ends.
fn read_states<R: BufRead>(lines: R, inbox: &Inbox, queue: Option<&EngineQueue>) {
    for line in lines.lines() {
        match line {
            Ok(line) if line.trim().is_empty() => {}
            // A call into the engine the window hosts is not a state: it is queued for
            // the GTK loop, which answers it on its own thread (ADR-080).
            Ok(line) if engine_request(&line, queue) => {}
            Ok(line) => match serde_json::from_str::<WireState>(&line) {
                Ok(state) if state.version == WINDOW_STATE_VERSION => {
                    inbox.offer(Message::State(Box::new(state.into_state())));
                }
                // A version this window does not speak is refused by name, with
                // both numbers in the sentence: a window that guessed at a shape
                // it was never written for would draw the wrong state quietly.
                Ok(state) => {
                    inbox.offer(Message::Invalid(format!(
                        "the window state is version {}, and this window speaks \
                         {WINDOW_STATE_VERSION}",
                        state.version
                    )));
                    return;
                }
                Err(error) => {
                    inbox.offer(Message::Invalid(error.to_string()));
                    return;
                }
            },
            Err(_) => break,
        }
    }
    inbox.offer(Message::HostGone);
}

/// What [`build`] answers: the window, its chrome, its panes, the drawing area, the
/// imported page frames, and the engine the window hosts when it was asked to host one.
type Built = (
    gtk::Window,
    Chrome<NativeChrome>,
    Rc<RefCell<Vec<Pane>>>,
    gtk::DrawingArea,
    Rc<RefCell<Textures>>,
    Rc<RefCell<KeyClaims>>,
    Option<Hosted>,
    Pointer,
);

/// The engine the window hosts, and the queue the reader thread leaves its calls in.
struct Hosted {
    /// The engine, on the thread that owns GTK.
    host: Rc<RefCell<EngineHost>>,
    /// The calls the reader thread took off the pipe and the loop has not answered.
    queue: EngineQueue,
    /// Whether an engine call is on the stack, readable without borrowing `host`: a
    /// print or a snapshot pumps the context and a timer tick fires inside that pump.
    busy: Rc<Cell<bool>>,
}

/// Build the window and its widgets on the thread that initialised GTK.
///
/// The window manager's close request and the empty-session `C-x C-c` fallback set
/// `closed` and stop the loop; a core `quit` arrives as the host closing the pipe
/// instead.  The caller writes `closed` on the pipe once the loop has ended.  `pages`
/// is the directory the host named
/// on the command line (ADR-044), or `None` for a window whose engine paints nothing.
fn build(
    closed: &Rc<Cell<bool>>,
    main_loop: &gtk::glib::MainLoop,
    pages: Option<&Path>,
    outbox: Rc<Outbox>,
    engine: Option<&str>,
) -> Result<Built, String> {
    let area = gtk::DrawingArea::new();
    // The frame's size, asked for and not a fixed-size window: the request is what the
    // window opens at and what a compositor that honours it will not shrink the page area
    // below, while the window stays resizable so a tiling compositor tiles it (see
    // `NativeChrome::page_window`).  Whatever room it ends up with, the frame is drawn
    // one point per point inside it (`Placement`).
    area.set_size_request(PAGE_WIDTH, PAGE_HEIGHT);
    area.set_vexpand(true);
    area.set_hexpand(true);

    let panes: Rc<RefCell<Vec<Pane>>> = Rc::new(RefCell::new(Vec::new()));
    let textures = Rc::new(RefCell::new(Textures::new(pages.map(Path::to_path_buf))));

    // Top chrome, page, bottom chrome: the bar owns the one window assembly, so
    // the strip cannot drift below the page in one caller and stay above it in
    // another.  The page is the one widget this window adds.
    let (mut bar, window) = NativeChrome::page_window(&area)
        .map_err(|error| format!("the toolkit could not build the window: {error}"))?;
    let which_key = bar.which_key_label();
    {
        let panes = Rc::clone(&panes);
        let textures = Rc::clone(&textures);
        area.set_draw_func(move |_area, context, width, height| {
            draw_page(context, width, height, &panes.borrow(), &textures.borrow());
            // The panel belongs to the focused pane, not to the room the window
            // has around the core's frame.  A draw is where the page area's real
            // size is known; the guard keeps a settled panel from resizing the
            // overlay on every frame.
            let margins = panes
                .borrow()
                .iter()
                .find(|pane| pane.focused())
                .map_or((WHICH_KEY_INSET, WHICH_KEY_INSET), |pane| {
                    which_key_margins(width, height, pane.rect())
                });
            if which_key.margin_start() != margins.0 {
                which_key.set_margin_start(margins.0);
            }
            if which_key.margin_bottom() != margins.1 {
                which_key.set_margin_bottom(margins.1);
            }
        });
    }
    // A prompt row's click is chrome input, not a page event: the labels hit-test
    // themselves, so the line names the row id and the host sends it to the core's
    // open prompt.  The callback holds the window's one writer, so an
    // outside click on the page and a row click preserve their order.
    let row_outbox = Rc::clone(&outbox);
    bar.connect_prompt_click(move |choice| match choice {
        PromptChoice::Row(id) => row_outbox.prompt_row(&id),
        PromptChoice::Hover(id) => row_outbox.prompt_hover(&id),
        PromptChoice::Outside => row_outbox.prompt_outside(),
    });
    // A tab-strip click is the same kind of chrome input: the label hit-tests itself
    // and names the core's tab id, and the host routes it to the core's tab switch and
    // close paths.  One outbox keeps a tab click and a page event in the order they were
    // made.
    let tab_outbox = Rc::clone(&outbox);
    bar.connect_tab_click(move |choice| match choice {
        TabChoice::Activate(id) => tab_outbox.tab_click(id, "activate"),
        TabChoice::Close(id) => tab_outbox.tab_click(id, "close"),
        TabChoice::Collapse(id) => tab_outbox.tab_click(id, "collapse"),
        TabChoice::Move {
            id,
            target,
            placement,
        } => tab_outbox.tab_move(id, target, placement.name()),
        TabChoice::New => tab_outbox.new_tab(),
    });

    // A history button is the same kind of chrome input: it names no coordinate
    // or tab, just the core command it asks for, and the host turns it into the
    // `back` or `forward` command event a key binding sends (ADR-113).
    let nav_outbox = Rc::clone(&outbox);
    bar.connect_nav_click(move |choice| match choice {
        NavChoice::Back => nav_outbox.back(),
        NavChoice::Forward => nav_outbox.forward(),
    });

    // The engine the host asked this window to host (ADR-080).  Its views' widgets are
    // children of a fixed laid over the page area, under the which-key panel and the
    // pane borders, so the page a person sees is the widget and not a snapshot of one.
    let hosted = match engine {
        Some(name) if name == HOSTED_ENGINE_NAME => Some(host_engine(&bar, &panes, &outbox)?),
        Some(other) => return Err(not_hostable(other)),
        None => None,
    };

    let claims: Rc<RefCell<KeyClaims>> = Rc::new(RefCell::new(KeyClaims::none()));
    let pointer = Pointer {
        hovered: Rc::new(RefCell::new(None)),
        cursor: Rc::new(Cell::new(None)),
    };
    connect_controllers(
        &Surface {
            window: &window,
            area: &area,
            main_loop,
        },
        &panes,
        &outbox,
        &claims,
        closed,
        &pointer,
    );

    {
        let closed = Rc::clone(closed);
        let main_loop = main_loop.clone();
        window.connect_close_request(move |_window| {
            closed.set(true);
            main_loop.quit();
            gtk::glib::Propagation::Proceed
        });
    }

    Ok((
        window,
        Chrome::new(bar),
        panes,
        area,
        textures,
        claims,
        hosted,
        pointer,
    ))
}

/// Lay the engine's pane area over the page, with the pane borders above it.
///
/// The pane area is a `gtk::Fixed` the adapter puts every view's widget into; it sits
/// under the which-key panel (the panel is an overlay child the window added first) and
/// under a ring layer that strokes the panes' borders, because a native widget covers the
/// page the drawing area painted and would hide the focus ring with it.
fn host_engine(
    bar: &NativeChrome,
    panes: &Rc<RefCell<Vec<Pane>>>,
    outbox: &Rc<Outbox>,
) -> Result<Hosted, String> {
    let layer = bar
        .page_layer()
        .ok_or_else(|| "the window has no page layer to host an engine in".to_owned())?;
    let area = gtk::Fixed::new();
    area.set_hexpand(true);
    area.set_vexpand(true);
    // The pane layer only holds the engine's widgets; it must not steal a click
    // that belongs to the page area's controllers below it (ADR-092).
    area.set_can_target(false);
    // The panel and prompt are overlay children the window added first, so the two
    // layers go in underneath them: taken out and put back on top, because GTK 4's Rust
    // bindings have no reorder and both must stay above the page they describe.
    let panel = bar.which_key_label();
    let prompt = bar.prompt_box();
    layer.remove_overlay(&panel);
    layer.remove_overlay(&prompt);
    layer.add_overlay(&area);
    let busy = Rc::new(Cell::new(false));
    let host = EngineHost::new(&area, Rc::clone(outbox), Rc::clone(&busy))?;
    // The pane borders keep the look the snapshot path has: a 1-point faint ring on a
    // pane with no keyboard and a 2-point one on the focused pane.
    let rings = gtk::DrawingArea::new();
    rings.set_can_target(false);
    rings.set_hexpand(true);
    rings.set_vexpand(true);
    let ring_panes = Rc::clone(panes);
    rings.set_draw_func(move |_area, context, width, height| {
        stroke_panes(context, width, height, &ring_panes.borrow());
    });
    layer.add_overlay(&rings);
    layer.add_overlay(&panel);
    layer.add_overlay(&prompt);
    Ok(Hosted {
        host: Rc::new(RefCell::new(host)),
        queue: EngineQueue::default(),
        busy,
    })
}

/// The page directory named on the window program's command line, if one was.
///
/// The host passes `--page <directory>` (see [`ChromeWindow::open`]); anything else is
/// ignored, including a `--page` with nothing after it, because a window with no page
/// directory is still a window.  Parsing it here rather than in the binary keeps the
/// whole interface of the process in one module.
fn page_directory(arguments: impl Iterator<Item = String>) -> Option<PathBuf> {
    let mut arguments = arguments;
    while let Some(argument) = arguments.next() {
        if argument == PAGE_ARGUMENT {
            return arguments.next().map(PathBuf::from);
        }
    }
    None
}

/// The sentence a window refuses an engine it cannot host with (ADR-080).
///
/// The window refuses before `ready`, so the host's open fails with this sentence rather
/// than serving a session behind a window whose page would never draw.
fn not_hostable(name: &str) -> String {
    format!(
        "{name} is not an engine this window can host; it hosts {HOSTED_ENGINE_NAME} alone, \
         because the WebKitGTK adapter is a GTK 4 view and this process is the one that owns GTK"
    )
}

/// The engine named on the window program's command line, if one was (ADR-080).
///
/// The host passes `--engine <name>` when the session's engine is one the window can
/// host.  A name this window cannot host is refused by [`build`] with a sentence
/// ([`not_hostable`]); a window with no `--engine`, or a `--engine` with nothing after it,
/// draws what it is sent and hosts nothing.
fn hosted_engine(arguments: impl Iterator<Item = String>) -> Option<String> {
    let mut arguments = arguments;
    while let Some(argument) = arguments.next() {
        if argument == ENGINE_ARGUMENT {
            return arguments.next();
        }
    }
    None
}

/// Queue one engine request line, and answer whether it was one.
///
/// A window that hosts no engine has no queue and no line of this kind comes from the
/// host, so the answer is `false` and the line is read as a state: a window told to host
/// an engine is the only one the host sends calls to.
fn engine_request(line: &str, queue: Option<&EngineQueue>) -> bool {
    let Some(queue) = queue else {
        return false;
    };
    if !line.starts_with(ENGINE_PREFIX) {
        return false;
    }
    queue
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .push_back(line.to_owned());
    true
}

#[cfg(test)]
mod tests {
    //! The window's values, without a display: what a state means, when it differs, what
    //! crosses the pipe, and what the reader keeps.
    //!
    //! The drawing and input paths need GTK and a frame, and are checked where a display
    //! exists (a run of `maak window`, the screenshot that run leaves, and
    //! `tests/windowed.rs`, which drives a real window through the resize race and the
    //! pointer, click and wheel controllers, reading its pixels and its input lines); what
    //! is asserted here is the part a test can hold still -- a pane keeps the view and
    //! rectangle the core stated, two window states differ exactly when the chrome or a
    //! pane differs, a state comes back from the wire as the state that was sent, and the
    //! reader leaves the newest state and then the end.

    use std::path::PathBuf;

    use anansi_view::{FrameSerial, LoadState, Rect, Size, ViewId};

    use super::{
        PAGE_HEIGHT, PAGE_WIDTH, Pane, Placement, ReportGone, TabAction, TabPlacement,
        WINDOW_STATE_VERSION, WindowInput, WindowLine, WindowState, WireState, not_hostable,
        page_directory, page_needs_redraw, parse_line, read_states, which_key_margins,
    };
    use crate::inbox::{Inbox, Message};
    use crate::page::PageFrame;
    use crate::page_input::{PageEvent, PageInput};
    use crate::state::{ChromeState, Echo};

    fn chrome(title: &str) -> ChromeState {
        ChromeState::mode_line("https://example.org/", title, LoadState::Finished)
    }

    fn pane(x: i32, width: u32, focused: bool) -> Pane {
        Pane::new(
            ViewId::new(u64::from(width)),
            Rect::new(x, 0, Size::new(width, 800)),
            focused,
        )
    }

    /// A state whose only pane names `serial`, so a replaced state is identifiable.
    fn state_at(serial: u64) -> WindowState {
        WindowState::new(
            chrome("the inbox"),
            vec![
                Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), true).showing(Some(
                    PageFrame::new(FrameSerial::new(serial), Size::new(1, 1)),
                )),
            ],
        )
    }

    /// The wire line for [`state_at`].
    fn state_line(serial: u64) -> String {
        serde_json::to_string(&WireState::new(&state_at(serial))).expect("a state is JSON")
    }

    #[test]
    fn the_reader_keeps_the_newest_state_and_then_the_end() {
        let inbox = Inbox::new();
        let mut input = String::new();
        for serial in 1..=4 {
            input.push_str(&state_line(serial));
            input.push('\n');
        }
        read_states(std::io::Cursor::new(input), &inbox, None);
        let Some(Message::State(state)) = inbox.take() else {
            panic!("the reader must leave the newest state");
        };
        assert_eq!(
            state.panes()[0].frame().map(|frame| frame.serial()),
            Some(FrameSerial::new(4)),
            "a reader that never waited for the loop keeps the last state, not the first"
        );
        assert_eq!(inbox.take(), Some(Message::HostGone));
        assert!(
            inbox.take().is_none(),
            "the end is taken once, like every other message"
        );
    }

    #[test]
    fn a_reader_that_stops_without_an_ending_still_ends_the_window() {
        let inbox = std::sync::Arc::new(Inbox::new());
        inbox.offer(Message::State(Box::new(state_at(5))));
        // The guard is what a reader thread holds for its whole life; dropping it is the
        // thread ending, by a panic or by a teardown, without having offered anything.
        drop(ReportGone(std::sync::Arc::clone(&inbox)));
        let Some(Message::State(state)) = inbox.take() else {
            panic!("the state waiting when the reader stopped is still drawn");
        };
        assert_eq!(
            state.panes()[0].frame().map(|frame| frame.serial()),
            Some(FrameSerial::new(5))
        );
        assert_eq!(
            inbox.take(),
            Some(Message::HostGone),
            "a reader that died must not leave the window drawing a stale picture"
        );
    }

    #[test]
    fn the_reader_stops_at_the_line_it_cannot_read() {
        let inbox = Inbox::new();
        let input = format!("{}\nnot a state\n{}\n", state_line(3), state_line(4));
        read_states(std::io::Cursor::new(input), &inbox, None);
        let Some(Message::State(state)) = inbox.take() else {
            panic!("the valid line before the invalid one must be kept");
        };
        assert_eq!(
            state.panes()[0].frame().map(|frame| frame.serial()),
            Some(FrameSerial::new(3))
        );
        assert!(
            matches!(inbox.take(), Some(Message::Invalid(reason)) if !reason.is_empty()),
            "the parser's reason is the ending the window reports"
        );
        assert!(
            inbox.take().is_none(),
            "the reader must not read past a line it does not understand"
        );
    }

    #[test]
    fn a_frame_is_centred_in_a_bigger_area_and_left_where_it_is_when_it_does_not_fit() {
        // The area is exactly the frame: the picture is at 1:1 from the top left, which is
        // the size the window opens at and the one the display-backed proof reads.
        let exact = Placement::new(PAGE_WIDTH, PAGE_HEIGHT);
        assert_eq!(exact.origin(), (0.0, 0.0));
        assert_eq!(exact.point_in_frame(100.0, 50.0), (100.0, 50.0));

        // A taller window -- a tile in a scrolling compositor -- has the room shared above
        // and below, so the frame does not sit in the corner.
        let taller = Placement::new(PAGE_WIDTH, PAGE_HEIGHT + 400);
        assert_eq!(taller.origin(), (0.0, 200.0));
        assert_eq!(
            taller.point_in_frame(10.0, 250.0),
            (10.0, 50.0),
            "a point 250 down the area is 50 down the frame, so a click still lands on the \
             pixel that was drawn under it"
        );

        // An area smaller than the frame places it at the top left and clips the rest: the
        // window never invents a layout, and the visible panes keep their coordinates.
        let smaller = Placement::new(640, 400);
        assert_eq!(smaller.origin(), (0.0, 0.0));
        assert_eq!(smaller.point_in_frame(12.0, 34.0), (12.0, 34.0));
    }

    #[test]
    fn the_which_key_panel_follows_the_focused_pane() {
        let frame = Rect::from_size(Size::new(PAGE_WIDTH as u32, PAGE_HEIGHT as u32));
        assert_eq!(
            which_key_margins(PAGE_WIDTH, PAGE_HEIGHT, frame),
            (12, 12),
            "the window at the frame's size keeps the original inset"
        );
        let right = Rect::new(640, 0, Size::new(640, 800));
        assert_eq!(
            which_key_margins(1280, 800, right),
            (652, 12),
            "a split's focused pane moves the panel to that pane's left edge"
        );
        assert_eq!(
            which_key_margins(1804, 1203, frame),
            (274, 214),
            "a bigger window centres the frame, and the panel follows it"
        );
        assert_eq!(
            which_key_margins(640, 400, frame),
            (12, 0),
            "a clipped frame keeps the panel at the one edge that is visible"
        );
    }

    #[test]
    fn a_pane_keeps_the_view_and_rectangle_the_core_stated() {
        let stated = Rect::new(640, 400, Size::new(640, 400));
        let pane = Pane::new(ViewId::new(2), stated, true);
        assert_eq!(pane.view(), ViewId::new(2));
        assert_eq!(pane.rect(), stated);
        assert!(pane.focused());
        assert_eq!(
            pane.frame(),
            None,
            "a pane is blank until its engine paints"
        );
        assert!(!Pane::new(ViewId::new(3), stated, false).focused());
    }

    #[test]
    fn two_window_states_differ_when_the_chrome_or_a_pane_differs() {
        let one = WindowState::new(chrome("Example"), vec![pane(0, 1280, true)]);
        let same = WindowState::new(chrome("Example"), vec![pane(0, 1280, true)]);
        assert_eq!(one, same, "the same facts draw the same window");

        let retitled = WindowState::new(chrome("Example Domain"), vec![pane(0, 1280, true)]);
        assert_ne!(one, retitled, "a title is a change");

        let split = WindowState::new(
            chrome("Example"),
            vec![pane(0, 640, true), pane(640, 640, false)],
        );
        assert_ne!(one, split, "a split is a change: it is another pane");

        let refocused = WindowState::new(chrome("Example"), vec![pane(0, 1280, false)]);
        assert_ne!(one, refocused, "focus that moved is a change");

        let painted = WindowState::new(
            chrome("Example"),
            vec![pane(0, 1280, true).showing(Some(PageFrame::new(
                FrameSerial::new(4),
                Size::new(1280, 800),
            )))],
        );
        assert_ne!(
            one, painted,
            "a page that painted is a change: the window must draw it"
        );
    }

    /// The state the port-contract fixture describes.  It is the one value both
    /// `the_window_state_fixture_is_the_line_this_writer_makes` and the fixture
    /// file name, so the document and the writer cannot drift.
    fn fixture_state() -> WindowState {
        WindowState::new(
            chrome("Example").with_echo(Echo::error("the page failed to load")),
            vec![
                pane(0, 640, true)
                    .with_buffer(Some("b1".to_owned()))
                    .showing(Some(PageFrame::new(
                        FrameSerial::new(9),
                        Size::new(640, 800),
                    ))),
                pane(640, 640, false).with_buffer(Some("b2".to_owned())),
            ],
        )
    }

    #[test]
    fn the_window_state_fixture_is_the_line_this_writer_makes() {
        // The canonical state line `docs/port-contract.md` documents and a port's
        // own tests parse.  It is pinned byte for byte: adding a field to the
        // chrome state or a pane without updating the fixture and the contract
        // fails here, which is what makes the document a contract instead of a
        // description of what the code happened to emit.
        let fixture = std::fs::read_to_string(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../../protocol/fixtures/window-state.jsonl"
        ))
        .expect("the fixture is in the tree");
        let line =
            serde_json::to_string(&WireState::new(&fixture_state())).expect("a state is JSON");
        assert_eq!(
            fixture.trim(),
            line,
            "the window-state fixture must be the line this writer makes"
        );
    }

    #[test]
    fn a_state_line_carries_the_window_state_version() {
        let line = state_line(1);
        assert!(
            line.starts_with(&format!("{{\"version\":{WINDOW_STATE_VERSION},")),
            "the version leads the line: {line}"
        );
        let back = serde_json::from_str::<WireState>(&line)
            .expect("a state line parses")
            .into_state();
        assert_eq!(back, state_at(1));
    }

    #[test]
    fn a_state_of_another_version_is_refused_by_name() {
        let inbox = Inbox::new();
        let mut wire = WireState::new(&state_at(1));
        wire.version = WINDOW_STATE_VERSION + 1;
        let line = serde_json::to_string(&wire).expect("a state is JSON");
        read_states(std::io::Cursor::new(format!("{line}\n")), &inbox, None);
        let Some(Message::Invalid(reason)) = inbox.take() else {
            panic!("a state of another version must be refused");
        };
        assert!(
            reason.contains(&format!("version {}", WINDOW_STATE_VERSION + 1)),
            "the refusal names the version it was given: {reason}"
        );
        assert!(
            reason.contains(&format!("speaks {WINDOW_STATE_VERSION}")),
            "and the version this window speaks: {reason}"
        );
        assert!(inbox.take().is_none(), "and no state reaches the window");
    }

    #[test]
    fn a_state_without_a_version_is_refused() {
        let inbox = Inbox::new();
        let line = state_line(1);
        let without = line.replacen(&format!("\"version\":{WINDOW_STATE_VERSION},"), "", 1);
        assert_ne!(line, without, "the line carried a version to remove");
        read_states(std::io::Cursor::new(format!("{without}\n")), &inbox, None);
        let Some(Message::Invalid(reason)) = inbox.take() else {
            panic!("a state with no version must be refused");
        };
        assert!(
            reason.contains("version"),
            "the refusal names the missing field: {reason}"
        );
    }

    #[test]
    fn an_unknown_field_in_a_state_line_is_ignored() {
        let inbox = Inbox::new();
        let line = state_line(2);
        let extended = line.replacen('{', "{\"from_a_later_window\":true,", 1);
        read_states(std::io::Cursor::new(format!("{extended}\n")), &inbox, None);
        let Some(Message::State(state)) = inbox.take() else {
            panic!("an unknown field must not stop the state");
        };
        assert_eq!(*state, state_at(2));
        assert_eq!(inbox.take(), Some(Message::HostGone));
    }

    #[test]
    fn a_state_crosses_the_pipe_and_comes_back_whole() {
        let state = WindowState::new(
            chrome("Example").with_echo(Echo::error("the page failed to load")),
            vec![
                pane(0, 640, true).showing(Some(PageFrame::new(
                    FrameSerial::new(9),
                    Size::new(640, 800),
                ))),
                pane(640, 640, false),
            ],
        );
        let line = serde_json::to_string(&WireState::new(&state)).expect("a state is JSON");
        let back = serde_json::from_str::<WireState>(&line)
            .expect("what this module wrote, this module reads")
            .into_state();
        assert_eq!(state, back, "the window draws what the host described");
        assert!(
            line.contains("\"role\":\"load\""),
            "a role crosses as its kebab-case name, the one every report prints: {line}"
        );
        assert!(
            line.contains("\"kind\":\"error\""),
            "an echo's kind crosses as its name too: {line}"
        );
        assert!(
            line.contains("\"frame\":{\"serial\":9"),
            "a pane's frame crosses as a serial and a size, never as pixels: {line}"
        );
    }

    #[test]
    fn the_window_finds_the_page_directory_its_host_named() {
        let named = ["--page", "/tmp/pages"].map(str::to_owned);
        assert_eq!(
            page_directory(named.into_iter()),
            Some(PathBuf::from("/tmp/pages"))
        );
        assert_eq!(
            page_directory(std::iter::empty()),
            None,
            "a window started by hand has no page directory, and that is a window"
        );
        assert_eq!(
            page_directory(["--page"].map(str::to_owned).into_iter()),
            None,
            "a flag with nothing after it names nothing"
        );
        assert_eq!(
            page_directory(["--other", "/tmp/x"].map(str::to_owned).into_iter()),
            None
        );
    }

    #[test]
    fn the_pipe_parser_keeps_the_page_area_size() {
        match parse_line("size {\"width\":800,\"height\":600}") {
            Some(WindowLine::Input(WindowInput::Resized { width, height })) => {
                assert_eq!((width, height), (800, 600), "the size names both sides");
            }
            other => panic!("the size line was read as {other:?}"),
        }
        assert!(
            matches!(
                parse_line("size {\"width\":0}"),
                Some(WindowLine::Malformed(_))
            ),
            "a size without both sides is reported, not dropped"
        );
    }

    #[test]
    fn the_pipe_parser_knows_the_words_and_the_events() {
        assert!(
            matches!(parse_line("ready\n"), Some(WindowLine::Ready)),
            "ready is the word the host waits for"
        );
        assert!(
            matches!(parse_line(" closed "), Some(WindowLine::Closed)),
            "a line is trimmed before it is read"
        );
        assert!(
            parse_line("error the toolkit said no").is_none(),
            "a sentence this host does not know is ignored, not fatal"
        );
        let input = PageInput::new(ViewId::new(2), PageEvent::Text("hi".to_owned()));
        let line = format!(
            "input {}",
            serde_json::to_string(&input).expect("a page input is serializable")
        );
        match parse_line(&line) {
            Some(WindowLine::Input(WindowInput::Page(parsed))) => {
                assert_eq!(parsed, input, "the event comes back");
            }
            other => panic!("the input line was read as {other:?}"),
        }
        match parse_line("prompt \"context:reload\"") {
            Some(WindowLine::Input(WindowInput::PromptRow(id))) => {
                assert_eq!(id, "context:reload", "a row click carries the row id");
            }
            other => panic!("the prompt line was read as {other:?}"),
        }
        assert!(
            matches!(
                parse_line("prompt outside"),
                Some(WindowLine::Input(WindowInput::PromptOutside))
            ),
            "an outside click is its own choice"
        );
        match parse_line("prompt.hover \"context:reload\"") {
            Some(WindowLine::Input(WindowInput::PromptHover(id))) => {
                assert_eq!(id, "context:reload", "a hover carries the row id");
            }
            other => panic!("the hover line was read as {other:?}"),
        }
        assert!(
            matches!(parse_line("prompt three"), Some(WindowLine::Malformed(_))),
            "a prompt line without an id is reported, not dropped"
        );
        assert!(
            matches!(
                parse_line("new-tab"),
                Some(WindowLine::Input(WindowInput::NewTab))
            ),
            "the strip's + button is its own chrome input word"
        );
        assert!(
            matches!(
                parse_line("back"),
                Some(WindowLine::Input(WindowInput::Back))
            ),
            "the back history button is its own chrome input word"
        );
        assert!(
            matches!(
                parse_line("forward"),
                Some(WindowLine::Input(WindowInput::Forward))
            ),
            "the forward history button is its own chrome input word"
        );
        match parse_line("tab {\"tab\":3,\"action\":\"activate\"}") {
            Some(WindowLine::Input(WindowInput::TabClick { id, action, .. })) => {
                assert_eq!(id, 3, "a tab click names the core's tab id");
                assert_eq!(
                    action,
                    TabAction::Activate,
                    "a primary click activates the tab"
                );
            }
            other => panic!("the tab line was read as {other:?}"),
        }
        match parse_line("tab {\"tab\":2,\"action\":\"close\"}") {
            Some(WindowLine::Input(WindowInput::TabClick { id, action, .. })) => {
                assert_eq!(id, 2);
                assert_eq!(action, TabAction::Close, "a middle click closes the tab");
            }
            other => panic!("the tab line was read as {other:?}"),
        }
        match parse_line("tab {\"tab\":4,\"action\":\"move\",\"target\":3,\"placement\":\"into\"}")
        {
            Some(WindowLine::Input(WindowInput::TabClick {
                id,
                action,
                target,
                placement,
            })) => {
                assert_eq!(id, 4);
                assert_eq!(action, TabAction::Move);
                assert_eq!(target, Some(3));
                assert_eq!(placement, Some(TabPlacement::Into));
            }
            other => panic!("the tab move line was read as {other:?}"),
        }
        match parse_line(
            "tab {\"tab\":4,\"action\":\"move\",\"target\":null,\"placement\":\"after\"}",
        ) {
            Some(WindowLine::Input(WindowInput::TabClick {
                action,
                target,
                placement,
                ..
            })) => {
                assert_eq!(action, TabAction::Move);
                assert_eq!(target, None, "a null target is the top-level end");
                assert_eq!(placement, Some(TabPlacement::After));
            }
            other => panic!("the root move line was read as {other:?}"),
        }
        assert!(
            matches!(
                parse_line("tab {\"tab\":3,\"action\":\"collapse\"}"),
                Some(WindowLine::Input(WindowInput::TabClick {
                    action: TabAction::Collapse,
                    ..
                }))
            ),
            "a collapse gesture is read"
        );
        assert!(
            matches!(
                parse_line("tab {\"tab\":2,\"action\":\"launch\"}"),
                Some(WindowLine::Malformed(_))
            ),
            "a tab action outside the gesture vocabulary is reported, not dropped"
        );
        assert!(
            matches!(
                parse_line("input {\"kind\":\"teleport\"}"),
                Some(WindowLine::Malformed(_))
            ),
            "an event the host cannot read is reported, not dropped as an unknown word"
        );
    }

    #[test]
    fn a_window_names_the_engine_it_cannot_host() {
        let sentence = not_hostable("chromium");
        assert!(
            sentence.contains("chromium"),
            "the refusal names the engine that was asked for: {sentence}"
        );
        assert!(
            sentence.contains("not an engine this window can host"),
            "the refusal says what the window cannot do: {sentence}"
        );
        assert!(
            sentence.contains("hosts webkit alone"),
            "the refusal names the one engine the window hosts: {sentence}"
        );
        assert!(
            !sentence.contains("  "),
            "the sentence has no run of spaces from a wrapped format string: {sentence}"
        );
    }

    #[test]
    fn a_chrome_only_state_change_does_not_repaint_the_page() {
        let pane = Pane::new(ViewId::new(1), Rect::from_size(Size::new(640, 800)), true);
        assert!(
            !page_needs_redraw(std::slice::from_ref(&pane), std::slice::from_ref(&pane)),
            "the same pane is not a reason to repaint the page"
        );

        let moved = Pane::new(ViewId::new(1), Rect::new(10, 0, Size::new(640, 800)), true);
        assert!(
            page_needs_redraw(std::slice::from_ref(&pane), std::slice::from_ref(&moved)),
            "a pane that moved repaints the page"
        );

        let painted = pane.clone().showing(Some(PageFrame::new(
            FrameSerial::new(7),
            Size::new(640, 800),
        )));
        assert!(
            page_needs_redraw(std::slice::from_ref(&pane), std::slice::from_ref(&painted)),
            "a frame that arrived repaints the page"
        );

        let unfocused = Pane::new(ViewId::new(1), Rect::from_size(Size::new(640, 800)), false);
        assert!(
            page_needs_redraw(
                std::slice::from_ref(&pane),
                std::slice::from_ref(&unfocused)
            ),
            "a focus change repaints the page"
        );
        assert!(
            page_needs_redraw(&[], std::slice::from_ref(&pane)),
            "the first pane repaints the page"
        );
    }
}
