// navigisto-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The browser window: the frame the core laid out, the chrome, and nothing else
//! (README.org, Sections 3.3-3.4; ADR-043).
//!
//! Until this module existed the chrome backend could build a window, but no process
//! ever did: `maak demo` printed a mode line and `maak browse` ended when the page
//! settled, because there was nothing on screen for a user to be at.  This module is
//! that window, and it is deliberately the *smallest* thing that can be called one:
//!
//! - a page area, which composites the engine's frame of each view into the rectangle
//!   the core placed it at (`view.show`) and marks the one that has the keyboard
//!   (`view.focus`);
//! - the chrome bar ([`NativeChrome::bar`]), which draws the mode line and the echo
//!   area from the same [`ChromeState`] the crate already had.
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
//! The host starts `navigisto-window` (a binary beside it) with a pipe in each direction
//! and writes one [`WindowState`] per line to its stdin.  The window writes three kinds
//! of line back:
//!
//! - `ready`, once, after it is on screen.  The host does not accept a session until
//!   this line arrives, so a machine with no display fails with GTK's sentence before
//!   anybody is told to connect (Section 3.5).
//! - `closed`, once, when the user closes the window or types `C-x C-c`.  That is the
//!   clean end from the user's side: the host ends the session, the socket closes, and
//!   the core stops through its own `closed` path.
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
//! The page area is also where the page is *used*.  A motion, a click, a wheel notch, a
//! key and the text a key commits are forwarded, addressed to the view under the pointer
//! or the view the core focused, as one [`PageInput`] line per event (ADR-045).  The
//! window does not interpret any of it: no keymap, no mode, no command (invariant 3).
//! The chords its recogniser claims are the chrome's, and every other key is the page's.
//! Coordinates are the frame's own points -- the page area draws the frame without a
//! scale, so they are the pixels a click landed on -- which is what makes a click land on
//! the element the user sees under the pointer.
//!
//! # No browser policy
//!
//! There is no buffer, tab, mode or command type here, no engine call, no Guile, no
//! socket and no path.  The window draws the state it is handed and reports that it was
//! closed; which view is focused and what the mode line says are decided before a state
//! reaches it.

use std::cell::{Cell, RefCell};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, ExitCode, Stdio};
use std::rc::Rc;
use std::sync::Arc;
use std::sync::mpsc::{self, RecvTimeoutError, SyncSender};
use std::time::Duration;

use gtk::prelude::*;
use gtk4 as gtk;
use serde::{Deserialize, Serialize};

use navigisto_view::{
    FrameSerial, KeyEvent, KeyState, Modifiers, Point, PointerButton, PointerEvent, Rect,
    ScrollEvent, Size, ViewId, WheelEvent,
};

use crate::backend::ChromeError;
use crate::chord::{ChordRecogniser, ChromeCommand, KeyChord};
use crate::inbox::{Inbox, Message};
use crate::native::NativeChrome;
use crate::page::{PageFrame, PageSurface};
use crate::page_input::{PageEvent, PageInput};
use crate::repaint::Chrome;
use crate::state::ChromeState;
use crate::state_pipe::StatePipe;
use crate::textures::{Textures, draw_page};

/// The window's title: the chrome's own, never the page's.
///
/// A page title in the window's decoration would be the chrome deciding which page the
/// window is *about*, and the mode line already says what the page reported -- in the
/// core's words, not the window manager's.
pub const WINDOW_TITLE: &str = "navigisto";

/// The window program: a binary beside the host (`target/debug/navigisto-window`).
const WINDOW_PROGRAM: &str = "navigisto-window";

/// The prefix that makes a line on the window's output an input event.
///
/// Every other line is a word (`ready`, `closed`), so the pipe stays readable at both
/// ends: the host reads one line, and a line that is not one of the words is an event it
/// can hand to the engine (ADR-045).
const INPUT_PREFIX: &str = "input ";

/// The argument that names the directory the host's page surfaces live in.
///
/// It travels as an argument and not in every state line: it is one fact for the whole
/// session, and a path repeated at 30 frames a second would be the largest thing on the
/// wire (ADR-044).  A window started without it -- `NAVIGISTO_WINDOW=1 maak demo`, whose
/// engine paints nothing -- draws the frame and no page.
const PAGE_ARGUMENT: &str = "--page";

/// How large the page area is, in logical points.
///
/// It is the frame's default size (`core/navigisto/frame.scm`: 1280 by 800), and it is a
/// constant because the window cannot yet tell the core it was resized: the host has no
/// message for a window-manager resize (the core's `resize-frame!` is the other
/// direction), so a window that let itself be resized would draw panes at coordinates the
/// core no longer means.  A fixed window is the honest one until that conversation
/// exists, and M1's resize path is where it arrives.
const PAGE_WIDTH: i32 = 1280;

/// The page area's height, in logical points: the frame's default height.
const PAGE_HEIGHT: i32 = 800;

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
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pane {
    view: ViewId,
    rect: Rect,
    focused: bool,
    frame: Option<PageFrame>,
}

impl Pane {
    /// The pane showing `view` at `rect`, focused or not, with no frame yet.
    #[must_use]
    pub const fn new(view: ViewId, rect: Rect, focused: bool) -> Self {
        Self {
            view,
            rect,
            focused,
            frame: None,
        }
    }

    /// The pane as the window draws it once the engine has produced `frame`.
    ///
    /// `None` is a pane whose engine has not painted yet, which is what a page that is
    /// still loading looks like; it is also how the host says "the page is blank",
    /// because a frame with no pixels is not a picture (invariant 1).
    #[must_use]
    pub const fn showing(mut self, frame: Option<PageFrame>) -> Self {
        self.frame = frame;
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
}

impl WindowState {
    /// A window showing `chrome` over `panes`.
    #[must_use]
    pub fn new(chrome: ChromeState, panes: Vec<Pane>) -> Self {
        Self { chrome, panes }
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
}

/// A state as it crosses the pipe: the chrome exactly as the bar draws it, and the panes
/// as numbers, because a [`Rect`] belongs to the engine's vocabulary and is not expected to
/// learn a serialisation format for the chrome's sake.
///
/// It is private on purpose.  The wire is an implementation detail of one process talking
/// to another; a caller in this tree uses [`WindowState`] and never the format.
#[derive(Debug, Deserialize, Serialize)]
struct WireState {
    chrome: ChromeState,
    panes: Vec<WirePane>,
}

/// One pane as it crosses the pipe.
///
/// The numbers are the view's id, the rectangle in the frame's points, the focus and the
/// frame the pane is showing -- no pixels: those are in the page surface, and the line
/// that names the serial is what makes them readable (ADR-044).
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
struct WirePane {
    view: u64,
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    focused: bool,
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
            chrome: state.chrome.clone(),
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
                    .showing(pane.frame.map(|frame| {
                        PageFrame::new(
                            FrameSerial::new(frame.serial),
                            Size::new(frame.width, frame.height),
                        )
                    }))
                })
                .collect(),
        )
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
        on_close: impl FnOnce() + Send + 'static,
        on_input: impl Fn(PageInput) + Send + 'static,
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
        let mut child = Command::new(&program)
            .arg(PAGE_ARGUMENT)
            .arg(pages.directory())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .map_err(|error| {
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
        let states = StatePipe::spawn(input).map_err(|error| {
            let _ = child.kill();
            let _ = child.wait();
            ChromeError::toolkit_unavailable(format!(
                "the window program's state writer could not be started: {error}"
            ))
        })?;
        let (ready, outcome) = mpsc::sync_channel(1);
        let reader = std::thread::Builder::new()
            .name("navigisto-window-reader".to_owned())
            .spawn(move || watch(output, ready, on_close, on_input));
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
    /// An input event from the page area.
    Input(PageInput),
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
        _ => line.strip_prefix(INPUT_PREFIX).map(|json| {
            serde_json::from_str(json)
                .map(WindowLine::Input)
                .unwrap_or_else(|error| WindowLine::Malformed(format!("{error}: {json}")))
        }),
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
    on_input: impl Fn(PageInput),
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
            Ok(line) => match parse_line(&line) {
                Some(WindowLine::Closed) => break,
                Some(WindowLine::Input(input)) => on_input(input),
                Some(WindowLine::Malformed(problem)) => eprintln!(
                    "navigisto-host: dropped a page input line it could not read: {problem}"
                ),
                Some(WindowLine::Ready) | None => {}
            },
            Err(_) => break,
        }
    }
    on_close();
}

/// The window's one writer to the host.
///
/// Every line the window says -- `ready`, `closed`, an error and every input event --
/// goes through here, from the thread that owns the GTK loop.  One writer is what makes a
/// line a line: the state reader only reads, and two writers sharing a pipe would
/// eventually put one line's bytes inside another's (ADR-045).  A write that fails is a
/// host that is gone, and the window has nothing to say to a host that is gone.
#[derive(Debug)]
struct Outbox {
    output: RefCell<std::io::Stdout>,
}

impl Outbox {
    /// The process's standard output, flushed line by line.
    fn new() -> Self {
        Self {
            output: RefCell::new(std::io::stdout()),
        }
    }

    /// Write `line` and flush it: the host is reading.
    fn line(&self, line: &str) -> std::io::Result<()> {
        let mut output = self.output.borrow_mut();
        output
            .write_all(format!("{line}\n").as_bytes())
            .and_then(|()| output.flush())
    }

    /// Write one input event, as the line the host reads (ADR-045).
    fn input(&self, input: &PageInput) {
        let Ok(json) = serde_json::to_string(input) else {
            return;
        };
        let _ = self.line(&format!("{INPUT_PREFIX}{json}"));
    }
}

/// The window program: draw the states the host sends, until the user closes it.
///
/// It is the body of the `navigisto-window` binary and it must run on the process's main
/// thread, because that is the thread GTK initialises on and the one it insists on.  It
/// writes `ready` when the window is on screen, `closed` when the user closed it, and an
/// `error …` line when it cannot start; anything the host should know is on that pipe, and
/// everything a person should know is in the window.
#[must_use]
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
    let Some((window, mut chrome, panes, area, textures)) =
        build(&closed, &main_loop, pages.as_deref(), Rc::clone(&outbox))
    else {
        let _ = outbox.line("error the toolkit could not build the window");
        return ExitCode::FAILURE;
    };

    let inbox = Arc::new(Inbox::new());
    let reader_inbox = Arc::clone(&inbox);
    let reader = std::thread::Builder::new()
        .name("navigisto-window-input".to_owned())
        .spawn(move || {
            // The guard ends the window even if this thread stops without saying so: a
            // reader that panicked used to close the channel, and the window must not
            // go on drawing a stale picture because its only reader died.
            let _gone = ReportGone(Arc::clone(&reader_inbox));
            let stdin = std::io::stdin();
            read_states(stdin.lock(), &reader_inbox);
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

    let mut last: Option<WindowState> = None;
    {
        let failure = Rc::clone(&failure);
        let main_loop = main_loop.clone();
        gtk::glib::timeout_add_local(POLL, move || {
            if let Some(message) = inbox.take() {
                match message {
                    Message::State(state) => {
                        if last.as_ref() != Some(&state) {
                            // The chrome has its own diff; this one keeps the panes from
                            // causing a redraw of a page nothing moved on.
                            let _ = chrome.update(state.chrome.clone());
                            if let Some(problem) = textures.borrow_mut().refresh(&state.panes) {
                                // The state still draws: a page that could not be
                                // imported is an empty pane, not a window that should
                                // stop being one.  stderr is the only channel that
                                // neither ends the session nor rides the state pipe.
                                eprintln!("{WINDOW_TITLE}: {problem}");
                            }
                            *panes.borrow_mut() = state.panes.clone();
                            last = Some(state);
                            area.queue_draw();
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
fn read_states<R: BufRead>(lines: R, inbox: &Inbox) {
    for line in lines.lines() {
        match line {
            Ok(line) if line.trim().is_empty() => {}
            Ok(line) => match serde_json::from_str::<WireState>(&line) {
                Ok(state) => inbox.offer(Message::State(state.into_state())),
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

/// What [`build`] answers: the window, its chrome, its panes, the drawing area and the
/// imported page frames.
type Built = (
    gtk::Window,
    Chrome<NativeChrome>,
    Rc<RefCell<Vec<Pane>>>,
    gtk::DrawingArea,
    Rc<RefCell<Textures>>,
);

/// Build the window and its widgets on the thread that initialised GTK.
///
/// The close paths -- the window manager's close request and `C-x C-c` through the
/// recogniser of [`crate::chord`] -- set `closed` and stop the loop; the caller writes
/// `closed` on the pipe once the loop has ended.  `pages` is the directory the host named
/// on the command line (ADR-044), or `None` for a window whose engine paints nothing.
fn build(
    closed: &Rc<Cell<bool>>,
    main_loop: &gtk::glib::MainLoop,
    pages: Option<&Path>,
    outbox: Rc<Outbox>,
) -> Option<Built> {
    let bar = NativeChrome::bar().ok()?;

    let window = gtk::Window::new();
    window.set_title(Some(WINDOW_TITLE));
    window.set_resizable(false);

    let area = gtk::DrawingArea::new();
    area.set_size_request(PAGE_WIDTH, PAGE_HEIGHT);
    area.set_vexpand(true);
    area.set_hexpand(true);

    let panes: Rc<RefCell<Vec<Pane>>> = Rc::new(RefCell::new(Vec::new()));
    let textures = Rc::new(RefCell::new(Textures::new(pages.map(Path::to_path_buf))));
    {
        let panes = Rc::clone(&panes);
        let textures = Rc::clone(&textures);
        area.set_draw_func(move |_area, context, width, height| {
            draw_page(context, width, height, &panes.borrow(), &textures.borrow());
        });
    }

    let column = gtk::Box::new(gtk::Orientation::Vertical, 0);
    column.append(&area);
    column.append(bar.column());
    window.set_child(Some(&column));

    let keys = gtk::EventControllerKey::new();
    {
        let window = window.clone();
        let closed = Rc::clone(closed);
        let main_loop = main_loop.clone();
        let recogniser = RefCell::new(ChordRecogniser::new());
        let pressed_panes = Rc::clone(&panes);
        let pressed_outbox = Rc::clone(&outbox);
        // The keys the page has been told are down, each as its hardware code, its keyval
        // and the view it went to.  A set and not one key: a chord such as shift and a
        // letter presses two, and each has a release the page that saw the press must see
        // -- a key-up nobody sent is a modifier the page thinks is still held, and a
        // key-up to the wrong view leaves that view's modifier stuck (ADR-045).  The
        // *code* is what identifies a physical key: Shift+h goes down as `H` and comes up
        // as `h` once shift is released, and matching by keyval would lose that release.
        let held: Rc<RefCell<Vec<(u32, gtk::gdk::Key, ViewId)>>> =
            Rc::new(RefCell::new(Vec::new()));
        let down = Rc::clone(&held);
        keys.connect_key_pressed(move |_controller, key, code, modifiers| {
            let chord = chord_of(key, modifiers);
            match recogniser.borrow_mut().feed(chord) {
                ChromeCommand::Quit => {
                    closed.set(true);
                    window.close();
                    main_loop.quit();
                    gtk::glib::Propagation::Stop
                }
                // The prefix is the chrome's half of the sequence: it is neither a command
                // nor a page key, so it stops here (M0-08's table; M1-03's router takes
                // this over).
                ChromeCommand::Prefix => gtk::glib::Propagation::Stop,
                ChromeCommand::Forward => {
                    // The page's key: the view the key went down in, or the focused one for
                    // a new key.  Invariant 3 says an unbound key goes to the engine without
                    // asking the core again, and a repeat keeps the view its press went to
                    // even if the core moved focus while it was held (ADR-045).
                    let mut down = down.borrow_mut();
                    let focused = focused_view(&pressed_panes.borrow());
                    if let Some((view, repeat)) = key_target(&down, focused, code, key) {
                        if !repeat {
                            down.push((code, key, view));
                        }
                        drop(down);
                        send_key(&pressed_outbox, view, key, code, modifiers, repeat);
                    }
                    gtk::glib::Propagation::Stop
                }
            }
        });
        let outbox = Rc::clone(&outbox);
        // gtk4-rs 0.11 wraps `key-pressed` and not `key-released`, while the toolkit has
        // emitted the release since 4.0: the signal is connected by name so that a key-up
        // reaches the page on the version this tree targets (GTK 4.18; ADR-045).
        keys.connect_local("key-released", false, move |values| {
            let key = values.get(1)?.get::<gtk::gdk::Key>().ok()?;
            let code = values.get(2)?.get::<u32>().ok()?;
            let modifiers = values.get(3)?.get::<gtk::gdk::ModifierType>().ok()?;
            // The view that got the press, not the one focused now: the core may have
            // moved focus while the key was held (ADR-045).
            let pressed_on = {
                let mut held = held.borrow_mut();
                held_index(&held, code, key).map(|index| held.remove(index).2)
            };
            if let Some(view) = pressed_on {
                send_key_up(&outbox, view, key, code, modifiers);
            }
            None
        });
    }
    window.add_controller(keys);

    // Where the pointer is, and which view it is over: wheel events have no coordinates of
    // their own, so the page the wheel turns is the page the pointer last entered.
    let hovered: Rc<RefCell<Option<(ViewId, Point)>>> = Rc::new(RefCell::new(None));
    {
        let motion = gtk::EventControllerMotion::new();
        let motion_panes = Rc::clone(&panes);
        let motion_outbox = Rc::clone(&outbox);
        let over = Rc::clone(&hovered);
        motion.connect_motion(move |controller, x, y| {
            let modifiers = page_modifiers(controller.current_event_state());
            let mut over = over.borrow_mut();
            match pane_at(&motion_panes.borrow(), x, y) {
                Some((view, point)) => {
                    if over.as_ref().map(|(seen, _)| *seen) != Some(view) {
                        if let Some((old, old_point)) = over.take() {
                            motion_outbox.input(&PageInput::new(
                                old,
                                PageEvent::Pointer(
                                    PointerEvent::left(old_point).with_modifiers(modifiers),
                                ),
                            ));
                        }
                        motion_outbox.input(&PageInput::new(
                            view,
                            PageEvent::Pointer(
                                PointerEvent::entered(point).with_modifiers(modifiers),
                            ),
                        ));
                    }
                    motion_outbox.input(&PageInput::new(
                        view,
                        PageEvent::Pointer(PointerEvent::moved(point).with_modifiers(modifiers)),
                    ));
                    *over = Some((view, point));
                }
                None => {
                    if let Some((old, old_point)) = over.take() {
                        motion_outbox.input(&PageInput::new(
                            old,
                            PageEvent::Pointer(
                                PointerEvent::left(old_point).with_modifiers(modifiers),
                            ),
                        ));
                    }
                }
            }
        });
        let outbox = Rc::clone(&outbox);
        let over = Rc::clone(&hovered);
        motion.connect_leave(move |_controller| {
            if let Some((old, old_point)) = over.borrow_mut().take() {
                outbox.input(&PageInput::new(
                    old,
                    PageEvent::Pointer(PointerEvent::left(old_point)),
                ));
            }
        });
        area.add_controller(motion);
    }

    {
        let panes = Rc::clone(&panes);
        let outbox = Rc::clone(&outbox);
        // Which view the button that is down belongs to: a release can happen outside the
        // pane it was pressed in, and the page that got the press must get the release.
        let pressed: Rc<RefCell<Option<ViewId>>> = Rc::new(RefCell::new(None));
        let clicks = gtk::GestureClick::new();
        // Every button, including the back and forward ones: a page may ask for them.
        clicks.set_button(0);
        let click_panes = Rc::clone(&panes);
        let click_outbox = Rc::clone(&outbox);
        let held = Rc::clone(&pressed);
        clicks.connect_pressed(move |gesture, _presses, x, y| {
            let Some(button) = pointer_button(gesture.current_button()) else {
                return;
            };
            let Some((view, point)) = pane_at(&click_panes.borrow(), x, y) else {
                return;
            };
            *held.borrow_mut() = Some(view);
            let modifiers = page_modifiers(gesture.current_event_state());
            click_outbox.input(&PageInput::new(
                view,
                PageEvent::Pointer(PointerEvent::pressed(point, button).with_modifiers(modifiers)),
            ));
        });
        let panes = Rc::clone(&panes);
        let outbox = Rc::clone(&outbox);
        clicks.connect_released(move |gesture, _presses, x, y| {
            let Some(button) = pointer_button(gesture.current_button()) else {
                return;
            };
            let Some(view) = pressed.borrow_mut().take() else {
                return;
            };
            let point = pane_point(&panes.borrow(), view, x, y);
            let modifiers = page_modifiers(gesture.current_event_state());
            outbox.input(&PageInput::new(
                view,
                PageEvent::Pointer(PointerEvent::released(point, button).with_modifiers(modifiers)),
            ));
        });
        area.add_controller(clicks);
    }

    {
        let panes = Rc::clone(&panes);
        let outbox = Rc::clone(&outbox);
        let over = Rc::clone(&hovered);
        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::BOTH_AXES);
        scroll.connect_scroll(move |controller, dx, dy| {
            let Some(view) = over
                .borrow()
                .as_ref()
                .map(|(view, _)| *view)
                .or_else(|| focused_view(&panes.borrow()))
            else {
                return gtk::glib::Propagation::Proceed;
            };
            // A wheel turns in notches and a trackpad in points: the contract has one
            // event of each shape, and the toolkit says which one it reported (ADR-045).
            match controller.unit() {
                gtk::gdk::ScrollUnit::Wheel => {
                    let (dx, dy) = (dx.round() as i32, dy.round() as i32);
                    if dx != 0 || dy != 0 {
                        let modifiers = page_modifiers(controller.current_event_state());
                        outbox.input(&PageInput::new(
                            view,
                            PageEvent::Wheel(WheelEvent::new(dx, dy).with_modifiers(modifiers)),
                        ));
                    }
                }
                _ => {
                    if dx != 0.0 || dy != 0.0 {
                        outbox.input(&PageInput::new(
                            view,
                            PageEvent::Scroll(ScrollEvent::changed(dx, dy)),
                        ));
                    }
                }
            }
            gtk::glib::Propagation::Stop
        });
        area.add_controller(scroll);
    }

    {
        let closed = Rc::clone(closed);
        let main_loop = main_loop.clone();
        window.connect_close_request(move |_window| {
            closed.set(true);
            main_loop.quit();
            gtk::glib::Propagation::Proceed
        });
    }

    Some((window, Chrome::new(bar), panes, area, textures))
}

/// Read a toolkit key as the chrome's chord vocabulary.
///
/// It is the smallest mapping that lets `C-x C-c` work: a control chord with a character,
/// a plain character, the cancel key, and everything else as [`KeyChord::Other`] (which
/// would go to the page -- invariant 3 keeps the chrome out of the unbound-key path).
fn chord_of(key: gtk::gdk::Key, modifiers: gtk::gdk::ModifierType) -> KeyChord {
    if key == gtk::gdk::Key::Escape {
        return KeyChord::Escape;
    }
    let Some(character) = key.to_unicode() else {
        return KeyChord::Other;
    };
    if modifiers.contains(gtk::gdk::ModifierType::CONTROL_MASK) {
        KeyChord::Control(character)
    } else if modifiers.is_empty() {
        KeyChord::Unmodified(character)
    } else {
        KeyChord::Other
    }
}

/// The pane the core says has the keyboard, if it has said one.
fn focused_view(panes: &[Pane]) -> Option<ViewId> {
    panes.iter().find(|pane| pane.focused).map(Pane::view)
}

/// The pane at `(x, y)` in the page area, and that point in the view's own coordinates.
///
/// The page area draws the frame's rectangles without a scale, so the toolkit's point is
/// the frame's point: a pane's rectangle is its hit area and a click lands on the pixel
/// that was drawn under it (ADR-045).  The point is the view's own -- the pane's origin
/// subtracted -- because that is the coordinate space the engine's input contract uses.
fn pane_at(panes: &[Pane], x: f64, y: f64) -> Option<(ViewId, Point)> {
    let (x, y) = (x.floor(), y.floor());
    panes.iter().find_map(|pane| {
        let rect = pane.rect;
        let (left, top) = (f64::from(rect.x), f64::from(rect.y));
        let (right, bottom) = (
            left + f64::from(rect.width()),
            top + f64::from(rect.height()),
        );
        (x >= left && y >= top && x < right && y < bottom)
            .then(|| (pane.view, Point::new((x - left) as i32, (y - top) as i32)))
    })
}

/// The point inside `view`'s pane nearest to `(x, y)`.
///
/// A release can happen outside the pane its press was in -- a selection dragged past the
/// edge is the common one -- and the page that received the press must receive the
/// release, so the coordinate is clamped into the pane instead of dropped.
fn pane_point(panes: &[Pane], view: ViewId, x: f64, y: f64) -> Point {
    let Some(pane) = panes.iter().find(|pane| pane.view == view) else {
        return Point::ORIGIN;
    };
    let rect = pane.rect;
    let clamp = |value: f64, origin: i32, length: u32| {
        (value.floor() - f64::from(origin)).clamp(0.0, f64::from(length.saturating_sub(1))) as i32
    };
    Point::new(
        clamp(x, rect.x, rect.width()),
        clamp(y, rect.y, rect.height()),
    )
}

/// Which of the contract's buttons a toolkit button is, when it is one the page knows.
fn pointer_button(button: u32) -> Option<PointerButton> {
    match button {
        1 => Some(PointerButton::Primary),
        2 => Some(PointerButton::Middle),
        3 => Some(PointerButton::Secondary),
        8 => Some(PointerButton::Back),
        9 => Some(PointerButton::Forward),
        _ => None,
    }
}

/// The contract's four modifier flags, from the toolkit's mask.
fn page_modifiers(modifiers: gtk::gdk::ModifierType) -> Modifiers {
    use gtk::gdk::ModifierType as Gdk;
    Modifiers {
        shift: modifiers.contains(Gdk::SHIFT_MASK),
        control: modifiers.contains(Gdk::CONTROL_MASK),
        alt: modifiers.contains(Gdk::ALT_MASK),
        logo: modifiers.contains(Gdk::SUPER_MASK) || modifiers.contains(Gdk::META_MASK),
    }
}

/// Read a toolkit key as the name the engine's input contract uses.
///
/// The names are the ones the Chromium adapter maps to key codes (ADR-045): `Return`,
/// `Tab`, `Backspace`, `Escape`, `Delete`, the arrows, `Home`, `End`, `PageUp`,
/// `PageDown`, the three modifiers and `F1`-`F24`.  Any other key is named by the
/// character it types (`!` for shift-1, `a` for a letter), and the adapter maps an
/// alphanumeric to its key code and carries the rest as text: a page sees typed
/// punctuation as text, which is what typing it means.  A key with neither a name nor a
/// character has no page event.
fn page_key(key: gtk::gdk::Key) -> Option<String> {
    let special = match key {
        gtk::gdk::Key::Return | gtk::gdk::Key::KP_Enter => Some("Return"),
        gtk::gdk::Key::Tab | gtk::gdk::Key::ISO_Left_Tab => Some("Tab"),
        gtk::gdk::Key::BackSpace => Some("Backspace"),
        gtk::gdk::Key::Escape => Some("Escape"),
        gtk::gdk::Key::Delete => Some("Delete"),
        gtk::gdk::Key::Left => Some("Left"),
        gtk::gdk::Key::Up => Some("Up"),
        gtk::gdk::Key::Right => Some("Right"),
        gtk::gdk::Key::Down => Some("Down"),
        gtk::gdk::Key::Home => Some("Home"),
        gtk::gdk::Key::End => Some("End"),
        gtk::gdk::Key::Page_Up => Some("PageUp"),
        gtk::gdk::Key::Page_Down => Some("PageDown"),
        gtk::gdk::Key::Shift_L | gtk::gdk::Key::Shift_R => Some("Shift"),
        gtk::gdk::Key::Control_L | gtk::gdk::Key::Control_R => Some("Control"),
        gtk::gdk::Key::Alt_L | gtk::gdk::Key::Alt_R => Some("Alt"),
        _ => None,
    };
    if let Some(name) = special {
        return Some(name.to_owned());
    }
    if let Some(name) = key.name().filter(|name| is_function_key(name)) {
        return Some(name.to_string());
    }
    let character = key.to_unicode()?;
    if character.is_control() {
        return None;
    }
    Some(character.to_string())
}

/// Whether `name` is `F1` through `F24`, the function keys an engine maps by number.
fn is_function_key(name: &str) -> bool {
    name.strip_prefix('F').is_some_and(|number| {
        number
            .parse::<u8>()
            .is_ok_and(|number| (1..=24).contains(&number))
    })
}

/// The text a key press commits, when it commits any.
///
/// A shortcut is not text: with control, alt or logo held the key belongs to the page's
/// commands and not to its fields.  Shift *is* text -- it is how `!` is typed -- and the
/// character comes from the layout (`to_unicode`), so a dead key commits nothing until
/// the input method completes it (ADR-045 records IME as the next task's).
fn page_text(key: gtk::gdk::Key, modifiers: Modifiers) -> Option<String> {
    if modifiers.control || modifiers.alt || modifiers.logo {
        return None;
    }
    let character = key.to_unicode()?;
    if character.is_control() {
        return None;
    }
    Some(character.to_string())
}

/// Send a key press, and the text it commits, to `view`.
fn send_key(
    outbox: &Outbox,
    view: ViewId,
    key: gtk::gdk::Key,
    code: u32,
    modifiers: gtk::gdk::ModifierType,
    repeat: bool,
) {
    let modifiers = page_modifiers(modifiers);
    if let Some(name) = page_key(key) {
        let event = KeyEvent {
            key: name,
            state: KeyState::Pressed,
            repeat,
            modifiers,
            native_code: hardware_code(code),
        };
        outbox.input(&PageInput::new(view, PageEvent::Key(event)));
    }
    if let Some(text) = page_text(key, modifiers) {
        outbox.input(&PageInput::new(view, PageEvent::Text(text)));
    }
}

/// Send the release of a key the page was told was down.
fn send_key_up(
    outbox: &Outbox,
    view: ViewId,
    key: gtk::gdk::Key,
    code: u32,
    modifiers: gtk::gdk::ModifierType,
) {
    if let Some(name) = page_key(key) {
        let event = KeyEvent {
            key: name,
            state: KeyState::Released,
            repeat: false,
            modifiers: page_modifiers(modifiers),
            native_code: hardware_code(code),
        };
        outbox.input(&PageInput::new(view, PageEvent::Key(event)));
    }
}

/// The entry in `held` for the physical key the toolkit is reporting, when it is down.
///
/// The hardware code is the key's identity; the keyval is only the fallback for a toolkit
/// that reports no code.  A shifted letter's keyval changes when shift is released
/// (`H` becomes `h`), while its code does not, so a release matches the press it belongs
/// to (ADR-045).
fn held_index(
    held: &[(u32, gtk::gdk::Key, ViewId)],
    code: u32,
    key: gtk::gdk::Key,
) -> Option<usize> {
    held.iter().position(|(down_code, down_key, _)| {
        if code == 0 {
            *down_key == key
        } else {
            *down_code == code
        }
    })
}

/// Where a pressed key goes: the view that already has it down, and whether this event is
/// a repeat, or the focused view for a key nobody has down yet.
///
/// A key's down, its repeats and its up are one gesture, so they belong to one page even
/// when the core moves the keyboard's focus between them; this is the same rule as the
/// release's (ADR-045).
fn key_target(
    held: &[(u32, gtk::gdk::Key, ViewId)],
    focused: Option<ViewId>,
    code: u32,
    key: gtk::gdk::Key,
) -> Option<(ViewId, bool)> {
    match held_index(held, code, key) {
        Some(index) => Some((held[index].2, true)),
        None => focused.map(|view| (view, false)),
    }
}

/// The toolkit's hardware key code, when it gave one.
///
/// A key event's name says what the key types; this code says which physical key it was,
/// which is what a page's `KeyboardEvent.code` is derived from.  GTK reports zero when it
/// has no code, and that is `None`, not a code (ADR-045).
const fn hardware_code(code: u32) -> Option<u32> {
    if code == 0 { None } else { Some(code) }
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

#[cfg(test)]
mod tests {
    //! The window's values, without a display: what a state means, when it differs, what
    //! crosses the pipe, and how a page becomes a surface.
    //!
    //! The drawing itself needs GTK and a frame, and is checked where a display exists (a
    //! run of `maak window`, the screenshot that run leaves, and `tests/windowed.rs`, which
    //! drives a real window through the resize race and reads its pixels); what is asserted
    //! here is the part a test can hold still -- a pane keeps the view and rectangle the
    //! core stated, two window states differ exactly when the chrome or a pane differs, a
    //! state comes back from the wire as the state that was sent, and the reader leaves
    //! the newest state and then the end.

    use std::path::PathBuf;

    use navigisto_view::{
        FrameSerial, LoadState, Modifiers, Point, PointerButton, Rect, Size, ViewId,
    };

    use gtk4::gdk;

    use super::{
        Pane, ReportGone, WindowLine, WindowState, WireState, held_index, key_target,
        page_directory, page_key, page_modifiers, page_text, pane_at, pane_point, parse_line,
        pointer_button, read_states,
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
        read_states(std::io::Cursor::new(input), &inbox);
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
        inbox.offer(Message::State(state_at(5)));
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
        read_states(std::io::Cursor::new(input), &inbox);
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

    /// One view's pane, at `(x, y)` sized `width` by `height`.
    fn one_pane(x: i32, y: i32, width: u32, height: u32) -> Pane {
        Pane::new(
            ViewId::new(1),
            Rect::new(x, y, Size::new(width, height)),
            true,
        )
    }

    #[test]
    fn a_pane_is_hit_where_it_is_drawn() {
        let panes = [one_pane(10, 20, 100, 50)];
        assert_eq!(
            pane_at(&panes, 15.9, 25.2),
            Some((ViewId::new(1), Point::new(5, 5))),
            "the point is the view's own, not the frame's"
        );
        assert_eq!(
            pane_at(&panes, 10.0, 20.0),
            Some((ViewId::new(1), Point::ORIGIN)),
            "the top-left corner belongs to the pane"
        );
        assert_eq!(pane_at(&panes, 9.0, 25.0), None, "left of it is outside");
        assert_eq!(
            pane_at(&panes, 110.0, 25.0),
            None,
            "the right edge is the next pixel, which is outside"
        );
        assert_eq!(pane_at(&panes, 15.0, 70.0), None, "below it is outside");
    }

    #[test]
    fn a_release_outside_its_pane_is_clamped_into_it() {
        let panes = [one_pane(10, 20, 100, 50)];
        assert_eq!(
            pane_point(&panes, ViewId::new(1), 0.0, 0.0),
            Point::ORIGIN,
            "a release above and left is the pane's own origin"
        );
        assert_eq!(
            pane_point(&panes, ViewId::new(1), 500.0, 500.0),
            Point::new(99, 49),
            "a release below and right is its last pixel"
        );
        assert_eq!(
            pane_point(&panes, ViewId::new(9), 500.0, 500.0),
            Point::ORIGIN,
            "a view that is gone has no point to answer"
        );
    }

    #[test]
    fn toolkit_buttons_are_the_contracts_five() {
        assert_eq!(pointer_button(1), Some(PointerButton::Primary));
        assert_eq!(pointer_button(2), Some(PointerButton::Middle));
        assert_eq!(pointer_button(3), Some(PointerButton::Secondary));
        assert_eq!(pointer_button(8), Some(PointerButton::Back));
        assert_eq!(pointer_button(9), Some(PointerButton::Forward));
        assert_eq!(pointer_button(4), None, "scrolling is not a button");
    }

    #[test]
    fn a_key_is_named_by_its_key_and_not_its_shift() {
        assert_eq!(page_key(gdk::Key::a).as_deref(), Some("a"));
        assert_eq!(
            page_key(gdk::Key::A).as_deref(),
            Some("A"),
            "a capital is named by the character it types, and its key code is the letter's"
        );
        assert_eq!(
            page_key(gdk::Key::exclam).as_deref(),
            Some("!"),
            "shift-1 is named by the character it types"
        );
        assert_eq!(page_key(gdk::Key::Return).as_deref(), Some("Return"));
        assert_eq!(page_key(gdk::Key::Page_Down).as_deref(), Some("PageDown"));
        assert_eq!(page_key(gdk::Key::F5).as_deref(), Some("F5"));
        assert_eq!(page_key(gdk::Key::Shift_L).as_deref(), Some("Shift"));
        assert_eq!(
            page_key(gdk::Key::VoidSymbol),
            None,
            "a key with neither a name nor a character is not the page's"
        );
    }

    #[test]
    fn text_is_what_the_key_types_and_a_shortcut_types_nothing() {
        assert_eq!(
            page_text(gdk::Key::A, Modifiers::new().with_shift()).as_deref(),
            Some("A"),
            "shift is how a capital is typed"
        );
        assert_eq!(
            page_text(gdk::Key::exclam, Modifiers::new().with_shift()).as_deref(),
            Some("!"),
            "the character is the layout's, not the key's"
        );
        assert_eq!(
            page_text(gdk::Key::a, Modifiers::new().with_control()),
            None,
            "control-a is a command, not an a"
        );
        assert_eq!(
            page_text(gdk::Key::Return, Modifiers::NONE),
            None,
            "Return is a key, and a field's newline is the page's decision"
        );
        assert_eq!(
            page_text(gdk::Key::space, Modifiers::NONE).as_deref(),
            Some(" "),
            "a space is text"
        );
    }

    #[test]
    fn the_modifier_mask_keeps_its_four_flags() {
        use gdk::ModifierType as Gdk;
        assert_eq!(
            page_modifiers(Gdk::SHIFT_MASK | Gdk::CONTROL_MASK | Gdk::SUPER_MASK | Gdk::ALT_MASK),
            Modifiers {
                shift: true,
                control: true,
                alt: true,
                logo: true,
            }
        );
        assert_eq!(page_modifiers(Gdk::empty()), Modifiers::NONE);
    }

    #[test]
    fn a_repeat_keeps_the_view_that_got_the_press() {
        use gtk4::gdk::Key;

        let first = ViewId::new(1);
        let second = ViewId::new(2);
        let held = [(43, Key::a, first)];
        assert_eq!(
            key_target(&held, Some(second), 43, Key::a),
            Some((first, true)),
            "a key that is down stays with the pane that saw it go down, even after C-x o"
        );
        assert_eq!(
            key_target(&held, Some(second), 56, Key::b),
            Some((second, false)),
            "a new key goes to the pane that has the keyboard now"
        );
        assert_eq!(
            key_target(&[], None, 43, Key::a),
            None,
            "with no focus and no press there is no page to send a key to"
        );
    }

    #[test]
    fn a_shifted_key_is_released_by_its_hardware_code() {
        use gtk4::gdk::Key;

        // Shift+h is `H` at the press and `h` at the release once shift is let go: one
        // physical key, so the release must find the entry the press left (ADR-045).
        let held = [(43, Key::H, ViewId::new(1))];
        assert_eq!(held_index(&held, 43, Key::h), Some(0));
        assert_eq!(
            key_target(&held, Some(ViewId::new(2)), 43, Key::h),
            Some((ViewId::new(1), true)),
            "the repeat of a shifted key belongs to the same pane"
        );
        // A toolkit with no hardware code falls back to the keyval, which is all it has.
        assert_eq!(held_index(&held, 0, Key::h), None);
        assert_eq!(
            held_index(&[(0, Key::h, ViewId::new(1))], 0, Key::h),
            Some(0)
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
            Some(WindowLine::Input(parsed)) => assert_eq!(parsed, input, "the event comes back"),
            other => panic!("the input line was read as {other:?}"),
        }
        assert!(
            matches!(
                parse_line("input {\"kind\":\"teleport\"}"),
                Some(WindowLine::Malformed(_))
            ),
            "an event the host cannot read is reported, not dropped as an unknown word"
        );
    }
}
