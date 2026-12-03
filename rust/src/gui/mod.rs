// navigisto -- an Emacs-like browser whose engine is a choice, not a fact
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The window: a GTK 4 surface the browser paints its own page on.
//!
//! What arrives here is a display list in character cells -- runs of text
//! whose faces are already resolved to colours, rectangles, a caret, a
//! scrollbar -- and what leaves here is what a person did: a key, a click,
//! a wheel, a resize of the window, a line that was pasted.
//!
//! That split is the point of these files.  A toolkit is a way to put pixels
//! on a screen, to shape text into a script's glyphs and to turn a keystroke
//! into a character, and none of those three is a decision about what a link
//! is or where a line of a page wraps: the browser makes those in Scheme,
//! which is why a page reads the same whichever engine fetched it.
//!
//! | File | What it owns |
//! |------|--------------|
//! | `display` | colours, runs, operations, and the painting of them |
//! | `keys` | what a keystroke is called, in the keymaps' own spelling |
//! | this file | the window, the wire, and what a person did |

mod display;
mod keys;

use std::cell::{Cell, RefCell};
use std::sync::Mutex;

use gtk::cairo;
use gtk::gio;
use gtk::glib;
use gtk::pango;
use gtk::prelude::*;

use crate::emit;
use crate::json::Json;
use display::{Color, Op, Style, DEFAULT_BACKGROUND, DEFAULT_FOREGROUND};

// ---------------------------------------------------------------------------
// Talking to the wire
// ---------------------------------------------------------------------------

/// A handle on the window from the thread that reads requests.
///
/// The window is the main thread's, because GTK is not a thread-safe
/// library and a widget touched from two threads is a program that crashes
/// where a person cannot see why.  So a request for the window is sent to the
/// main thread and the answer is waited for, which is what makes the wire
/// look single-threaded from the browser's side.
pub struct Broker(glib::MainContext);

impl Broker {
    pub fn call(&self, method: &str, params: &Json) -> Result<Json, String> {
        let method = method.to_string();
        let params = params.clone();
        let (sender, receiver) = std::sync::mpsc::channel();
        self.0.invoke(move || {
            let _ = sender.send(call(&method, &params));
        });
        receiver
            .recv()
            .unwrap_or_else(|_| Err("the window is gone".to_string()))
    }
}

thread_local! {
    static WINDOW: RefCell<Option<Window>> = const { RefCell::new(None) };
    static MAIN_LOOP: RefCell<Option<glib::MainLoop>> = const { RefCell::new(None) };
    /// Where the pointer is, in cells.  A wheel is a scroll of the window it
    /// is over, and a wheel event carries no coordinates of its own, so the
    /// motion is remembered here and put on the event.
    static POINTER: Cell<(f64, f64)> = const { Cell::new((0.0, 0.0)) };
}

static DISPLAY_ERROR: Mutex<Option<String>> = Mutex::new(None);

/// Open the display, and return the handle a request is answered through.
///
/// This is called on the main thread before the wire is read, and it answers
/// `None` when this computer has no display: a host that could only be used
/// with a screen would be a host that a `--render` in a pipeline, or an
/// engine fetched by a script, could not start.
pub fn start() -> Option<Broker> {
    match gtk::init() {
        Ok(()) => {
            MAIN_LOOP.with(|slot| *slot.borrow_mut() = Some(glib::MainLoop::new(None, false)));
            Some(Broker(glib::MainContext::default()))
        }
        Err(error) => {
            let mut message = DISPLAY_ERROR
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            *message = Some(format!("{}", error));
            None
        }
    }
}

/// Run the window's loop until the window is closed, and return then.
pub fn run() {
    MAIN_LOOP.with(|slot| {
        if let Some(loop_) = slot.borrow().as_ref() {
            loop_.run();
        }
    });
}

/// Return why the display could not be opened, for a request that needed it.
pub fn display_error() -> String {
    DISPLAY_ERROR
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .clone()
        .unwrap_or_else(|| "this computer has no display".to_string())
}

fn quit() {
    MAIN_LOOP.with(|slot| {
        if let Some(loop_) = slot.borrow().as_ref() {
            loop_.quit();
        }
    });
}

/// Write one event on the wire, which is how a person's key reaches Guile.
fn event(kind: &str, pairs: Vec<(&str, Json)>) {
    let mut fields = vec![("event", Json::string(kind))];
    fields.extend(pairs);
    emit(&Json::obj(fields));
}

// ---------------------------------------------------------------------------
// The window
// ---------------------------------------------------------------------------

struct Window {
    window: gtk::Window,
    area: gtk::DrawingArea,
    style: Style,
    background: Color,
    foreground: Color,
    ops: Vec<Op>,
    /// The size this window last told the browser it was.  A resize is an
    /// event rather than a drawing, because a page that wrapped at the old
    /// width would be a page drawn too wide for the window it is in.
    sent_cols: i32,
    sent_rows: i32,
}

impl Window {
    /// Return the cells the drawing area currently shows.
    fn cells(&self) -> (i32, i32) {
        let width = self.area.width() as f64;
        let height = self.area.height() as f64;
        if width <= 0.0 || height <= 0.0 {
            return (self.sent_cols, self.sent_rows);
        }
        self.style.size_in_cells(width, height)
    }

    /// Answer a change of face with the cells the window has afterwards.
    fn reshape(&mut self, params: &Json) -> Result<Json, String> {
        let family = display::text(params, "font", "Monospace");
        let size = display::number(params, "size", 13.0);
        let description = pango::FontDescription::from_string(&format!("{} {}", family, size));
        let context = self.area.create_pango_context();
        let style = Style::measure(&context, &description).ok_or_else(|| {
            format!(
                "the face {} {} has no width this browser can draw",
                family, size
            )
        })?;
        self.style = style;
        let (cols, rows) = self.cells();
        self.sent_cols = cols;
        self.sent_rows = rows;
        self.area.queue_draw();
        Ok(Json::obj(vec![
            ("cols", Json::Num(cols as f64)),
            ("rows", Json::Num(rows as f64)),
            ("cell_width", Json::Num(self.style.cell_width)),
            ("cell_height", Json::Num(self.style.cell_height)),
        ]))
    }
}

// ---------------------------------------------------------------------------
// What a request asks of the window
// ---------------------------------------------------------------------------

fn call(method: &str, params: &Json) -> Result<Json, String> {
    match method {
        "gui-open" => open(params),
        "gui-draw" => draw(params),
        "gui-font" => with_window(|window| window.reshape(params))?,
        "gui-title" => set_title(params),
        "gui-clipboard-set" => set_clipboard(params),
        "gui-paste" => paste(),
        "gui-close" => close(),
        other => Err(format!("no method named {}", other)),
    }
}

/// Ask the window a question, and answer with the reason when there is none.
fn with_window<R>(question: impl FnOnce(&mut Window) -> R) -> Result<R, String> {
    WINDOW.with(|slot| {
        let mut slot = slot.borrow_mut();
        let window = slot
            .as_mut()
            .ok_or_else(|| "no window is open".to_string())?;
        Ok(question(window))
    })
}

fn open(params: &Json) -> Result<Json, String> {
    let family = display::text(params, "font", "Monospace");
    let size = display::number(params, "size", 13.0);
    let description = pango::FontDescription::from_string(&format!("{} {}", family, size));
    let window = gtk::Window::new();
    window.set_title(Some(&display::text(params, "title", "navigisto")));
    let area = gtk::DrawingArea::new();
    area.set_hexpand(true);
    area.set_vexpand(true);
    area.set_focusable(true);
    window.set_child(Some(&area));

    area.set_draw_func(|_, cr, width, height| {
        WINDOW.with(|slot| {
            if let Some(window) = slot.borrow_mut().as_mut() {
                paint(window, cr, width as f64, height as f64);
            }
        });
    });

    let style = Style::measure(&area.create_pango_context(), &description).ok_or_else(|| {
        format!(
            "the face {} {} has no width this browser can draw",
            family, size
        )
    })?;

    let cols = display::number(params, "cols", 80.0).max(20.0);
    let rows = display::number(params, "rows", 24.0).max(4.0);
    let (width, height) = style.size_in_pixels(cols, rows);
    let (cell_width, cell_height) = (style.cell_width, style.cell_height);
    window.set_default_size(width, height);

    let keys = gtk::EventControllerKey::new();
    keys.connect_key_pressed(|_, keyval, _, state| {
        if let Some(key) = keys::name(keyval, state) {
            event("key", vec![("key", Json::string(&key))]);
        }
        glib::Propagation::Stop
    });
    area.add_controller(keys);

    let clicks = gtk::GestureClick::new();
    clicks.set_button(0);
    clicks.connect_pressed(|gesture, presses, x, y| {
        let (col, row) = cell(x, y);
        event(
            "mouse",
            vec![
                ("button", Json::Num(gesture.current_button() as f64)),
                ("presses", Json::Num(presses as f64)),
                ("col", Json::Num(col)),
                ("row", Json::Num(row)),
            ],
        );
    });
    area.add_controller(clicks);

    // A wheel is a scroll rather than a hundred clicks: the browser decides
    // how far a notch goes, and the window says which cell it was over so
    // that the frame's window under the pointer is the one that moves.
    let motion = gtk::EventControllerMotion::new();
    motion.connect_motion(|_, x, y| {
        let (col, row) = cell(x, y);
        POINTER.with(|pointer| pointer.set((col, row)));
    });
    area.add_controller(motion);

    let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
    scroll.connect_scroll(|_, _, dy| {
        let (col, row) = POINTER.with(|pointer| pointer.get());
        event(
            "scroll",
            vec![
                ("dy", Json::Num(dy)),
                ("col", Json::Num(col)),
                ("row", Json::Num(row)),
            ],
        );
        glib::Propagation::Stop
    });
    area.add_controller(scroll);

    window.connect_close_request(|_| {
        event("close", vec![]);
        quit();
        glib::Propagation::Proceed
    });

    let painter = Window {
        window,
        area,
        style,
        background: DEFAULT_BACKGROUND,
        foreground: DEFAULT_FOREGROUND,
        ops: Vec::new(),
        sent_cols: cols as i32,
        sent_rows: rows as i32,
    };
    painter.window.present();
    painter.area.grab_focus();

    WINDOW.with(|slot| {
        // A window opened again is the window a session already has: a second
        // one would be a page drawn behind the page.
        if let Some(previous) = slot.borrow_mut().take() {
            previous.window.close();
        }
        *slot.borrow_mut() = Some(painter);
    });

    Ok(Json::obj(vec![
        ("cols", Json::Num(cols)),
        ("rows", Json::Num(rows)),
        ("cell_width", Json::Num(cell_width)),
        ("cell_height", Json::Num(cell_height)),
    ]))
}

/// Return the cell a position in the drawing area is in.
fn cell(x: f64, y: f64) -> (f64, f64) {
    let style = WINDOW.with(|slot| slot.borrow().as_ref().map(|w| w.style.clone()));
    match style {
        Some(style) => display::cell_in(&style, x, y),
        None => (0.0, 0.0),
    }
}

/// Paint the window's display list, and say so when it has been resized.
fn paint(window: &mut Window, cr: &cairo::Context, width: f64, height: f64) {
    let (cols, rows) = window.style.size_in_cells(width, height);
    if cols != window.sent_cols || rows != window.sent_rows {
        window.sent_cols = cols;
        window.sent_rows = rows;
        event(
            "resize",
            vec![
                ("cols", Json::Num(cols as f64)),
                ("rows", Json::Num(rows as f64)),
            ],
        );
    }
    let context = window.area.create_pango_context();
    display::paint(
        cr,
        width,
        height,
        &window.style,
        &context,
        window.background,
        &window.ops,
    );
}

fn draw(params: &Json) -> Result<Json, String> {
    let background = display::color_or(params, "background", DEFAULT_BACKGROUND);
    let foreground = display::color_or(params, "foreground", DEFAULT_FOREGROUND);
    let ops = display::ops_from(params, foreground)?;
    with_window(|window| {
        window.background = background;
        window.foreground = foreground;
        window.ops = ops;
        window.area.queue_draw();
        Json::Null
    })
}

fn set_title(params: &Json) -> Result<Json, String> {
    let title = display::text(params, "title", "navigisto");
    with_window(|window| {
        window.window.set_title(Some(&title));
        Json::Null
    })
}

fn set_clipboard(params: &Json) -> Result<Json, String> {
    let text = display::text(params, "text", "");
    with_window(|window| {
        window.window.clipboard().set_text(&text);
        Json::Null
    })
}

/// Read the clipboard and put what it held on the wire as an event.
///
/// A clipboard read is asynchronous in GTK 4, and an answer this host waited
/// for would be a host that stopped drawing the page while a person pasted:
/// so the answer is an event, and the browser puts it wherever it is asking
/// for a line when it arrives.
fn paste() -> Result<Json, String> {
    let clipboard = with_window(|window| window.window.clipboard())?;
    clipboard.read_text_async(None::<&gio::Cancellable>, |result| match result {
        Ok(Some(text)) => event("paste", vec![("text", Json::string(text.as_ref()))]),
        Ok(None) => event("paste", vec![("text", Json::string(""))]),
        Err(reason) => event(
            "paste",
            vec![
                ("text", Json::string("")),
                ("error", Json::string(&reason.to_string())),
            ],
        ),
    });
    Ok(Json::Null)
}

fn close() -> Result<Json, String> {
    WINDOW.with(|slot| {
        if let Some(window) = slot.borrow_mut().take() {
            window.window.close();
        }
    });
    quit();
    Ok(Json::Null)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_method_this_window_does_not_have_is_a_reason() {
        assert!(call("gui-glow", &Json::Null).is_err());
    }

    #[test]
    fn a_window_without_a_display_says_so() {
        WINDOW.with(|slot| *slot.borrow_mut() = None);
        match call("gui-draw", &Json::Null) {
            Err(reason) => assert!(reason.contains("no window")),
            Ok(_) => panic!("a drawing with no window is not a drawing"),
        }
    }
}
