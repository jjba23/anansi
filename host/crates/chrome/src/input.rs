// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The window's input: what the toolkit saw on the page area, as the page's events.
//!
//! The window translates, and the host routes.  GTK's event controllers report a motion,
//! a click, a wheel or trackpad delta, a key press and the text a key commits, and this
//! module turns each into one [`PageInput`] -- the view the event belongs to and the
//! event in `anansi_view`'s vocabulary -- which the host sends to the view's engine
//! or, when the core's compiled keymap claims it, back to the core as a command
//! (ADR-045, ADR-048).  The window keeps no page grammar of its own: `C-x C-c` is the
//! core's `quit` like every other bound chord.  Its one local sequence is the empty
//! window's `C-x C-c`, where no view exists to address a key to.
//!
//! # Why the controllers and the wire are one module
//!
//! They are one path and one set of rules.  The view an event is for is decided here --
//! the pane under the pointer, the pane the core focused, or the pane a press was
//! remembered in -- and so are a key's name, its repeat, its release, its hardware code
//! and the text it commits.  A caller that could connect the controllers without them
//! would have to repeat every one of those decisions, so `connect_controllers` is the
//! only way in and the helpers below stay private to it.  Every event leaves through one
//! `Outbox`, which is what makes a line a line: two controllers sharing the pipe would
//! eventually put one event's bytes inside another's (ADR-045).
//!
//! This module has no policy.  It does not focus a view (the core does), it does not know
//! what a click means to a page, and it does not decide which keys are bound: the
//! compiled snapshot lives in the host, and every key the page area sees is a key the
//! host has not claimed.

use std::cell::{Cell, RefCell};
use std::io::Write;
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;

use anansi_view::{
    KeyEvent, KeyState, Modifiers, Point, PointerButton, PointerEvent, ScrollEvent, ViewId,
    WheelEvent,
};

use crate::page_input::{PageEvent, PageInput};
use crate::window::{Pane, Placement};

/// The prefix that makes a line on the window's output an input event.
///
/// Every other line is a word (`ready`, `closed`), so the pipe stays readable at both
/// ends: the host reads one line, and a line that is not one of the words is an event it
/// can hand to the engine (ADR-045).
pub(crate) const INPUT_PREFIX: &str = "input ";

/// The prefix that makes a line a prompt row the person clicked.
///
/// The window's GTK labels do the hit test, so the line carries the row's id and
/// nothing else.  It is not a page input: there is no view under a row, and the host
/// routes it to the core's open prompt.
pub(crate) const PROMPT_PREFIX: &str = "prompt ";

/// The prefix that makes a line a click on a tab in the strip.
///
/// The tab labels do the hit test, so the line carries the core's tab id and the
/// action the click asked for (`activate` or `close`), not window coordinates.  It is
/// not a page input: there is no view under a tab, and the host routes it to the
/// core's tab switch and close paths.
pub(crate) const TAB_PREFIX: &str = "tab ";

/// The window's one writer to the host.
///
/// Every line the window says -- `ready`, `closed`, an error and every input event --
/// goes through here, from the thread that owns the GTK loop.  One writer is what makes a
/// line a line: the state reader only reads, and two writers sharing a pipe would
/// eventually put one line's bytes inside another's (ADR-045).  A write that fails is a
/// host that is gone, and the window has nothing to say to a host that is gone.
#[derive(Debug)]
pub(crate) struct Outbox {
    output: RefCell<std::io::Stdout>,
}

impl Outbox {
    /// The process's standard output, flushed line by line.
    pub(crate) fn new() -> Self {
        Self {
            output: RefCell::new(std::io::stdout()),
        }
    }

    /// Write `line` and flush it: the host is reading.
    pub(crate) fn line(&self, line: &str) -> std::io::Result<()> {
        let mut output = self.output.borrow_mut();
        output
            .write_all(format!("{line}\n").as_bytes())
            .and_then(|()| output.flush())
    }

    /// Write the prompt row a click chose, as the line the host reads.
    ///
    /// The row's id is JSON-quoted because an id is an arbitrary string and the line
    /// is one line.  The id, not the position, is what survives a prompt refresh.
    pub(crate) fn prompt_row(&self, id: &str) {
        let Ok(id) = serde_json::to_string(id) else {
            return;
        };
        let _ = self.line(&format!("{PROMPT_PREFIX}{id}"));
    }

    /// Write a click outside every prompt row, as the line the host reads.
    pub(crate) fn prompt_outside(&self) {
        let _ = self.line(&format!("{PROMPT_PREFIX}outside"));
    }

    /// Write a tab-strip click the person made, as the line the host reads.
    ///
    /// The id is the core's tab id and `action` is `activate` or `close`; the line is
    /// one JSON object so the host reads it the same way it reads a prompt row's id.
    pub(crate) fn tab_click(&self, id: u64, action: &str) {
        let _ = self.line(&format!(
            "{TAB_PREFIX}{{\"tab\":{id},\"action\":\"{action}\"}}"
        ));
    }

    /// Write one input event, as the line the host reads (ADR-045).
    fn input(&self, input: &PageInput) {
        let Ok(json) = serde_json::to_string(input) else {
            return;
        };
        let _ = self.line(&format!("{INPUT_PREFIX}{json}"));
    }
}

/// Connect the page area's controllers: keys, pointer, clicks and the wheel.
///
/// The key controller belongs to the window, so it sees a key even when the pointer is
/// outside the page area; the other three belong to the drawing area, because their
/// coordinates are the page area's points (ADR-045).  Everything the controllers keep
/// between events -- the keys the page has been told are down, the pane the pointer is
/// over, the view a button went down in -- lives in this call, so a window has exactly
/// one of each.
pub(crate) fn connect_controllers(
    window: &gtk::Window,
    area: &gtk::DrawingArea,
    panes: &Rc<RefCell<Vec<Pane>>>,
    outbox: &Rc<Outbox>,
    closed: &Rc<Cell<bool>>,
    main_loop: &gtk::glib::MainLoop,
) {
    let keys = gtk::EventControllerKey::new();
    {
        let window = window.clone();
        let closed = Rc::clone(closed);
        let main_loop = main_loop.clone();
        // The one local sequence left: with no page there is no view to address, so
        // `C-x C-c` has nowhere to go on the compiled path and closes the empty window
        // exactly as M0 did.  Once a pane is focused, every key, including this one,
        // is the host's compiled map (ADR-048).
        let quit_prefix = Rc::new(Cell::new(false));
        let pressed_panes = Rc::clone(panes);
        let pressed_outbox = Rc::clone(outbox);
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
            let mut emit = |input: PageInput| pressed_outbox.input(&input);
            let mut down = down.borrow_mut();
            let close = key_pressed(
                &pressed_panes.borrow(),
                &mut down,
                &quit_prefix,
                key,
                code,
                modifiers,
                &mut emit,
            );
            drop(down);
            if close {
                closed.set(true);
                window.close();
                main_loop.quit();
            }
            gtk::glib::Propagation::Stop
        });
        let outbox = Rc::clone(outbox);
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
    // their own, so the page the wheel turns is the page under the pointer.  The frame's
    // point is kept as well as the view, because a state can replace the panes while the
    // pointer stands still; a wheel re-runs the hit test against the panes that exist now.
    let hovered: Rc<RefCell<Option<Hover>>> = Rc::new(RefCell::new(None));
    {
        let motion = gtk::EventControllerMotion::new();
        let motion_panes = Rc::clone(panes);
        let motion_outbox = Rc::clone(outbox);
        let over = Rc::clone(&hovered);
        let motion_area = area.clone();
        motion.connect_motion(move |controller, x, y| {
            let (x, y) = frame_point(&motion_area, x, y);
            let modifiers = page_modifiers(controller.current_event_state());
            let mut over = over.borrow_mut();
            match pane_at(&motion_panes.borrow(), x, y) {
                Some((view, point)) => {
                    let seen = over
                        .as_ref()
                        .and_then(|hover| hover.view)
                        .map(|(view, _)| view);
                    if seen != Some(view) {
                        if let Some((old_view, old_point)) =
                            over.as_mut().and_then(|hover| hover.view.take())
                        {
                            motion_outbox.input(&PageInput::new(
                                old_view,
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
                    *over = Some(Hover {
                        view: Some((view, point)),
                        frame_x: x,
                        frame_y: y,
                    });
                }
                None => {
                    if let Some((old_view, old_point)) =
                        over.as_mut().and_then(|hover| hover.view.take())
                    {
                        motion_outbox.input(&PageInput::new(
                            old_view,
                            PageEvent::Pointer(
                                PointerEvent::left(old_point).with_modifiers(modifiers),
                            ),
                        ));
                    }
                    // The pointer is still on the page area, perhaps over a gap or
                    // outside every pane while a state is between layouts: keep its
                    // frame position so a wheel can be hit-tested when panes arrive.
                    match over.as_mut() {
                        Some(hover) => {
                            hover.frame_x = x;
                            hover.frame_y = y;
                        }
                        None => {
                            *over = Some(Hover {
                                view: None,
                                frame_x: x,
                                frame_y: y,
                            });
                        }
                    }
                }
            }
        });
        let outbox = Rc::clone(outbox);
        let over = Rc::clone(&hovered);
        motion.connect_leave(move |_controller| {
            if let Some((view, point)) = over.borrow_mut().take().and_then(|hover| hover.view) {
                outbox.input(&PageInput::new(
                    view,
                    PageEvent::Pointer(PointerEvent::left(point)),
                ));
            }
        });
        area.add_controller(motion);
    }

    {
        let panes = Rc::clone(panes);
        let outbox = Rc::clone(outbox);
        // Which view the button that is down belongs to: a release can happen outside the
        // pane it was pressed in, and the page that got the press must get the release.
        let pressed: Rc<RefCell<Option<ViewId>>> = Rc::new(RefCell::new(None));
        let clicks = gtk::GestureClick::new();
        // Every button, including the back and forward ones: a page may ask for them.
        clicks.set_button(0);
        let click_panes = Rc::clone(&panes);
        let click_outbox = Rc::clone(&outbox);
        let held = Rc::clone(&pressed);
        let press_area = area.clone();
        clicks.connect_pressed(move |gesture, _presses, x, y| {
            let (x, y) = frame_point(&press_area, x, y);
            let Some(button) = pointer_button(gesture.current_button()) else {
                return;
            };
            let Some((view, point)) = pane_at(&click_panes.borrow(), x, y) else {
                // The page area can have background around the frame or between
                // panes.  It is still outside a page, and a click there must close
                // an open prompt; the host ignores this when no prompt is open.
                click_outbox.prompt_outside();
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
        let release_area = area.clone();
        clicks.connect_released(move |gesture, _presses, x, y| {
            let (x, y) = frame_point(&release_area, x, y);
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
        let panes = Rc::clone(panes);
        let outbox = Rc::clone(outbox);
        let over = Rc::clone(&hovered);
        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::BOTH_AXES);
        scroll.connect_scroll(move |controller, dx, dy| {
            let hovered = over.borrow().to_owned();
            let Some(view) = scroll_target(hovered, &panes.borrow()) else {
                return gtk::glib::Propagation::Proceed;
            };
            // A wheel turns in notches and a trackpad in points: the contract has one
            // event of each shape, and the toolkit says which one it reported (ADR-045).
            if let Some(event) = scroll_event(
                controller.unit(),
                dx,
                dy,
                page_modifiers(controller.current_event_state()),
            ) {
                outbox.input(&PageInput::new(view, event));
            }
            gtk::glib::Propagation::Stop
        });
        area.add_controller(scroll);
    }
}

/// Whether this key completes the empty-session `C-x C-c` quit, updating the
/// half-typed prefix as it goes.
///
/// It is the only key grammar the window still owns, and only while there is no
/// pane: a page with the keyboard sends every key to the host's compiled map
/// (ADR-048).  The character and the control flag are passed separately so the
/// rule can be tested without a display or a toolkit event.
fn quit_sequence(prefix: &Cell<bool>, character: Option<char>, control: bool) -> bool {
    let starts = control && character == Some('x');
    let completes = control && character == Some('c') && prefix.get();
    prefix.set(starts);
    completes
}

/// The pane the core says has the keyboard, if it has said one.
fn focused_view(panes: &[Pane]) -> Option<ViewId> {
    panes.iter().find(|pane| pane.focused()).map(Pane::view)
}

/// What the pointer last entered: the view and point the page was told, plus the point in
/// the page area it was at.
///
/// The frame point is the one a later state change has to be checked against: a view id
/// can survive a layout change while the rectangle under the pointer belongs to another
/// pane.
#[derive(Clone, Copy, Debug)]
struct Hover {
    /// The view the pointer is in, with the point in that view's coordinates, or `None`
    /// while it is on the page area but not over a pane (a gap between panes).
    view: Option<(ViewId, Point)>,
    /// The point in the page area's coordinates.  It survives a move into a gap: a
    /// state that puts a pane there can then be hit-tested without another motion.
    frame_x: f64,
    frame_y: f64,
}

/// Which pane a wheel or trackpad gesture turns: the pane now under the pointer, or the
/// focused pane when the pointer is outside every pane or has never entered one.
///
/// Wheel events carry no coordinates of their own, so the remembered frame point is
/// checked against the panes as they are now.  A state can remove, move or swap panes
/// under a stationary pointer; the event goes to the pane that is there at the wheel, not
/// to a closed view or the view that happened to be there before (ADR-045).
fn scroll_target(hovered: Option<Hover>, panes: &[Pane]) -> Option<ViewId> {
    hovered
        .and_then(|hover| pane_at(panes, hover.frame_x, hover.frame_y))
        .map(|(view, _)| view)
        .or_else(|| focused_view(panes))
}

/// Turn one toolkit scroll into the page's event, if it moved at all.
///
/// A wheel is reported in notches and a trackpad in points: the toolkit's
/// [`ScrollUnit`](gtk::gdk::ScrollUnit) says which, and the contract keeps them as two
/// shapes instead of making one pretend to be the other (ADR-045).  A zero delta is
/// a scroll report that moved nothing, so it is not an event a page receives.
fn scroll_event(
    unit: gtk::gdk::ScrollUnit,
    delta_x: f64,
    delta_y: f64,
    modifiers: Modifiers,
) -> Option<PageEvent> {
    match unit {
        gtk::gdk::ScrollUnit::Wheel => {
            let (delta_x, delta_y) = (delta_x.round() as i32, delta_y.round() as i32);
            (delta_x != 0 || delta_y != 0).then(|| {
                PageEvent::Wheel(WheelEvent::new(delta_x, delta_y).with_modifiers(modifiers))
            })
        }
        _ => (delta_x != 0.0 || delta_y != 0.0)
            .then(|| PageEvent::Scroll(ScrollEvent::changed(delta_x, delta_y))),
    }
}

/// The point a toolkit event reported, in the frame's coordinates.
///
/// The page area draws the core's frame at its own points, placed by
/// `crate::window::Placement`: a window larger than the frame centres it and one smaller
/// clips it, so the point the toolkit reports has to cross back into the frame's space
/// before it is hit-tested.  That subtraction is the whole translation, which is what keeps
/// a click on the pixel the person saw under the pointer whatever size the window is.
fn frame_point(area: &gtk::DrawingArea, x: f64, y: f64) -> (f64, f64) {
    Placement::new(area.width(), area.height()).point_in_frame(x, y)
}

/// The pane at `(x, y)` in the frame, and that point in the view's own coordinates.
///
/// The page area draws the frame's rectangles without a scale, so a frame point is a
/// point on the page: a pane's rectangle is its hit area and a click lands on the pixel
/// that was drawn under it (ADR-045).  The point is the view's own -- the pane's origin
/// subtracted -- because that is the coordinate space the engine's input contract uses.
fn pane_at(panes: &[Pane], x: f64, y: f64) -> Option<(ViewId, Point)> {
    let (x, y) = (x.floor(), y.floor());
    panes.iter().find_map(|pane| {
        let rect = pane.rect();
        let (left, top) = (f64::from(rect.x), f64::from(rect.y));
        let (right, bottom) = (
            left + f64::from(rect.width()),
            top + f64::from(rect.height()),
        );
        (x >= left && y >= top && x < right && y < bottom)
            .then(|| (pane.view(), Point::new((x - left) as i32, (y - top) as i32)))
    })
}

/// The point inside `view`'s pane nearest to `(x, y)`.
///
/// A release can happen outside the pane its press was in -- a selection dragged past the
/// edge is the common one -- and the page that received the press must receive the
/// release, so the coordinate is clamped into the pane instead of dropped.
fn pane_point(panes: &[Pane], view: ViewId, x: f64, y: f64) -> Point {
    let Some(pane) = panes.iter().find(|pane| pane.view() == view) else {
        return Point::ORIGIN;
    };
    let rect = pane.rect();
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

/// Handle one key press from the toolkit, emitting the events a focused page gets
/// and answering whether the empty window should close.
///
/// It is the body the GTK controller calls, with the toolkit's window removed: the
/// fallback, the press/repeat bookkeeping and the key-plus-text pair are the real
/// translation, so a test can send `g`, `F5` or the empty `C-x C-c` without a display
/// or synthetic keyboard input.  `emit` is the one write path; production passes the
/// `Outbox`, a test passes a vector.
fn key_pressed(
    panes: &[Pane],
    held: &mut Vec<(u32, gtk::gdk::Key, ViewId)>,
    quit_prefix: &Cell<bool>,
    key: gtk::gdk::Key,
    code: u32,
    modifiers: gtk::gdk::ModifierType,
    emit: &mut impl FnMut(PageInput),
) -> bool {
    // Every key is the page area's until the host's compiled keymap says otherwise:
    // the view is the one the key went down in, or the focused one for a new key.  A
    // repeat keeps the view its press went to even if the core moved focus while it
    // was held (ADR-045).
    let Some(focused) = focused_view(panes) else {
        let control = modifiers.contains(gtk::gdk::ModifierType::CONTROL_MASK);
        return quit_sequence(quit_prefix, key.to_unicode(), control);
    };
    quit_prefix.set(false);
    if let Some((view, repeat)) = key_target(held, Some(focused), code, key) {
        if !repeat {
            held.push((code, key, view));
        }
        send_key(emit, view, key, code, modifiers, repeat);
    }
    false
}

/// Send a key press, and the text it commits, to `view`.
fn send_key(
    emit: &mut impl FnMut(PageInput),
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
        emit(PageInput::new(view, PageEvent::Key(event)));
    }
    if let Some(text) = page_text(key, modifiers) {
        emit(PageInput::new(view, PageEvent::Text(text)));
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

#[cfg(test)]
mod tests {
    //! The input path's values, without a display: a pane is hit where it is drawn, a
    //! release is clamped into its pane, a key is named by what it types, and a held key
    //! stays with the pane that saw it go down.

    use std::cell::Cell;

    use anansi_view::{
        Modifiers, Point, PointerButton, Rect, ScrollEvent, Size, ViewId, WheelEvent,
    };
    use gtk4::gdk;

    use super::{
        Hover, held_index, key_pressed, key_target, page_key, page_modifiers, page_text, pane_at,
        pane_point, pointer_button, quit_sequence, scroll_event, scroll_target,
    };
    use crate::page_input::PageEvent;
    use crate::window::Pane;

    /// One view's pane, at `(x, y)` sized `width` by `height`.
    fn one_pane(x: i32, y: i32, width: u32, height: u32) -> Pane {
        Pane::new(
            ViewId::new(1),
            Rect::new(x, y, Size::new(width, height)),
            true,
        )
    }

    #[test]
    fn a_wheel_is_notches_and_a_trackpad_is_points() {
        use gtk4::gdk::ScrollUnit;

        let control = Modifiers::new().with_control();
        assert_eq!(
            scroll_event(ScrollUnit::Wheel, 1.4, -2.6, control),
            Some(PageEvent::Wheel(
                WheelEvent::new(1, -3).with_modifiers(control)
            )),
            "a wheel's notches are rounded and keep the modifiers that were held"
        );
        assert_eq!(
            scroll_event(ScrollUnit::Wheel, 0.2, -0.2, Modifiers::NONE),
            None,
            "a wheel report that moved less than a notch moved nothing"
        );
        assert_eq!(
            scroll_event(ScrollUnit::Surface, 12.5, -40.25, control),
            Some(PageEvent::Scroll(ScrollEvent::changed(12.5, -40.25))),
            "a trackpad's points stay fractional, and its contract has no modifiers"
        );
        assert_eq!(
            scroll_event(ScrollUnit::Surface, 0.0, 0.0, control),
            None,
            "a trackpad report that moved no points is not an event"
        );
    }

    #[test]
    fn a_wheel_is_hit_tested_against_the_panes_that_exist_now() {
        let focused = Pane::new(ViewId::new(1), Rect::new(0, 0, Size::new(640, 800)), true);
        let other = Pane::new(
            ViewId::new(2),
            Rect::new(640, 0, Size::new(640, 800)),
            false,
        );
        let hover = |view, x, y| Hover {
            view: (view != 0).then(|| (ViewId::new(view), Point::new(10, 10))),
            frame_x: x,
            frame_y: y,
        };
        assert_eq!(
            scroll_target(
                Some(hover(2, 700.0, 100.0)),
                &[focused.clone(), other.clone()]
            ),
            Some(ViewId::new(2)),
            "the pane under the pointer wins over the one with the keyboard"
        );
        assert_eq!(
            scroll_target(None, &[focused.clone(), other.clone()]),
            Some(ViewId::new(1)),
            "outside every pane the focused page still scrolls"
        );
        assert_eq!(
            scroll_target(Some(hover(2, 700.0, 100.0)), std::slice::from_ref(&focused)),
            Some(ViewId::new(1)),
            "a hover over a pane that has gone away falls back to the focused page"
        );

        // The same views with their rectangles swapped: the remembered view 2 still
        // exists, but the pointer at (700, 100) is now over view 1, which must get the
        // wheel even though view 2 has the keyboard.
        let moved = [
            Pane::new(
                ViewId::new(1),
                Rect::new(640, 0, Size::new(640, 800)),
                false,
            ),
            Pane::new(ViewId::new(2), Rect::new(0, 0, Size::new(640, 800)), true),
        ];
        assert_eq!(
            scroll_target(Some(hover(2, 700.0, 100.0)), &moved),
            Some(ViewId::new(1)),
            "a pane that moved out from under the pointer does not keep the wheel"
        );

        // The pointer stood in a gap between panes (no hovered view), then a state
        // widened view 1 under it while view 2 kept the keyboard: the remembered frame
        // point, not the focus fallback, decides the wheel.
        let gap_resolved = [
            Pane::new(ViewId::new(1), Rect::new(0, 0, Size::new(640, 800)), false),
            Pane::new(ViewId::new(2), Rect::new(640, 0, Size::new(640, 800)), true),
        ];
        assert_eq!(
            scroll_target(Some(hover(0, 600.0, 100.0)), &gap_resolved),
            Some(ViewId::new(1)),
            "a pointer in a gap keeps its place when the layout changes under it"
        );
        assert_eq!(
            scroll_target(None, std::slice::from_ref(&other)),
            None,
            "with no focused pane there is no page to scroll"
        );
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
    fn the_empty_window_quits_only_on_the_complete_sequence() {
        let prefix = Cell::new(false);
        assert!(
            !quit_sequence(&prefix, Some('x'), true),
            "C-x is half a chord"
        );
        assert!(prefix.get(), "C-x opens the sequence");
        assert!(quit_sequence(&prefix, Some('c'), true), "C-x C-c quits");
        assert!(!prefix.get(), "the sequence starts over after it completes");

        assert!(
            !quit_sequence(&prefix, Some('f'), true),
            "C-x C-f is not a quit"
        );
        assert!(
            !quit_sequence(&prefix, Some('c'), true),
            "the prefix was abandoned"
        );
        assert!(
            !quit_sequence(&prefix, Some('x'), false),
            "bare x is not a prefix"
        );
    }

    #[test]
    fn a_focused_page_gets_g_and_f5_but_an_empty_window_gets_the_quit_fallback() {
        use gtk4::gdk::{Key, ModifierType};

        let panes = [one_pane(0, 0, 200, 100)];
        let prefix = Cell::new(false);
        let mut held = Vec::new();
        let mut emitted = Vec::new();

        let close = key_pressed(
            &panes,
            &mut held,
            &prefix,
            Key::g,
            0,
            ModifierType::empty(),
            &mut |input| emitted.push(input),
        );
        assert!(!close, "g is a page key, not a window command");
        assert_eq!(emitted.len(), 2, "g is a key press and its text");
        assert_eq!(emitted[0].view(), ViewId::new(1));
        assert!(matches!(
            emitted[0].event(),
            PageEvent::Key(event) if event.key == "g" && !event.repeat
        ));
        assert_eq!(emitted[1].event(), &PageEvent::Text("g".to_owned()));
        assert_eq!(held.len(), 1, "the press is held for its release");

        emitted.clear();
        held.clear();
        let close = key_pressed(
            &panes,
            &mut held,
            &prefix,
            Key::F5,
            0,
            ModifierType::empty(),
            &mut |input| emitted.push(input),
        );
        assert!(!close);
        assert_eq!(emitted.len(), 1, "a function key types no text");
        assert!(matches!(
            emitted[0].event(),
            PageEvent::Key(event) if event.key == "F5"
        ));

        // With no pane there is no view to address, so the one local fallback runs:
        // C-x alone does nothing, C-x C-c asks the window to close, and no input line
        // is written because there is no page to receive one.
        let empty = [];
        let prefix = Cell::new(false);
        let mut held = Vec::new();
        let mut emitted = Vec::new();
        let close = key_pressed(
            &empty,
            &mut held,
            &prefix,
            Key::x,
            0,
            ModifierType::CONTROL_MASK,
            &mut |input| emitted.push(input),
        );
        assert!(!close, "C-x is half a chord");
        assert!(prefix.get());
        let close = key_pressed(
            &empty,
            &mut held,
            &prefix,
            Key::c,
            0,
            ModifierType::CONTROL_MASK,
            &mut |input| emitted.push(input),
        );
        assert!(close, "C-x C-c closes a window with no page");
        assert!(emitted.is_empty(), "there is no view to receive a key");
    }
}
