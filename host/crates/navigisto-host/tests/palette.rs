// navigisto-host -- Alt+x and the command palette, from a real GTK key to the core.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The M-x path, end to end, with the window a person actually types into.
//!
//! Three separate checks already cover three parts of this path: the core's session
//! tests open the palette and run a row, the host's routing tests turn `Alt+x` into the
//! `execute-extended-command` command, and the window's input helpers are unit-tested
//! for the key they translate.  None of them presses the key in the window, watches the
//! core answer, and reads the screen the window drew.  This binary does, because "M-x works" is a
//! sentence about the whole path: a GDK key event becomes a `PageInput`, the compiled
//! snapshot names a command, the core opens its palette, the host applies it to the
//! window state and the window draws it, a typed filter and `Return` reach the core,
//! and the chosen command runs there.
//!
//! # What it runs
//!
//! The real launcher, host, core and `navigisto-window`, with the scripted double, on a
//! private Xvfb the test starts for itself: synthetic input goes to a display this test
//! owns, never to the developer's desktop.  XTest (the X server's own input injection)
//! presses `Alt+x` and then types `reload` and `Return`, and an Xlib image read proves
//! the window drew the palette the transcription says the core opened.  The evidence is
//! the transcript the host and the core already print:
//!
//! 1. `command execute-extended-command` -- the core received the chord the window's
//!    GTK controller saw, so the compiled keymap and the routing ran;
//! 2. `prompt "Execute command" with 10 rows` -- the core opened the M-x palette, the
//!    host applied it to the window state, and the prompt band's pixels changed: the
//!    window drew it;
//! 3. `prompt "Execute command" with 1 rows` -- the typed filter reached the core and
//!    narrowed the source to `reload`;
//! 4. `view.command v1 reload` -- the row chosen with `Return` ran in the core, which
//!    asked the host to reload the focused view;
//! 5. `command quit` and a zero exit -- `C-x C-c` ends the session the way a person
//!    ends it.
//!
//! The window's own picture checks live in `windowed.rs`; this one is about the words
//! that cross the processes and the palette the window draws, so it needs no screenshot
//! program: the pixels are read through Xlib.
//!
//! # Named skips, never a silent pass
//!
//! A machine with no `Xvfb` has no display to type into; a display without the XTEST
//! extension cannot be typed into; an interpreter that cannot load the core cannot run
//! the palette; and a checkout whose window program is not built beside the launcher
//! cannot open one.  Each prints one sentence naming what is missing and exits
//! successfully, the rule README.org, Section 9 states.  A private display that starts
//! but never answers, or a session that never reaches its next line, is a failure: that
//! is the code, not the machine.
//!
//! # Why its own `main`
//!
//! It supervises a process tree and starts an X server, and it must not leave either
//! behind when it fails; a `harness = false` binary owns that lifecycle directly, as
//! `cef_popup.rs` and the chrome crate's windowed proof do.

use std::env;
use std::ffi::{CString, OsStr, c_char, c_int, c_uchar, c_uint, c_ulong, c_void};
use std::fs;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, Stdio};
use std::ptr;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use libloading::Library;

/// The first display number a private Xvfb may take.
///
/// The chrome crate's windowed proof owns `:90` through `:130`, and test binaries run
/// in parallel: a range of its own keeps the two runs from racing for a socket.
const FIRST_DISPLAY: u32 = 160;

/// The last display number this check tries.  Forty is more than a loaded runner's
/// worth of leftover servers, and a full range is reported rather than waited out.
const LAST_DISPLAY: u32 = 199;

/// The private display's size: tall enough for the 1280 by 800 page, the ten palette
/// rows and the chrome, so the window's top-left corner is the root's, the pointer at
/// (100, 100) is over the page, and the prompt area is not clipped away.
const SCREEN: &str = "1400x1200x24";

/// How long one expected transcript line may take.
///
/// The first line covers a Guile compile, a GTK window and a socket handshake on a
/// loaded machine; the later ones are a keystroke each, and the same bound is generous
/// for both without letting a wedged session hang the suite.
const PATIENCE: Duration = Duration::from_secs(40);

/// How long a private X server may take to answer its first request.
const DISPLAY_PATIENCE: Duration = Duration::from_secs(10);

/// How long the toolkit is given to react to one XTest event before the next one.
///
/// The event is delivered by the private X server, so this is a scheduling bound and
/// not a frame budget; 120 ms is long enough for a loaded machine to deliver a keystroke
/// and still keeps the typed word under a second.
const INPUT_SETTLE: Duration = Duration::from_millis(120);

/// How long the window is given to read the state that was on the pipe when the page
/// settled.
///
/// The host refuses a session until the window has said it is on screen, so the window
/// is mapped before a core connects; the panes are queued by the time the core's mode
/// line is read.  This is only the margin for the GTK loop to have taken that state
/// before the first key and the first pixel read.
const WINDOW_SETTLE: Duration = Duration::from_millis(400);

/// How long the window is given to draw the palette after the host applied it.
///
/// The state crosses the pipe and the window polls every sixteen milliseconds, but a
/// loaded runner can take longer than one frame, so the band is polled until it changes
/// rather than checked once after a fixed sleep.
const PROMPT_PATIENCE: Duration = Duration::from_secs(5);

/// The interval between reads of [`PROMPT_BAND`] while waiting for the palette to draw.
const PROMPT_POLL: Duration = Duration::from_millis(100);

/// How old a socket with no answering server must be before its number is reclaimed.
///
/// A server creates its socket before it accepts clients, so a just-created socket may
/// belong to another run that is still starting.  Only debris older than this is removed.
const RECENT_SOCKET: Duration = Duration::from_secs(60);

/// The band of the private display where the palette's rows are drawn.
///
/// The page is 1280 by 800 below the strip, and the prompt area sits between it and the
/// mode line, so a band starting below the page is background before the palette opens
/// and prompt rows after it.  The page's 1280 by 800 is the chrome's own layout; if that
/// contract changes, this band moves with it.  Reading the band is what tells "the host
/// applied the prompt" apart from "the window drew it".
const PROMPT_BAND: (c_int, c_int, c_int, c_int) = (20, 870, 600, 240);

/// The spacing between sampled points in [`PROMPT_BAND`], in points.
const PROMPT_SAMPLE: c_int = 20;

/// How many sampled points must have changed for the band to count as drawn.
///
/// One is enough in principle (the band is not drawn before the palette opens), and
/// three keeps a stray cursor or an antialiased edge from carrying the claim alone.
const PROMPT_CHANGED: usize = 3;

/// Where the pointer stands before every keystroke.
///
/// The private display has no window manager, so its focus follows the pointer; a point
/// in the page area both focuses the window and leaves the keyboard to it.  The window
/// is the only client and Xvfb maps it at the root's origin, the same assumption the
/// chrome crate's pixel proof makes.
const POINTER: (c_int, c_int) = (100, 100);

/// The X keysym for the left Alt key, the modifier `M-x` names.
const XK_ALT_L: c_ulong = 0xffe9;

/// The X keysym for the left Control key, the modifier the quitting chord names.
const XK_CONTROL_L: c_ulong = 0xffe3;

/// The X keysym for Return, which submits the palette's selected row.
const XK_RETURN: c_ulong = 0xff0d;

/// The URL the session opens, so there is a view with the keyboard for `Alt+x` to reach.
///
/// It is the demo's URL and the scripted double never fetches it: the point is a real
/// view in a real pane, not a real page.
const OPEN_URL: &str = "https://example.org/";

/// The palette the core opens, as the host prints it: its title and its ten rows.
const PALETTE: &str = "prompt \"Execute command\" with 10 rows";

/// The core's trace for the chord arriving as the command the compiled keymap named.
const MX_COMMAND: &str = "command execute-extended-command";

/// The typed filter narrowing the palette to the one command this check chooses.
///
/// It is the whole line and not "with 1 rows": the host prints that phrase for a
/// one-row tab strip too, and a check that matched the phrase alone could pass on the
/// wrong event.
const ONLY_RELOAD: &str = "prompt \"Execute command\" with 1 rows";

/// The host's trace for the core running the chosen row and asking for a reload.
const RELOAD_COMMAND: &str = "view.command v1 reload";

/// The core's trace for `C-x C-c`, the chord that asks the session to end.
const QUIT_COMMAND: &str = "command quit";

/// The host's sentence for a core that left without asking it to quit.
///
/// The host exits 0 for this ending and for a window close, so a zero status alone
/// cannot tell a real `quit` from a lost one; `end` refuses these two sentences.
const HOST_DISCONNECT: &str = "the core closed the connection without quitting";

/// The host's sentence for a session that ended because the window was closed.
const HOST_WINDOW_CLOSE: &str = "the window was closed, so the session ends";

/// What this run proved, or why it could not, or where it broke.
enum Ending {
    /// Every claim held.
    Proved,
    /// The machine cannot run the check; the sentence says what is missing.
    Skipped(String),
    /// The check ran and a claim failed; the sentence says which line or state.
    Failed(String),
}

/// How a private display attempt ended.
enum DisplayStart {
    /// A server is running and answers.
    Started(Display),
    /// Xvfb is not on this machine, or no display number is free.
    Unavailable(String),
    /// A server was started and did not answer, or the X client library is missing.
    Broken(String),
}

fn main() -> ExitCode {
    match run() {
        Ending::Proved => {
            println!(
                "windowed M-x palette: Alt+x opened the command palette and the chosen \
                 reload reached the core"
            );
            ExitCode::SUCCESS
        }
        Ending::Skipped(reason) => {
            println!("windowed M-x palette skipped: {reason}");
            ExitCode::SUCCESS
        }
        Ending::Failed(problem) => {
            eprintln!("windowed M-x palette: {problem}");
            ExitCode::FAILURE
        }
    }
}

/// The check itself, with each machine limit turned into its own named skip.
fn run() -> Ending {
    let display = match Display::start() {
        DisplayStart::Started(display) => display,
        DisplayStart::Unavailable(reason) => return Ending::Skipped(reason),
        DisplayStart::Broken(problem) => return Ending::Failed(problem),
    };
    let server = match XServer::open(Some(display.name())) {
        Ok(server) => server,
        Err(reason) => {
            return Ending::Skipped(format!(
                "the display cannot be typed into, so the palette cannot be opened: {reason}"
            ));
        }
    };
    let interpreter = interpreter();
    let core = core_dir();
    if let Err(reason) = can_load_core(&interpreter, &core) {
        return Ending::Skipped(format!("the core cannot be loaded: {reason}"));
    }
    let launcher = PathBuf::from(env!("CARGO_BIN_EXE_navigisto"));
    let window = launcher.with_file_name("navigisto-window");
    if !window.is_file() {
        return Ending::Skipped(format!(
            "the window program {} is not built beside the launcher; `cargo test \
             --workspace` builds every binary",
            window.display()
        ));
    }
    match session(&display, &server, &interpreter, &core, &launcher) {
        Ok(()) => Ending::Proved,
        Err(problem) => Ending::Failed(problem),
    }
}

/// Start the session, drive the keys, and read the transcript they produce.
fn session(
    display: &Display,
    server: &XServer,
    interpreter: &OsStr,
    core: &Path,
    launcher: &Path,
) -> Result<(), String> {
    let root = TempRoot::create()?;
    let mut session = Session::start(display, interpreter, core, launcher, root.path())?;
    drive(&mut session, server)?;
    session.end()
}

/// The steps in the order a person performs them.
fn drive(session: &mut Session, server: &XServer) -> Result<(), String> {
    // The page has to be open, laid out and focused before a key can address it.  The
    // mode line is printed when the load settles, and the focus line is the host stating
    // which pane the keyboard belongs to; the window is then given a moment to take the
    // state those lines describe.
    session.expect("view.focus v1 true")?;
    session.expect("mode-line")?;
    thread::sleep(WINDOW_SETTLE);
    let before = server.pixels(PROMPT_BAND, PROMPT_SAMPLE)?;
    server.motion(POINTER.0, POINTER.1)?;

    // Alt+x in the window: the GTK controller reports `x` with Alt, the host's compiled
    // snapshot names `execute-extended-command`, and the core says so on its transcript.
    server.chord(XK_ALT_L, 'x' as c_ulong)?;
    session.expect(MX_COMMAND)?;
    session.expect(PALETTE)?;

    // The host has applied the palette to the state the window draws.  The window must
    // also have drawn it: the band below the page is empty before and holds the prompt's
    // rows after, so changed pixels there are the difference between a state and a
    // screen.  A regression that drops the prompt from the window state or never shows
    // the prompt area leaves every one of these points as it was.  The band is polled
    // so a slow frame is not reported as a missing palette.
    let deadline = Instant::now() + PROMPT_PATIENCE;
    loop {
        thread::sleep(PROMPT_POLL);
        let after = server.pixels(PROMPT_BAND, PROMPT_SAMPLE)?;
        let changed = before
            .iter()
            .zip(&after)
            .filter(|(left, right)| left != right)
            .count();
        if changed >= PROMPT_CHANGED {
            break;
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "the palette reached the host, but the window drew nothing new below \
                 the page: {changed} of {} sampled points changed in \
                 {PROMPT_PATIENCE:?}",
                before.len()
            ));
        }
    }

    // Type the filter into the palette.  Each character is a text event the host sends
    // as `prompt.input`; the core re-runs the source and publishes the narrowed rows.
    server.text("reload")?;
    session.expect(ONLY_RELOAD)?;

    // Return runs the selected row: `reload`, in the core, through the same
    // `call-interactively` a key binding uses.  The host receives the view command the
    // core's reload issues.
    server.tap(XK_RETURN)?;
    session.expect(RELOAD_COMMAND)?;
    session.expect("prompt closed")?;

    // C-x C-c is the registry's `quit`: the core asks the host to shut down and the
    // launcher exits zero.  A session that was not in the palette could not have run
    // `reload` above, and a session that lost the chord could not quit here.
    server.chord(XK_CONTROL_L, 'x' as c_ulong)?;
    server.chord(XK_CONTROL_L, 'c' as c_ulong)?;
    session.expect(QUIT_COMMAND)?;
    Ok(())
}

/// A private Xvfb the test owns and kills when it is done.
struct Display {
    child: Child,
    name: String,
    number: u32,
    /// False until this handle's child answered; a failed attempt shares its number
    /// with whoever else owns it and must not remove that server's files.
    owned: bool,
}

impl Display {
    /// Start an Xvfb on the first free number, or say why there is none.
    fn start() -> DisplayStart {
        let client = match XClient::open() {
            Ok(client) => client,
            Err(reason) => return DisplayStart::Unavailable(reason),
        };
        // A number can be taken between the socket check and the spawn, so a server
        // that will not answer is worth another number rather than the whole run: the
        // last problem is kept in case every one of them fails.  The deadline is for
        // all the attempts together, so no string of dead servers can hold the suite
        // for forty times the patience.
        let mut problem = None;
        let deadline = Instant::now() + DISPLAY_PATIENCE;
        for number in FIRST_DISPLAY..=LAST_DISPLAY {
            // Once an attempt has failed and the patience is gone, the rest of the range
            // would only spawn servers to kill them.
            if problem.is_some() && Instant::now() >= deadline {
                break;
            }
            let socket = format!("/tmp/.X11-unix/X{number}");
            let lock = format!("/tmp/.X{number}-lock");
            let name = format!(":{number}");
            if Path::new(&socket).exists() {
                if client.answers(&name) {
                    continue;
                }
                // A socket no server answers on is debris from a killed run, often this
                // check's own.  It is re-probed before removal, and a socket young
                // enough to belong to a server that is still starting is left alone;
                // the sticky directory also keeps another user's socket out of reach.
                thread::sleep(Duration::from_millis(50));
                if client.answers(&name) {
                    continue;
                }
                let recent = fs::metadata(&socket)
                    .and_then(|metadata| metadata.modified())
                    .ok()
                    .and_then(|modified| modified.elapsed().ok())
                    .is_some_and(|age| age < RECENT_SOCKET);
                if recent {
                    continue;
                }
                let _ = fs::remove_file(&socket);
                let _ = fs::remove_file(&lock);
            }
            // A lock without a socket is debris too, and Xvfb refuses to start while it
            // exists.  Another user's lock cannot be removed here, and the spawn below
            // then treats that number as taken.
            if Path::new(&lock).exists() {
                let _ = fs::remove_file(&lock);
            }
            let child = match Command::new("Xvfb")
                .arg(&name)
                .args(["-screen", "0", SCREEN, "-nolisten", "tcp"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
            {
                Ok(child) => child,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                    return DisplayStart::Unavailable(
                        "`Xvfb` is not on PATH, so this check cannot own a display to type \
                         into"
                            .to_owned(),
                    );
                }
                Err(error) => {
                    return DisplayStart::Broken(format!(
                        "a private X server could not be started: {error}"
                    ));
                }
            };
            let mut display = Self {
                child,
                name,
                number,
                owned: false,
            };
            loop {
                if display
                    .child
                    .try_wait()
                    .is_ok_and(|status| status.is_some())
                {
                    problem = Some(format!(
                        "the private X server {} exited before it answered",
                        display.name()
                    ));
                    break;
                }
                if client.answers(display.name()) {
                    // The display answered, but another server can own that number if
                    // it won the race after the socket check above.  Give this child
                    // the moment it needs to fail, and refuse to adopt a server this
                    // handle did not start.
                    thread::sleep(Duration::from_millis(100));
                    match display.child.try_wait() {
                        Ok(None) => {
                            display.owned = true;
                            return DisplayStart::Started(display);
                        }
                        _ => {
                            problem = Some(format!(
                                "the private X server {} did not answer as this test's \
                                 own server",
                                display.name()
                            ));
                            break;
                        }
                    }
                }
                if Instant::now() >= deadline {
                    // This child is the one this attempt spawned and it has not exited,
                    // so the socket and lock are its own to remove when it is killed.
                    display.owned = true;
                    problem = Some(format!(
                        "the private X server {} did not answer within {DISPLAY_PATIENCE:?}",
                        display.name()
                    ));
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
        match problem {
            Some(problem) => DisplayStart::Broken(problem),
            None => DisplayStart::Unavailable(format!(
                "no display number between :{FIRST_DISPLAY} and :{LAST_DISPLAY} is free for \
                 a private X server"
            )),
        }
    }

    /// The display's name, as an X client spells it.
    fn name(&self) -> &str {
        &self.name
    }
}

impl Drop for Display {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        // Only a server this handle started and accepted is removed.  A failed attempt
        // may share the number with another server, and its socket and lock are not
        // this test's to unlink.  A killed Xvfb leaves both behind; without this cleanup
        // the range would fill up and the check would become a permanent skip.
        if !self.owned {
            return;
        }
        let _ = fs::remove_file(format!("/tmp/.X11-unix/X{}", self.number));
        let _ = fs::remove_file(format!("/tmp/.X{}-lock", self.number));
    }
}

/// The one Xlib call needed to know whether a display is ready.
///
/// It is loaded rather than linked, like the input connection below: a build without
/// X11 still builds this binary, and the missing library is a named skip instead of a
/// link error.
struct XClient {
    _library: Library,
    open_display: unsafe extern "C" fn(*const c_char) -> *mut c_void,
    close_display: unsafe extern "C" fn(*mut c_void) -> c_int,
}

impl XClient {
    /// Load libX11, or answer why this machine cannot probe a display.
    fn open() -> Result<Self, String> {
        let library = unsafe { Library::new("libX11.so.6") }.map_err(|error| {
            format!("the X11 client library libX11.so.6 is not available: {error}")
        })?;
        let open_display = symbol(&library, b"XOpenDisplay")?;
        let close_display = symbol(&library, b"XCloseDisplay")?;
        Ok(Self {
            _library: library,
            open_display,
            close_display,
        })
    }

    /// Whether the display answers a client request.
    fn answers(&self, name: &str) -> bool {
        let Ok(name) = CString::new(name) else {
            return false;
        };
        let display = unsafe { (self.open_display)(name.as_ptr()) };
        if display.is_null() {
            return false;
        }
        unsafe { (self.close_display)(display) };
        true
    }
}

/// An Xlib image, only ever held behind the pointer `XGetImage` answers.
#[repr(C)]
struct XImage {
    /// The image's fields are Xlib's; this test never reads them.
    _private: [u8; 0],
}

/// The test's connection to its private X server: XTest for input, Xlib for pixels.
///
/// The window is a separate process, so the test sends what a keyboard would send and
/// reads the screen the window painted.  The libraries are loaded at run time for the
/// same reason as [`XClient`]: a headless build still compiles this test, and a machine
/// without XTest gets a named skip.
struct XServer {
    display: *mut c_void,
    keysym_to_keycode: unsafe extern "C" fn(*mut c_void, c_ulong) -> c_uchar,
    fake_motion: unsafe extern "C" fn(*mut c_void, c_int, c_int, c_int, c_ulong) -> c_int,
    fake_key: unsafe extern "C" fn(*mut c_void, c_uint, c_int, c_ulong) -> c_int,
    flush: unsafe extern "C" fn(*mut c_void) -> c_int,
    close_display: unsafe extern "C" fn(*mut c_void) -> c_int,
    default_root: unsafe extern "C" fn(*mut c_void) -> c_ulong,
    get_image: unsafe extern "C" fn(
        *mut c_void,
        c_ulong,
        c_int,
        c_int,
        c_uint,
        c_uint,
        c_ulong,
        c_int,
    ) -> *mut XImage,
    get_pixel: unsafe extern "C" fn(*mut XImage, c_int, c_int) -> c_ulong,
    destroy_image: unsafe extern "C" fn(*mut XImage) -> c_int,
    // The libraries outlive every function pointer above; `Drop` closes the display
    // before the libraries are unloaded.
    _x11: Library,
    _xtst: Library,
}

impl XServer {
    /// Open a display with the two libraries and the XTEST extension.
    fn open(display_name: Option<&str>) -> Result<Self, String> {
        let x11 = unsafe { Library::new("libX11.so.6") }
            .map_err(|error| format!("libX11 could not be loaded: {error}"))?;
        let xtst = unsafe { Library::new("libXtst.so.6") }
            .map_err(|error| format!("libXtst could not be loaded: {error}"))?;
        let open: unsafe extern "C" fn(*const c_char) -> *mut c_void =
            symbol(&x11, b"XOpenDisplay")?;
        let keysym_to_keycode = symbol(&x11, b"XKeysymToKeycode")?;
        let close_display: unsafe extern "C" fn(*mut c_void) -> c_int =
            symbol(&x11, b"XCloseDisplay")?;
        let flush = symbol(&x11, b"XFlush")?;
        let default_root = symbol(&x11, b"XDefaultRootWindow")?;
        let get_image = symbol(&x11, b"XGetImage")?;
        let get_pixel = symbol(&x11, b"XGetPixel")?;
        let destroy_image = symbol(&x11, b"XDestroyImage")?;
        let query_extension: unsafe extern "C" fn(
            *mut c_void,
            *mut c_int,
            *mut c_int,
            *mut c_int,
            *mut c_int,
        ) -> c_int = symbol(&xtst, b"XTestQueryExtension")?;
        let fake_motion = symbol(&xtst, b"XTestFakeMotionEvent")?;
        let fake_key = symbol(&xtst, b"XTestFakeKeyEvent")?;
        let name = match display_name {
            Some(name) => Some(
                CString::new(name)
                    .map_err(|error| format!("the display name has a NUL in it: {error}"))?,
            ),
            None => None,
        };
        let display = unsafe { open(name.as_ref().map_or(ptr::null(), |name| name.as_ptr())) };
        if display.is_null() {
            return Err(
                "XTest could not open the private display; Xvfb did not answer a client".to_owned(),
            );
        }
        let (mut event, mut error, mut major, mut minor) = (0, 0, 0, 0);
        if unsafe { query_extension(display, &mut event, &mut error, &mut major, &mut minor) } == 0
        {
            unsafe { close_display(display) };
            return Err(format!(
                "the display {} does not offer the XTEST extension",
                display_name.unwrap_or("named by DISPLAY")
            ));
        }
        Ok(Self {
            display,
            keysym_to_keycode,
            fake_motion,
            fake_key,
            flush,
            close_display,
            default_root,
            get_image,
            get_pixel,
            destroy_image,
            _x11: x11,
            _xtst: xtst,
        })
    }

    /// Move the pointer to `(x, y)` on the private display.
    fn motion(&self, x: c_int, y: c_int) -> Result<(), String> {
        // -1 is the screen the pointer is on: the private display has one.
        if unsafe { (self.fake_motion)(self.display, -1, x, y, 0) } == 0 {
            return Err(format!("XTest could not move the pointer to ({x}, {y})"));
        }
        self.settle()
    }

    /// Press and release the key named by `keysym`.
    fn tap(&self, keysym: c_ulong) -> Result<(), String> {
        self.key(keysym, true)?;
        self.key(keysym, false)
    }

    /// Press `modifier` and `key` together, then release both in the reverse order.
    fn chord(&self, modifier: c_ulong, key: c_ulong) -> Result<(), String> {
        self.key(modifier, true)?;
        self.key(key, true)?;
        self.key(key, false)?;
        self.key(modifier, false)
    }

    /// Type `text`, one letter at a time, as a keyboard would.
    fn text(&self, text: &str) -> Result<(), String> {
        for character in text.chars() {
            let keysym = c_ulong::from(character as u32);
            self.tap(keysym)?;
        }
        Ok(())
    }

    /// Press or release the key named by `keysym`.
    fn key(&self, keysym: c_ulong, pressed: bool) -> Result<(), String> {
        let code = unsafe { (self.keysym_to_keycode)(self.display, keysym) };
        if code == 0 {
            return Err(format!(
                "the display has no key code for keysym {keysym:#x}"
            ));
        }
        if unsafe { (self.fake_key)(self.display, c_uint::from(code), i32::from(pressed), 0) } == 0
        {
            return Err(format!(
                "XTest could not {} keysym {keysym:#x}",
                if pressed { "press" } else { "release" }
            ));
        }
        self.settle()
    }

    /// The pixels in `(x, y, width, height)` on the root window, sampled every `step`.
    ///
    /// The window manager is absent, so the window is the root's child at the root's
    /// origin and the root's image is what a person would see.  Sampling a grid rather
    /// than every point keeps the pixel count small while still covering the band's
    /// text and background.
    fn pixels(
        &self,
        (x, y, width, height): (c_int, c_int, c_int, c_int),
        step: c_int,
    ) -> Result<Vec<c_ulong>, String> {
        // ZPixmap is Xlib's format 2, and all planes is what a screen capture wants.
        const Z_PIXMAP: c_int = 2;
        let root = unsafe { (self.default_root)(self.display) };
        let image = unsafe {
            (self.get_image)(
                self.display,
                root,
                x,
                y,
                width as c_uint,
                height as c_uint,
                c_ulong::MAX,
                Z_PIXMAP,
            )
        };
        if image.is_null() {
            return Err(format!(
                "the private display's root window could not be read at ({x}, {y})"
            ));
        }
        let mut pixels = Vec::new();
        let mut row = 0;
        while row < height {
            let mut column = 0;
            while column < width {
                pixels.push(unsafe { (self.get_pixel)(image, column, row) });
                column += step;
            }
            row += step;
        }
        unsafe { (self.destroy_image)(image) };
        Ok(pixels)
    }

    /// Flush the request and let the toolkit's loop see it before the next event.
    fn settle(&self) -> Result<(), String> {
        unsafe { (self.flush)(self.display) };
        thread::sleep(INPUT_SETTLE);
        Ok(())
    }
}

impl Drop for XServer {
    fn drop(&mut self) {
        unsafe { (self.close_display)(self.display) };
    }
}

/// Read one function from a library, with the name in the error when it is absent.
fn symbol<T: Copy>(library: &Library, name: &[u8]) -> Result<T, String> {
    let printable = String::from_utf8_lossy(name);
    // SAFETY: the caller names the signature for each symbol; these are the X11 and
    // XTest functions the display's ABI defines with those signatures.
    unsafe { library.get::<T>(name) }
        .map(|symbol| *symbol)
        .map_err(|error| format!("the display library has no {printable}: {error}"))
}

/// The session's process and the two pipes beside it.
///
/// The transcript is the proof: the stdout reader keeps every line the launcher, the
/// host and the core print, and `expect` consumes them in order.  A line that never
/// arrives is reported with the lines that did, so a failure names what the session was
/// doing instead of only what it missed.
struct Session {
    child: Option<Child>,
    lines: Receiver<String>,
    seen: Vec<String>,
    stderr: Arc<Mutex<Vec<String>>>,
    stdout_reader: Option<JoinHandle<()>>,
    stderr_reader: Option<JoinHandle<()>>,
}

impl Session {
    /// Start the real launcher with a window on `display`.
    fn start(
        display: &Display,
        interpreter: &OsStr,
        core: &Path,
        launcher: &Path,
        runtime: &Path,
    ) -> Result<Self, String> {
        let mut child = Command::new(launcher)
            .env("NAVIGISTO_GUILE", interpreter)
            .env("NAVIGISTO_CORE_DIR", core)
            .env("NAVIGISTO_RUNTIME_DIR", runtime)
            .env("NAVIGISTO_ENGINE", "mock")
            .env("NAVIGISTO_WINDOW", "1")
            .env("NAVIGISTO_OPEN_URL", OPEN_URL)
            .env("DISPLAY", display.name())
            .env("GDK_BACKEND", "x11")
            .env_remove("WAYLAND_DISPLAY")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| format!("the launcher could not be started: {error}"))?;
        let (Some(stdout), Some(stderr)) = (child.stdout.take(), child.stderr.take()) else {
            let _ = child.kill();
            let _ = child.wait();
            return Err("the launcher was started without the two pipes it needs".to_owned());
        };

        let (sender, lines) = mpsc::channel();
        let stdout_reader = thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if sender.send(line).is_err() {
                    break;
                }
            }
        });
        let complaints = Arc::new(Mutex::new(Vec::new()));
        let collected = Arc::clone(&complaints);
        let stderr_reader = thread::spawn(move || {
            for line in BufReader::new(stderr).lines().map_while(Result::ok) {
                if let Ok(mut lines) = collected.lock() {
                    lines.push(line);
                }
            }
        });
        Ok(Self {
            child: Some(child),
            lines,
            seen: Vec::new(),
            stderr: complaints,
            stdout_reader: Some(stdout_reader),
            stderr_reader: Some(stderr_reader),
        })
    }

    /// Wait for a line containing `needle`, keeping everything read on the way.
    fn expect(&mut self, needle: &str) -> Result<(), String> {
        let deadline = Instant::now() + PATIENCE;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            match self.lines.recv_timeout(left) {
                Ok(line) => {
                    self.seen.push(line.clone());
                    if line.contains(needle) {
                        return Ok(());
                    }
                }
                Err(RecvTimeoutError::Timeout) => {
                    return Err(format!(
                        "no line containing {needle:?} arrived within {PATIENCE:?}.\n{}",
                        self.transcript()
                    ));
                }
                Err(RecvTimeoutError::Disconnected) => {
                    return Err(format!(
                        "the session's output ended before a line containing {needle:?}.\n{}",
                        self.transcript()
                    ));
                }
            }
        }
    }

    /// Wait for the session to end by itself, and check how it ended.
    fn end(mut self) -> Result<(), String> {
        let status = self.wait_for_exit()?;
        let stderr = self.collect_stderr();
        // `collect_stderr` has joined both readers, so every line printed before exit is
        // already in the channel; take the ones no `expect` consumed.  The window-close
        // sentence is printed on stdout, so it is the transcript, not stderr, that has to
        // be searched for it.
        while let Ok(line) = self.lines.try_recv() {
            self.seen.push(line);
        }
        if !status.success() {
            return Err(format!(
                "the session ended {status} instead of quitting cleanly.\n{}",
                self.transcript()
            ));
        }
        // Zero is the host's status for a core that left without quitting and for a
        // window that was closed as well as for the quit request.  The trace says the
        // core ran `quit`; these sentences say whether the host heard it.  They are
        // checked before the generic complaint: the disconnect sentence carries the
        // usual `navigisto: ` prefix and would otherwise be reported as a window fault.
        if let Some(line) = self
            .seen
            .iter()
            .find(|line| line.contains(HOST_WINDOW_CLOSE))
        {
            return Err(format!(
                "the session exited 0 because the window was closed, not because the \
                 core quit: {line}"
            ));
        }
        if let Some(line) = stderr.iter().find(|line| line.contains(HOST_DISCONNECT)) {
            return Err(format!(
                "the session exited 0 because the core disconnected without quitting: {line}"
            ));
        }
        if let Some(line) = stderr.iter().find(|line| line.starts_with("navigisto: ")) {
            return Err(format!("the window reported a failure: {line}"));
        }
        Ok(())
    }

    /// Wait for the launcher's exit, with the patience a session gets.
    fn wait_for_exit(&mut self) -> Result<std::process::ExitStatus, String> {
        let deadline = Instant::now() + PATIENCE;
        // `Some` is an answer (an exit status or a wait failure); `None` is the deadline.
        // The child is still borrowed by the loop, so it is taken after the loop ends.
        let outcome = loop {
            let Some(child) = self.child.as_mut() else {
                return Err("the session was already waited for".to_owned());
            };
            match child.try_wait() {
                Ok(Some(status)) => break Some(Ok(status)),
                Ok(None) if Instant::now() < deadline => {
                    thread::sleep(Duration::from_millis(20));
                }
                Ok(None) => break None,
                Err(error) => {
                    break Some(Err(format!("the session could not be waited for: {error}")));
                }
            }
        };
        let mut child = self
            .child
            .take()
            .ok_or_else(|| "the session was already waited for".to_owned())?;
        match outcome {
            Some(Ok(status)) => Ok(status),
            Some(Err(problem)) => {
                let _ = child.kill();
                let _ = child.wait();
                Err(problem)
            }
            None => {
                let _ = child.kill();
                let _ = child.wait();
                Err(format!(
                    "the session did not end within {PATIENCE:?} of `C-x C-c`.\n{}",
                    self.transcript()
                ))
            }
        }
    }

    /// Join the two readers and answer everything the session printed on stderr.
    fn collect_stderr(&mut self) -> Vec<String> {
        if let Some(reader) = self.stdout_reader.take() {
            let _ = reader.join();
        }
        if let Some(reader) = self.stderr_reader.take() {
            let _ = reader.join();
        }
        self.stderr
            .lock()
            .map(|lines| lines.clone())
            .unwrap_or_default()
    }

    /// What the session printed, for a failure's sentence.
    ///
    /// The lines already consumed are joined with whatever is still in the channel: a
    /// failure is exactly when the lines nobody expected are the ones worth reading.
    fn transcript(&self) -> String {
        let mut printed = self.seen.clone();
        while let Ok(line) = self.lines.try_recv() {
            printed.push(line);
        }
        let lines = self
            .stderr
            .lock()
            .map(|lines| lines.clone())
            .unwrap_or_default();
        let mut report = String::new();
        report.push_str("stdout:\n");
        if printed.is_empty() {
            report.push_str("  (nothing)\n");
        }
        for line in &printed {
            report.push_str("  ");
            report.push_str(line);
            report.push('\n');
        }
        report.push_str("stderr:\n");
        if lines.is_empty() {
            report.push_str("  (nothing)\n");
        }
        for line in lines {
            report.push_str("  ");
            report.push_str(&line);
            report.push('\n');
        }
        report
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        // The readers are deliberately not joined here.  The launcher's children
        // inherit its two pipes, and a launcher killed by a failed check cannot close
        // them, so a join could wait for a host or a core that is still winding down.
        // The happy path joins in `end`, after the whole tree has exited; a failing
        // test is leaving the process, which closes the pipes and lets the threads end.
    }
}

/// A directory for this run's socket and page surface, removed on the way out.
struct TempRoot(PathBuf);

impl TempRoot {
    /// Create an empty directory of this process's own.
    fn create() -> Result<Self, String> {
        let path = env::temp_dir().join(format!("navigisto-palette-{}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path)
            .map_err(|error| format!("{} could not be created: {error}", path.display()))?;
        Ok(Self(path))
    }

    /// The directory the launcher's runtime lives in.
    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The interpreter the launcher will run the core with: the environment's, or the
/// launcher's own default, the same rule the launcher's test uses.
fn interpreter() -> std::ffi::OsString {
    env::var_os("NAVIGISTO_GUILE").unwrap_or_else(|| std::ffi::OsString::from("guile"))
}

/// The core directory of this checkout, computed from the crate's own manifest.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// Whether `interpreter` can load the core at all, with the reason when it cannot.
///
/// The check is the launcher's own test's: an interpreter without the core's
/// dependencies would fail inside the launcher and be reported as a core failure, which
/// is the wrong diagnosis for a machine that simply has no guile-json.
fn can_load_core(interpreter: &OsStr, core: &Path) -> Result<(), String> {
    let output = Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-c")
        .arg("(use-modules (navigisto core))")
        .stdin(Stdio::null())
        .output()
        .map_err(|error| format!("the interpreter {interpreter:?} could not be run: {error}"))?;
    if output.status.success() {
        return Ok(());
    }
    let last_line = String::from_utf8_lossy(&output.stderr)
        .lines()
        .rfind(|line| !line.trim().is_empty())
        .unwrap_or("it printed nothing")
        .trim()
        .to_owned();
    Err(format!(
        "{interpreter:?} cannot load (navigisto core): {last_line}"
    ))
}
