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
//! - a page area, which draws the rectangles the core placed its views at
//!   (`view.show`) and marks the one that has the keyboard (`view.focus`);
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
//! # What is on the page area, and what is not
//!
//! It shows the *frame*: the panes and their focus, which are core state.  It does not
//! show page content, because there is no page content to show yet: the engine's frames
//! carry no pixels by design (invariant 1; `navigisto_view::Frame` says why), and
//! compositing CEF's off-screen frames into a surface is the texture backend's body,
//! which ADR-034 schedules after this window.  The rectangles this module draws are the
//! ones those frames will land in, so the compositing task changes the *filling* of a
//! pane and not the window around it.  That decision, and why a window with an empty
//! page is worth shipping before the first pixel arrives, is ADR-043.
//!
//! # No browser policy
//!
//! There is no buffer, tab, mode or command type here, no engine call, no Guile, no
//! socket and no path.  The window draws the state it is handed and reports that it was
//! closed; which view is focused and what the mode line says are decided before a state
//! reaches it.

use std::cell::{Cell, RefCell};
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdout, Command, ExitCode, Stdio};
use std::rc::Rc;
use std::sync::mpsc::{self, RecvTimeoutError, Sender, SyncSender, TryRecvError};
use std::time::Duration;

use gtk::prelude::*;
use gtk4 as gtk;
use serde::{Deserialize, Serialize};

use navigisto_view::{Rect, Size};

use crate::backend::ChromeError;
use crate::chord::{ChordRecogniser, ChromeCommand, KeyChord};
use crate::native::NativeChrome;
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

/// One pane of the frame, as the window draws it: where the core put the view and whether
/// it has the keyboard.
///
/// The rectangle is in the frame's own logical points, the same space `view.show` carries
/// and the same space the page area is sized in, so drawing it is a copy and not a
/// conversion.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Pane {
    rect: Rect,
    focused: bool,
}

impl Pane {
    /// The pane at `rect`, focused or not.
    #[must_use]
    pub const fn new(rect: Rect, focused: bool) -> Self {
        Self { rect, focused }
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
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
struct WirePane {
    x: i32,
    y: i32,
    width: u32,
    height: u32,
    focused: bool,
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
                    x: pane.rect.x,
                    y: pane.rect.y,
                    width: pane.rect.width(),
                    height: pane.rect.height(),
                    focused: pane.focused,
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
                        Rect::new(pane.x, pane.y, Size::new(pane.width, pane.height)),
                        pane.focused,
                    )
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
}

impl ChromeWindow {
    /// Start the window program and answer the handle the host draws with.
    ///
    /// `on_close` is called once, on the reader thread, when the user closes the window,
    /// when the program exits, or when its output ends.  It must not block: the host's
    /// callback sends on a channel.
    ///
    /// # Errors
    ///
    /// [`ChromeError::ToolkitUnavailable`] when the program is not beside the host, cannot
    /// be started, or reports that GTK could not open a window -- with the toolkit's own
    /// sentence when there is one.  The error is reported *before* this function returns,
    /// so a host can refuse the session instead of serving one nobody can see.
    pub fn open(on_close: impl FnOnce() + Send + 'static) -> Result<Self, ChromeError> {
        let program = window_program()?;
        let mut child = Command::new(&program)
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
    if let Err(error) = gtk::init() {
        let _ = writeln!(output, "error {error}");
        let _ = output.flush();
        return ExitCode::FAILURE;
    }
    let main_loop = gtk::glib::MainLoop::new(None, false);
    let closed = Rc::new(Cell::new(false));
    let failure: Rc<RefCell<Option<String>>> = Rc::new(RefCell::new(None));
    let Some((window, mut chrome, panes, area)) = build(&closed, &main_loop) else {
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

/// What [`build`] answers: the window, its chrome, its panes and the drawing area.
type Built = (
    gtk::Window,
    Chrome<NativeChrome>,
    Rc<RefCell<Vec<Pane>>>,
    gtk::DrawingArea,
);

/// Build the window and its widgets on the thread that initialised GTK.
///
/// The close paths -- the window manager's close request and `C-x C-c` through the
/// recogniser of [`crate::chord`] -- set `closed` and stop the loop; the caller writes
/// `closed` on the pipe once the loop has ended.
fn build(closed: &Rc<Cell<bool>>, main_loop: &gtk::glib::MainLoop) -> Option<Built> {
    let bar = NativeChrome::bar().ok()?;

    let window = gtk::Window::new();
    window.set_title(Some(WINDOW_TITLE));
    window.set_resizable(false);

    let area = gtk::DrawingArea::new();
    area.set_size_request(PAGE_WIDTH, PAGE_HEIGHT);
    area.set_vexpand(true);
    area.set_hexpand(true);

    let panes: Rc<RefCell<Vec<Pane>>> = Rc::new(RefCell::new(Vec::new()));
    {
        let panes = Rc::clone(&panes);
        area.set_draw_func(move |_area, context, width, height| {
            draw_page(context, width, height, &panes.borrow());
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

    Some((window, Chrome::new(bar), panes, area))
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

/// Draw the frame's panes on the page area.
///
/// The page is one dark surface -- the colour the engine's frames will replace -- and each
/// pane is a rectangle with a border, brighter for the one that has the keyboard.  It
/// draws no text: a pane's mode line belongs to the chrome bar, and the page area is where
/// the engine's pixels go, so anything else here would be chrome drawn twice.
fn draw_page(context: &gtk::cairo::Context, width: i32, height: i32, panes: &[Pane]) {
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
        if pane.focused {
            context.set_source_rgba(1.0, 1.0, 1.0, 0.055);
            context.rectangle(x, y, w, h);
            let _ = context.fill();
        }
        context.set_line_width(if pane.focused { 2.0 } else { 1.0 });
        context.set_source_rgba(1.0, 1.0, 1.0, if pane.focused { 0.32 } else { 0.12 });
        context.rectangle(x + 0.5, y + 0.5, w - 1.0, h - 1.0);
        let _ = context.stroke();
    }
}

#[cfg(test)]
mod tests {
    //! The window's values, without a display: what a state means, when it differs, and
    //! what crosses the pipe.
    //!
    //! The drawing itself needs GTK and a frame, and is checked where a display exists (a
    //! run of `maak window`, and the screenshot that run leaves); what is asserted here is
    //! the part a test can hold still -- a pane keeps the rectangle the core stated, two
    //! window states differ exactly when the chrome or a pane differs, and a state comes
    //! back from the wire as the state that was sent.

    use navigisto_view::{LoadState, Rect, Size};

    use super::{Pane, WindowState, WireState};
    use crate::state::{ChromeState, Echo};

    fn chrome(title: &str) -> ChromeState {
        ChromeState::mode_line("https://example.org/", title, LoadState::Finished)
    }

    fn pane(x: i32, width: u32, focused: bool) -> Pane {
        Pane::new(Rect::new(x, 0, Size::new(width, 800)), focused)
    }

    #[test]
    fn a_pane_keeps_the_rectangle_the_core_stated() {
        let stated = Rect::new(640, 400, Size::new(640, 400));
        let pane = Pane::new(stated, true);
        assert_eq!(pane.rect(), stated);
        assert!(pane.focused());
        assert!(!Pane::new(stated, false).focused());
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
    }

    #[test]
    fn a_state_crosses_the_pipe_and_comes_back_whole() {
        let state = WindowState::new(
            chrome("Example").with_echo(Echo::error("the page failed to load")),
            vec![pane(0, 640, true), pane(640, 640, false)],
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
    }
}
