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
//! and writes one [`WindowState`] per line to its stdin.  The window writes exactly two
//! things back:
//!
//! - `ready`, once, after it is on screen.  The host does not accept a session until
//!   this line arrives, so a machine with no display fails with GTK's sentence before
//!   anybody is told to connect (Section 3.5).
//! - `closed`, once, when the user closes the window or types `C-x C-c`.  That is the
//!   clean end from the user's side: the host ends the session, the socket closes, and
//!   the core stops through its own `closed` path.
//!
//! The state crosses as itself rather than as a draw list: the same [`ChromeState`] the
//! bar draws, and the frame's panes as rectangles.  A window cannot draw a mode line from
//! one moment beside panes from another, because one line carries both.
//!
//! # What is on the page area
//!
//! Two things, one under the other: the engine's frame of each view, and the frame's
//! rectangles and focus from the core.  The pixels are the engine's (invariant 1: this
//! window never parses HTML and never draws a page itself) and they arrive through the
//! *page surface* -- one file per view under a directory the host names on the command
//! line -- because the engine paints in the host's process and this window is another
//! one (ADR-043).  The host writes a frame's bytes and then names its serial in the
//! state; this window imports a serial it has not drawn yet into a cairo
//! [`ImageSurface`] and draws it, scaled, into that view's pane (ADR-044).  A pane with
//! no frame yet is the dark rectangle an empty page is, and the focus ring is drawn over
//! the page because it is the one thing the frame says that the page cannot.
//!
//! This is the texture path's first body: the host owns the window's surface and the
//! engine's picture is composited into it, which is what ADR-034 chose `texture` for.  A
//! GPU import -- dma-buf, EGLImage -- is the later half of that task; this one copies the
//! frame through the page cache, which is a bitmap import and not a rendering path.
//!
//! # No browser policy
//!
//! There is no buffer, tab, mode or command type here, no engine call, no Guile, no
//! socket and no path.  The window draws the state it is handed and reports that it was
//! closed; which view is focused and what the mode line says are decided before a state
//! reaches it.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, ExitCode, Stdio};
use std::rc::Rc;
use std::sync::mpsc::{self, RecvTimeoutError, Sender, SyncSender, TryRecvError};
use std::time::Duration;

use gtk::cairo::{Filter, Format, ImageSurface};
use gtk::prelude::*;
use gtk4 as gtk;
use serde::{Deserialize, Serialize};

use navigisto_view::{FrameSerial, Rect, Size, ViewId};

use crate::backend::ChromeError;
use crate::chord::{ChordRecogniser, ChromeCommand, KeyChord};
use crate::native::NativeChrome;
use crate::page::{self, PageFrame, PageSurface};
use crate::repaint::Chrome;
use crate::state::ChromeState;

/// The window's title: the chrome's own, never the page's.
///
/// A page title in the window's decoration would be the chrome deciding which page the
/// window is *about*, and the mode line already says what the page reported -- in the
/// core's words, not the window manager's.
const WINDOW_TITLE: &str = "navigisto";

/// The window program: a binary beside the host (`target/debug/navigisto-window`).
const WINDOW_PROGRAM: &str = "navigisto-window";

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
/// Opening it starts the program and waits for `ready`; showing it writes a state when it
/// differs from the last one written, so an unchanged picture costs no pipe traffic;
/// dropping it closes the program, which is what makes the handle's lifetime the
/// session's.
#[derive(Debug)]
pub struct ChromeWindow {
    child: Child,
    input: RefCell<std::process::ChildStdin>,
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
    /// when its output ends.  It must not block: the host's callback sends on a channel.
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
        let input = child.stdin.take().ok_or_else(|| {
            ChromeError::toolkit_unavailable(
                "the window program was started without a pipe to write to".to_owned(),
            )
        })?;
        let output = child.stdout.take().ok_or_else(|| {
            ChromeError::toolkit_unavailable(
                "the window program was started without a pipe to read".to_owned(),
            )
        })?;
        let (ready, outcome) = mpsc::sync_channel(1);
        let reader = std::thread::Builder::new()
            .name("navigisto-window-reader".to_owned())
            .spawn(move || watch(output, ready, on_close));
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
                input: RefCell::new(input),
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
    /// A state equal to the last one written is not written again: the window's own
    /// `Chrome` dedupes draws, and this dedupes the pipe.  A closed window is not an
    /// error: the close has already told the host to end the session, and a state
    /// produced after it has nowhere to go and nothing to change.
    pub fn show(&self, state: WindowState) {
        if self.last.borrow().as_ref() == Some(&state) {
            return;
        }
        let Ok(line) = serde_json::to_string(&WireState::new(&state)) else {
            return;
        };
        let mut input = self.input.borrow_mut();
        if writeln!(input, "{line}")
            .and_then(|()| input.flush())
            .is_ok()
        {
            *self.last.borrow_mut() = Some(state);
        }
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

/// Read the window program's side of the pipe.
///
/// The first line is the answer to opening; after it, `closed` (or the end of the pipe)
/// means the window is gone, which is the host's cue to end the session.  Other lines are
/// ignored, so a later version of the program can say more without breaking this one.
fn watch(output: ChildStdout, ready: SyncSender<Result<(), String>>, on_close: impl FnOnce()) {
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
            Ok(line) if line.trim() == CLOSED => break,
            Ok(_) => {}
            Err(_) => break,
        }
    }
    on_close();
}

/// One thing the window program can be told, besides a state to draw.
enum Message {
    /// A state to draw.
    State(WindowState),
    /// The host is gone: the pipe ended.
    HostGone,
    /// A line that is not a state; the reason is the parse error.
    Invalid(String),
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
    let mut output = std::io::stdout();
    let pages = page_directory(std::env::args().skip(1));
    if let Err(error) = gtk::init() {
        let _ = writeln!(output, "error {error}");
        let _ = output.flush();
        return ExitCode::FAILURE;
    }
    let main_loop = gtk::glib::MainLoop::new(None, false);
    let closed = Rc::new(Cell::new(false));
    let failure: Rc<RefCell<Option<String>>> = Rc::new(RefCell::new(None));
    let Some((window, mut chrome, panes, area, textures)) =
        build(&closed, &main_loop, pages.as_deref())
    else {
        let _ = writeln!(output, "error the toolkit could not build the window");
        let _ = output.flush();
        return ExitCode::FAILURE;
    };

    let (states, incoming) = mpsc::channel();
    let reader = std::thread::Builder::new()
        .name("navigisto-window-input".to_owned())
        .spawn(move || read_states(states));
    if let Err(error) = reader {
        let _ = writeln!(output, "error the window could not read its host: {error}");
        let _ = output.flush();
        return ExitCode::FAILURE;
    }

    // The window is on screen before it says so: the host treats `ready` as "there is a
    // window", and a window that is still being mapped would be a lie in one direction or
    // the other.
    window.present();
    if writeln!(output, "{READY}")
        .and_then(|()| output.flush())
        .is_err()
    {
        return ExitCode::FAILURE;
    }

    let mut last: Option<WindowState> = None;
    {
        let failure = Rc::clone(&failure);
        let main_loop = main_loop.clone();
        gtk::glib::timeout_add_local(POLL, move || {
            loop {
                match incoming.try_recv() {
                    Ok(Message::State(state)) => {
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
                    Ok(Message::HostGone) => {
                        // Nobody is left to draw for; this is not a user closing a window,
                        // so no `closed` is written.
                        main_loop.quit();
                        return gtk::glib::ControlFlow::Break;
                    }
                    Ok(Message::Invalid(reason)) => {
                        *failure.borrow_mut() = Some(reason);
                        main_loop.quit();
                        return gtk::glib::ControlFlow::Break;
                    }
                    Err(TryRecvError::Empty) => break,
                    Err(TryRecvError::Disconnected) => {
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
        let _ = writeln!(output, "error {reason}");
        let _ = output.flush();
        return ExitCode::FAILURE;
    }
    if closed.get() {
        let _ = writeln!(output, "{CLOSED}");
        let _ = output.flush();
    }
    ExitCode::SUCCESS
}

/// Read one state per line from the host, until the pipe ends.
fn read_states(states: Sender<Message>) {
    let stdin = std::io::stdin();
    for line in stdin.lock().lines() {
        match line {
            Ok(line) if line.trim().is_empty() => {}
            Ok(line) => match serde_json::from_str::<WireState>(&line) {
                Ok(state) => {
                    if states.send(Message::State(state.into_state())).is_err() {
                        return;
                    }
                }
                Err(error) => {
                    let _ = states.send(Message::Invalid(error.to_string()));
                    return;
                }
            },
            Err(_) => break,
        }
    }
    let _ = states.send(Message::HostGone);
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
        keys.connect_key_pressed(move |_controller, key, _code, modifiers| {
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
                // Nothing else in this window listens yet; the page's input path is the
                // engine's and arrives with the composited surface.
                ChromeCommand::Forward => gtk::glib::Propagation::Proceed,
            }
        });
    }
    window.add_controller(keys);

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

/// The page frames this window has imported, one per view.
///
/// A view's page is imported when a state names a serial this window has not drawn yet,
/// and kept until the view goes away: importing is a copy of the whole frame, so doing it
/// per state rather than per draw is what keeps a steady page from being re-read at 60 Hz.
#[derive(Debug)]
struct Textures {
    directory: Option<PathBuf>,
    frames: HashMap<ViewId, Imported>,
}

/// One imported page frame: the serial it is, and the surface it was imported into.
#[derive(Debug)]
struct Imported {
    serial: FrameSerial,
    surface: ImageSurface,
}

impl Textures {
    /// A window with no pages imported yet, reading from `directory` when it has one.
    fn new(directory: Option<PathBuf>) -> Self {
        Self {
            directory,
            frames: HashMap::new(),
        }
    }

    /// Import every pane's frame that is newer than the one already imported.
    ///
    /// It also forgets the frames of views the state no longer has: a destroyed view's
    /// page is a megabyte of pixels nothing will draw again.  A failure is answered as
    /// the one sentence to print and stops the import for this state; the pane keeps the
    /// surface it had (or none), so a broken frame is a blank page and not a closed
    /// window.
    fn refresh(&mut self, panes: &[Pane]) -> Option<String> {
        self.frames
            .retain(|view, _| panes.iter().any(|pane| pane.view == *view));
        let directory = self.directory.as_deref()?;
        for pane in panes {
            let Some(frame) = pane.frame() else {
                continue;
            };
            if self
                .frames
                .get(&pane.view)
                .is_some_and(|imported| imported.serial == frame.serial())
            {
                continue;
            }
            match import(directory, pane.view, frame) {
                Ok(surface) => {
                    self.frames.insert(
                        pane.view,
                        Imported {
                            serial: frame.serial(),
                            surface,
                        },
                    );
                }
                Err(problem) => return Some(problem),
            }
        }
        None
    }

    /// The surface for the frame `pane` is showing, when it has been imported.
    fn get(&self, pane: &Pane) -> Option<&ImageSurface> {
        let frame = pane.frame()?;
        self.frames
            .get(&pane.view)
            .filter(|imported| imported.serial == frame.serial())
            .map(|imported| &imported.surface)
    }
}

/// Read one frame's pixels and import them into a cairo image surface.
///
/// The page's layout is the one [`crate::page`] documents: premultiplied BGRA, four bytes
/// per pixel, rows at `width * 4`.  cairo's `ARGB32` is the same bytes in memory on the
/// little-endian tiers this tree targets (`B`, `G`, `R`, `A`), so an import is a row copy;
/// a big-endian port is the one that would have to swap channels here (M10/M11).
fn import(directory: &Path, view: ViewId, frame: PageFrame) -> Result<ImageSurface, String> {
    let size = frame.size();
    let bytes = page::read(directory, view.get(), size)
        .map_err(|error| format!("{view}'s page could not be read: {error}"))?;
    let width = i32::try_from(size.width).map_err(|_| {
        format!(
            "{view}'s page is {} pixels wide, which is not a surface",
            size.width
        )
    })?;
    let height = i32::try_from(size.height).map_err(|_| {
        format!(
            "{view}'s page is {} pixels tall, which is not a surface",
            size.height
        )
    })?;
    let mut surface = ImageSurface::create(Format::ARgb32, width, height)
        .map_err(|error| format!("{view}'s page could not be imported: {error}"))?;
    let source_stride = size.width as usize * 4;
    let target_stride = surface.stride() as usize;
    {
        let mut pixels = surface
            .data()
            .map_err(|error| format!("{view}'s page could not be written to a surface: {error}"))?;
        for row in 0..size.height as usize {
            let from = row * source_stride;
            let to = row * target_stride;
            // Cairo pads rows to its own alignment; the frame does not.
            let length = source_stride.min(target_stride);
            pixels[to..to + length].copy_from_slice(&bytes[from..from + length]);
        }
    }
    surface.flush();
    Ok(surface)
}

/// Draw the frame's panes on the page area.
///
/// Each pane is the engine's frame, when it has one, scaled into the pane's rectangle;
/// a pane without a frame is the dark surface an empty page is.  Over both goes the
/// frame's border, brighter for the one that has the keyboard.  It draws no text: a
/// pane's mode line belongs to the chrome bar, and the page area is where the engine's
/// pixels go, so anything else here would be chrome drawn twice.
fn draw_page(
    context: &gtk::cairo::Context,
    width: i32,
    height: i32,
    panes: &[Pane],
    textures: &Textures,
) {
    let (width, height) = (f64::from(width), f64::from(height));
    context.set_source_rgb(0.063, 0.067, 0.078);
    context.rectangle(0.0, 0.0, width, height);
    let _ = context.fill();

    for pane in panes {
        let (x, y) = (f64::from(pane.rect.x), f64::from(pane.rect.y));
        let (w, h) = (f64::from(pane.rect.width()), f64::from(pane.rect.height()));
        // Pane coordinates are the core's frame coordinates and the page area is the
        // frame's default size, so no scaling is needed; a rectangle outside the area is
        // clipped by cairo, which is what a frame larger than this window looks like.
        match textures.get(pane) {
            Some(surface) => {
                let _ = context.save();
                context.rectangle(x, y, w, h);
                context.clip();
                let source_width = f64::from(surface.width());
                let source_height = f64::from(surface.height());
                if source_width > 0.0 && source_height > 0.0 {
                    context.translate(x, y);
                    // The engine paints in device pixels and the pane is in points; at a
                    // scale of one they are the same size, and at any other this is the
                    // one place the difference is applied.
                    context.scale(w / source_width, h / source_height);
                    let _ = context.set_source_surface(surface, 0.0, 0.0);
                    context.source().set_filter(Filter::Good);
                    let _ = context.paint();
                }
                let _ = context.restore();
            }
            None => {
                if pane.focused {
                    context.set_source_rgba(1.0, 1.0, 1.0, 0.055);
                    context.rectangle(x, y, w, h);
                    let _ = context.fill();
                }
            }
        }
        context.set_line_width(if pane.focused { 2.0 } else { 1.0 });
        context.set_source_rgba(1.0, 1.0, 1.0, if pane.focused { 0.32 } else { 0.12 });
        context.rectangle(x + 0.5, y + 0.5, w - 1.0, h - 1.0);
        let _ = context.stroke();
    }
}

#[cfg(test)]
mod tests {
    //! The window's values, without a display: what a state means, when it differs, what
    //! crosses the pipe, and how a page becomes a surface.
    //!
    //! The drawing itself needs GTK and a frame, and is checked where a display exists (a
    //! run of `maak window`, and the screenshot that run leaves); what is asserted here is
    //! the part a test can hold still -- a pane keeps the view and rectangle the core
    //! stated, two window states differ exactly when the chrome or a pane differs, a state
    //! comes back from the wire as the state that was sent, and a frame's bytes become the
    //! surface the page area draws (cairo needs no display to import one).

    use std::path::PathBuf;

    use navigisto_view::{FrameSerial, LoadState, Rect, Size, ViewId};

    use super::{Pane, Textures, WindowState, WireState, import, page_directory};
    use crate::page::{PageFrame, PageSurface};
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

    #[test]
    fn a_frames_pixels_become_the_surface_the_page_area_draws() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        // Two pixels: opaque blue (B, G, R, A) then opaque red, which is what CEF's
        // premultiplied BGRA hands over.
        let pixels = [
            255, 0, 0, 255, 0, 0, 255, 255, // blue, red
            0, 255, 0, 255, 255, 255, 255, 255, // green, white
        ];
        let size = Size::new(2, 2);
        pages
            .store(1, size, &pixels)
            .expect("the host can write the page");

        let mut surface = import(
            pages.directory(),
            ViewId::new(1),
            PageFrame::new(FrameSerial::new(3), size),
        )
        .expect("a complete frame imports");
        assert_eq!((surface.width(), surface.height()), (2, 2));
        let data = surface.data().expect("an image surface has its pixels");
        assert_eq!(
            &data[..4],
            &pixels[..4],
            "the first pixel keeps the bytes the engine painted"
        );
        assert_eq!(&data[4..8], &pixels[4..8], "and so does the next one");
    }

    #[test]
    fn a_page_is_imported_once_per_serial_and_forgotten_with_its_view() {
        let pages = PageSurface::create().expect("a temporary directory is creatable");
        let size = Size::new(1, 1);
        pages
            .store(1, size, &[1, 2, 3, 255])
            .expect("the host can write the page");
        let mut textures = Textures::new(Some(pages.directory().to_path_buf()));
        let painted = Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), true)
            .showing(Some(PageFrame::new(FrameSerial::new(5), size)));
        assert!(
            textures.refresh(&[painted]).is_none(),
            "a frame that is there imports"
        );
        assert!(textures.get(&painted).is_some(), "the pane has its surface");

        let blank = Pane::new(ViewId::new(1), Rect::from_size(Size::new(1, 1)), true);
        assert!(
            textures.get(&blank).is_none(),
            "a pane whose frame the state does not name draws nothing"
        );
        assert!(
            textures.refresh(&[]).is_none(),
            "nothing is imported for no panes"
        );
        assert!(
            textures.frames.is_empty(),
            "a view that is gone takes its imported page with it"
        );
    }
}
