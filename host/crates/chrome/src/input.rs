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

use anansi_input::{Chord, Key as ChordKey};
use anansi_view::{
    Cursor, ImeEvent, KeyEvent, KeyState, Modifiers, Point, PointerButton, PointerEvent,
    ScrollEvent, ViewId, WheelEvent,
};

use crate::claims::KeyClaims;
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

/// The prefix that makes a line a pointer entering a prompt row.
///
/// A traditional context menu follows the pointer: entering a row names its id so
/// the core moves the selection there, keeping mouse and keyboard on one row.  The
/// id is JSON-quoted for the same reason a click's is.
pub(crate) const PROMPT_HOVER_PREFIX: &str = "prompt.hover ";

/// The prefix that makes a line a click on a tab in the strip.
///
/// The tab rows do the hit test, so the line carries the core's node id and the
/// gesture the person made (`activate`, `close`, `collapse` or `move`), not window
/// coordinates.  A move also carries the target id and placement.  It is not a
/// page input: there is no view under a tab, and the host routes it to the core's
/// tab tree paths.
pub(crate) const TAB_PREFIX: &str = "tab ";

/// The whole line the tab strip's + button writes.
///
/// It carries no id and no coordinates: the button hit-tests itself and asks for a
/// new tab, and the host sends the core the same `new-tab` command the keyboard
/// uses.  The word is separate from `tab ` so the two tab lines stay readable.
pub(crate) const NEW_TAB_LINE: &str = "new-tab";

/// The whole line the clickable back history button writes.
///
/// The button hit-tests itself and asks for the core's `back` command; the host
/// routes the line as the same command event a keyboard binding sends (ADR-113).
pub(crate) const BACK_LINE: &str = "back";

/// The whole line the clickable forward history button writes.
pub(crate) const FORWARD_LINE: &str = "forward";

/// The prefix that makes a line the display the window is on.
///
/// The window is the only process that knows its surface's scale and the display's
/// monitors; it reports both as one JSON line after `ready` and again whenever they
/// change, so the host can attach and present pages at the resolution the window has
/// (M7-04, ADR-083).
pub(crate) const DISPLAY_PREFIX: &str = "display ";

/// The prefix that makes a line the page area's new size.
///
/// The window owns the page area's allocation, so it reports the logical width and
/// height the frame is drawn in whenever they change; the host sends it to the core,
/// which owns the frame's layout and resizes it to fill the space.
pub(crate) const SIZE_PREFIX: &str = "size ";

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

    /// Write a pointer entering a prompt row, as the line the host reads.
    pub(crate) fn prompt_hover(&self, id: &str) {
        let Ok(id) = serde_json::to_string(id) else {
            return;
        };
        let _ = self.line(&format!("{PROMPT_HOVER_PREFIX}{id}"));
    }

    /// Write a tab-strip gesture the person made, as the line the host reads.
    ///
    /// The id is the core's node id and `action` is `activate`, `close` or
    /// `collapse`; the line is one JSON object so the host reads it the same way it
    /// reads a prompt row's id.
    pub(crate) fn tab_click(&self, id: u64, action: &str) {
        let _ = self.line(&format!(
            "{TAB_PREFIX}{{\"tab\":{id},\"action\":\"{action}\"}}"
        ));
    }

    /// Write a tab drag that landed on `target` with `placement`, as the line the
    /// host reads.
    ///
    /// A null target is the top-level end of the root run; `placement` is
    /// `before`, `after` or `into`.
    pub(crate) fn tab_move(&self, id: u64, target: Option<u64>, placement: &str) {
        let target = target.map_or_else(|| "null".to_owned(), |target| target.to_string());
        let _ = self.line(&format!(
            "{TAB_PREFIX}{{\"tab\":{id},\"action\":\"move\",\"target\":{target},\"placement\":\"{placement}\"}}"
        ));
    }

    /// Write the click on the tab strip's + button, as the word the host reads.
    pub(crate) fn new_tab(&self) {
        let _ = self.line(NEW_TAB_LINE);
    }

    /// Write a click on the back history button, as the word the host reads.
    pub(crate) fn back(&self) {
        let _ = self.line(BACK_LINE);
    }

    /// Write a click on the forward history button, as the word the host reads.
    pub(crate) fn forward(&self) {
        let _ = self.line(FORWARD_LINE);
    }

    /// Write one input event, as the line the host reads (ADR-045).
    fn input(&self, input: &PageInput) {
        let Ok(json) = serde_json::to_string(input) else {
            return;
        };
        let _ = self.line(&format!("{INPUT_PREFIX}{json}"));
    }

    /// Write the display the window is on: its monitors and its surface's scale.
    ///
    /// One line of JSON after `ready`, and one more each time the display changes.  A
    /// host too old to know the line ignores it, and the window's picture is unchanged
    /// by the write failing (M7-04, ADR-083).
    pub(crate) fn display(&self, info: &crate::display::DisplayInfo) {
        let Ok(json) = serde_json::to_string(info) else {
            return;
        };
        let _ = self.line(&format!("{DISPLAY_PREFIX}{json}"));
    }

    /// Write the page area's logical size, for the core's frame layout.
    pub(crate) fn page_size(&self, width: i32, height: i32) {
        let _ = self.line(&format!(
            "{SIZE_PREFIX}{{\"width\":{width},\"height\":{height}}}"
        ));
    }
}

/// One signal the toolkit's input method emitted while filtering one key press.
///
/// GTK's `GtkIMContext` speaks signals and the engine contract speaks [`ImeEvent`]:
/// this is the small vocabulary between them, kept apart from both so the translation
/// can be tested without a display or an input method (see [`ImeState::feed`]).
#[derive(Clone, Debug, PartialEq, Eq)]
enum ImeSignal {
    /// The method's current pre-edit text, with its cursor in characters when GTK
    /// reported one.
    Preedit {
        /// The pre-edit text as the method has it now.
        text: String,
        /// The cursor's position inside `text`, in characters.
        cursor: Option<u32>,
    },
    /// The method committed `text`.
    Commit(String),
    /// The method ended its pre-edit.
    End,
}

/// What the window should do with one key press after its input method saw it.
///
/// Two answers, because an input method can both take a key and leave one alone, and a
/// core-claimed key can still need a cancelled composition reported first:
///
/// - [`ImeAnswer::Composed`] -- the method consumed the key as composition; the events
///   name the pre-edit or commit to show, and no [`PageEvent::Key`] goes to the page.
/// - [`ImeAnswer::Pass`] -- the key is an ordinary page key; any events in it (a
///   cancelled pre-edit when a core-claimed key interrupted a composition) are emitted
///   first and then the key and its text are sent as they always were.
#[derive(Clone, Debug, PartialEq)]
enum ImeAnswer {
    /// The method consumed the key as composition.
    Composed(Vec<ImeEvent>),
    /// The key is an ordinary page key, with any events to emit first.
    Pass(Vec<ImeEvent>),
}

/// The composition state between key presses, translated from toolkit signals.
///
/// The window's input method is a producer for [`PageEvent::Ime`]: a pre-edit becomes
/// `ImeEvent::Preedit`, a commit becomes `ImeEvent::Commit`, and a composition that
/// ends without a commit becomes `ImeEvent::Cancelled`.  GTK's own simple context also
/// consumes every printable key and emits it as a commit with no pre-edit (the
/// measurement in ADR-078); that is ordinary typing and is passed through as the key
/// and text it always was, so a key the core's map does not claim still reaches the page
/// as a key press.
#[derive(Clone, Debug, Default)]
struct ImeState {
    /// Whether a pre-edit is on screen: between the first non-empty pre-edit and its
    /// commit or cancellation.
    active: bool,
}

impl ImeState {
    /// Feed the signals one key press produced and answer what the page should see.
    ///
    /// `typed` is what the key would have typed on its own (`page_text`), used to tell
    /// GTK's ordinary commit of a printable key from a composition's commit.  A batch
    /// of signals that is only `Commit(typed)` with no pre-edit before or during it is
    /// ordinary typing, ignored here so [`PageEvent::Key`] and [`PageEvent::Text`] are
    /// sent as they always were.
    fn feed(&mut self, signals: &[ImeSignal], typed: Option<&str>) -> ImeAnswer {
        if signals.is_empty() {
            return ImeAnswer::Pass(Vec::new());
        }
        let has_preedit = signals
            .iter()
            .any(|signal| matches!(signal, ImeSignal::Preedit { text, .. } if !text.is_empty()));
        let has_commit = signals
            .iter()
            .any(|signal| matches!(signal, ImeSignal::Commit(_)));
        let has_end = signals
            .iter()
            .any(|signal| matches!(signal, ImeSignal::End));
        // Ordinary typing: GTK's simple context commits the very character the key
        // would have typed, with no pre-edit around it and no end (ADR-078's `t`).
        let ordinary = !self.active
            && !has_preedit
            && !has_end
            && signals.iter().all(|signal| match signal {
                ImeSignal::Commit(text) => typed == Some(text.as_str()),
                ImeSignal::Preedit { text, .. } => text.is_empty(),
                ImeSignal::End => false,
            });
        if ordinary {
            return ImeAnswer::Pass(Vec::new());
        }
        let mut events = Vec::new();
        let mut preedit_now = false;
        let mut ended = false;
        for signal in signals {
            match signal {
                ImeSignal::Preedit { text, cursor } => {
                    if text.is_empty() {
                        preedit_now = false;
                    } else {
                        preedit_now = true;
                        events.push(ImeEvent::Preedit {
                            text: text.clone(),
                            cursor: *cursor,
                        });
                    }
                }
                ImeSignal::Commit(text) => {
                    events.push(ImeEvent::Commit { text: text.clone() });
                }
                ImeSignal::End => ended = true,
            }
        }
        if has_commit {
            self.active = false;
        } else if ended || !preedit_now {
            if self.active || has_preedit {
                events.push(ImeEvent::Cancelled);
            }
            self.active = false;
        } else {
            self.active = true;
        }
        ImeAnswer::Composed(events)
    }

    /// Forget the composition because a key the core claims (or a click) interrupted
    /// it, answering the cancellation the page needs to drop its pre-edit.
    fn cancel(&mut self) -> Vec<ImeEvent> {
        if self.active {
            self.active = false;
            vec![ImeEvent::Cancelled]
        } else {
            Vec::new()
        }
    }
}

/// The window's input-method producer: a GTK input context and the state between keys.
///
/// The context is the display's own (`GtkIMMulticontext`: ibus or fcitx where the
/// session names one, XIM on X11, the simple context where neither exists).  It is
/// filtered by hand inside the key controller rather than attached with
/// `set_im_context`, so the controller always sees the key and can consult the core's
/// claims *before* the method does (ADR-083).  A claimed key cancels a pre-edit and
/// goes to the host as a key; an unclaimed key is offered to the method, which may
/// compose it or leave it as ordinary typing.
struct ImeProducer {
    /// The display's input method context.
    context: gtk::IMMulticontext,
    /// The composition state the next key continues.
    state: ImeState,
    /// What the context's signals queued during the current `filter_keypress` call.
    signals: Rc<RefCell<Vec<ImeSignal>>>,
}

impl ImeProducer {
    /// Build the display's input method context for `area`, and wire its signals.
    fn new(area: &gtk::DrawingArea) -> Self {
        let context = gtk::IMMulticontext::new();
        context.set_client_widget(Some(area));
        let signals: Rc<RefCell<Vec<ImeSignal>>> = Rc::new(RefCell::new(Vec::new()));
        {
            let signals = Rc::clone(&signals);
            context.connect_commit(move |_context, text| {
                signals
                    .borrow_mut()
                    .push(ImeSignal::Commit(text.to_owned()));
            });
        }
        {
            let signals = Rc::clone(&signals);
            context.connect_preedit_changed(move |context| {
                let (text, _attributes, cursor) = context.preedit_string();
                signals.borrow_mut().push(ImeSignal::Preedit {
                    text: text.to_string(),
                    cursor: u32::try_from(cursor).ok(),
                });
            });
        }
        {
            let signals = Rc::clone(&signals);
            context.connect_preedit_end(move |_context| {
                signals.borrow_mut().push(ImeSignal::End);
            });
        }
        Self {
            context,
            state: ImeState::default(),
            signals,
        }
    }

    /// Answer one key press: the core's claim first, then the input method.
    ///
    /// A claimed key (`claimed`) never reaches the method: an active pre-edit is
    /// cancelled and its `ImeEvent::Cancelled` is answered in the pass-through, so the
    /// key itself reaches the host's router as a [`PageEvent::Key`].  An unclaimed key
    /// is offered to the method through `filter_keypress`; its signals are translated
    /// by [`ImeState::feed`].
    fn answer(
        &mut self,
        event: Option<&gtk::gdk::Event>,
        typed: Option<&str>,
        claimed: bool,
    ) -> ImeAnswer {
        if claimed {
            let events = self.state.cancel();
            if !events.is_empty() {
                self.context.reset();
                self.signals.borrow_mut().clear();
            }
            return ImeAnswer::Pass(events);
        }
        let Some(event) = event else {
            return ImeAnswer::Pass(Vec::new());
        };
        self.signals.borrow_mut().clear();
        let consumed = self.context.filter_keypress(event);
        let signals: Vec<ImeSignal> = self.signals.borrow_mut().drain(..).collect();
        if !consumed && signals.is_empty() {
            return ImeAnswer::Pass(Vec::new());
        }
        self.state.feed(&signals, typed)
    }

    /// Cancel an active composition (a click or a wheel took the keyboard), answering
    /// the cancellation event to send the focused view.
    fn cancel(&mut self) -> Vec<ImeEvent> {
        let events = self.state.cancel();
        if !events.is_empty() {
            self.context.reset();
            self.signals.borrow_mut().clear();
        }
        events
    }
}

/// The canonical chord a toolkit key press spells, as the compiled keymap keys it.
///
/// The spelling is [`Chord::canonical`]'s, which is the core's and the host's; an
/// unknown key has no chord and is therefore never claimed by the core's grammar.
fn chord_of_key(key: gtk::gdk::Key, modifiers: gtk::gdk::ModifierType) -> Option<Chord> {
    use gtk::gdk::ModifierType as Gdk;
    let name = page_key(key)?;
    let key: ChordKey = ChordKey::parse(&name).ok()?;
    let mut chord = Chord::new(key);
    if modifiers.contains(Gdk::CONTROL_MASK) {
        chord = chord.with_control();
    }
    if modifiers.contains(Gdk::ALT_MASK)
        || modifiers.contains(Gdk::SUPER_MASK)
        || modifiers.contains(Gdk::META_MASK)
    {
        chord = chord.with_meta();
    }
    // A single character already carries Shift in its keyval (`Shift+h` is `H`,
    // `Shift+1` is `!`, `Shift+comma` is `<`), so the toolkit's mask must not be
    // added a second time.  The keymap spells those chords by the character
    // itself (`"H"`, `"!"`, `"M-<"`); a named key is where `S-` belongs (`S-TAB`,
    // `S-LEFT`, `S-F3`).
    if modifiers.contains(Gdk::SHIFT_MASK) && !matches!(key, ChordKey::Char(_)) {
        chord = chord.with_shift();
    }
    Some(chord)
}

/// Connect the page area's controllers: keys, pointer, clicks and the wheel.
///
/// The key controller belongs to the window, so it sees a key even when the pointer is
/// outside the page area; the other three belong to the drawing area, because their
/// coordinates are the page area's points (ADR-045).  Everything the controllers keep
/// between events -- the keys the page has been told are down, the pane the pointer is
/// over, the view a button went down in -- lives in this call, so a window has exactly
/// one of each.
pub(crate) struct Surface<'a> {
    /// The window the key controller belongs to.
    pub(crate) window: &'a gtk::Window,
    /// The page area the pointer controllers belong to.
    pub(crate) area: &'a gtk::DrawingArea,
    /// The loop the empty window's quit ends.
    pub(crate) main_loop: &'a gtk::glib::MainLoop,
}

/// Connect the page area's controllers: keys, pointer, clicks and the wheel.
pub(crate) fn connect_controllers(
    surface: &Surface<'_>,
    panes: &Rc<RefCell<Vec<Pane>>>,
    outbox: &Rc<Outbox>,
    claims: &Rc<RefCell<KeyClaims>>,
    closed: &Rc<Cell<bool>>,
    pointer: &Pointer,
) {
    let window = surface.window;
    let area = surface.area;
    let main_loop = surface.main_loop;
    let ime = Rc::new(RefCell::new(ImeProducer::new(area)));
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
        let pressed_claims = Rc::clone(claims);
        let pressed_ime = Rc::clone(&ime);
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
        keys.connect_key_pressed(move |controller, key, code, modifiers| {
            let mut emit = |input: PageInput| pressed_outbox.input(&input);
            let mut down = down.borrow_mut();
            // The toolkit's key event as the input method filters it.  The controller
            // gives the keyval and the modifiers above; the event is how GTK's input
            // method sees the same press (ADR-083).
            let current = controller.current_event();
            let claims = pressed_claims.borrow();
            let mut answer = |typed: Option<&str>, claimed: bool| {
                pressed_ime
                    .borrow_mut()
                    .answer(current.as_ref(), typed, claimed)
            };
            let close = key_pressed(
                &pressed_panes.borrow(),
                &mut down,
                &quit_prefix,
                KeyPress {
                    key,
                    code,
                    modifiers,
                },
                &claims,
                &mut answer,
                &mut emit,
            );
            drop(claims);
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
    {
        let motion = gtk::EventControllerMotion::new();
        let motion_panes = Rc::clone(panes);
        let motion_outbox = Rc::clone(outbox);
        let over = Rc::clone(&pointer.hovered);
        let motion_area = area.clone();
        let motion_cursor = Rc::clone(&pointer.cursor);
        motion.connect_motion(move |controller, x, y| {
            let (x, y) = frame_point(&motion_area, x, y);
            let modifiers = page_modifiers(controller.current_event_state());
            let mut over = over.borrow_mut();
            let live = motion_panes.borrow();
            match pane_at(&live, x, y) {
                Some((view, point)) => {
                    let cursor = live
                        .iter()
                        .find(|pane| pane.view() == view)
                        .and_then(Pane::cursor)
                        .unwrap_or_default();
                    apply_cursor(&motion_area, &motion_cursor, Some(cursor));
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
                    apply_cursor(&motion_area, &motion_cursor, None);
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
        let over = Rc::clone(&pointer.hovered);
        let leave_area = area.clone();
        let leave_cursor = Rc::clone(&pointer.cursor);
        motion.connect_leave(move |_controller| {
            apply_cursor(&leave_area, &leave_cursor, None);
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
        let click_ime = Rc::clone(&ime);
        let held = Rc::clone(&pressed);
        let press_area = area.clone();
        let press_cursor = Rc::clone(&pointer.cursor);
        clicks.connect_pressed(move |gesture, presses, x, y| {
            let (x, y) = frame_point(&press_area, x, y);
            let Some(button) = pointer_button(gesture.current_button()) else {
                return;
            };
            let click_count = u8::try_from(presses).unwrap_or(1).max(1);
            let live = click_panes.borrow();
            let Some((view, point)) = pane_at(&live, x, y) else {
                // The page area can have background around the frame or between
                // panes.  It is still outside a page, and a click there must close
                // an open prompt; the host ignores this when no prompt is open.
                click_outbox.prompt_outside();
                return;
            };
            let cursor = live
                .iter()
                .find(|pane| pane.view() == view)
                .and_then(Pane::cursor)
                .unwrap_or_default();
            apply_cursor(&press_area, &press_cursor, Some(cursor));
            // A click takes the keyboard from a composition: the page must drop its
            // pre-edit rather than keep composing into a field nobody is pointing at.
            for event in click_ime.borrow_mut().cancel() {
                if let Some(focused) = focused_view(&live) {
                    click_outbox.input(&PageInput::new(focused, PageEvent::Ime(event)));
                }
            }
            drop(live);
            *held.borrow_mut() = Some(view);
            let modifiers = page_modifiers(gesture.current_event_state());
            click_outbox.input(&PageInput::new(
                view,
                PageEvent::Pointer(
                    PointerEvent::pressed(point, button)
                        .with_click_count(click_count)
                        .with_modifiers(modifiers),
                ),
            ));
        });
        let panes = Rc::clone(&panes);
        let outbox = Rc::clone(&outbox);
        let release_area = area.clone();
        clicks.connect_released(move |gesture, presses, x, y| {
            let (x, y) = frame_point(&release_area, x, y);
            let Some(button) = pointer_button(gesture.current_button()) else {
                return;
            };
            let Some(view) = pressed.borrow_mut().take() else {
                return;
            };
            let click_count = u8::try_from(presses).unwrap_or(1).max(1);
            let point = pane_point(&panes.borrow(), view, x, y);
            let modifiers = page_modifiers(gesture.current_event_state());
            outbox.input(&PageInput::new(
                view,
                PageEvent::Pointer(
                    PointerEvent::released(point, button)
                        .with_click_count(click_count)
                        .with_modifiers(modifiers),
                ),
            ));
        });
        area.add_controller(clicks);
    }

    {
        let panes = Rc::clone(panes);
        let outbox = Rc::clone(outbox);
        let over = Rc::clone(&pointer.hovered);
        let scroll_ime = Rc::clone(&ime);
        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::BOTH_AXES);
        scroll.connect_scroll(move |controller, dx, dy| {
            let hovered = over.borrow().to_owned();
            let live = panes.borrow();
            let Some(view) = scroll_target(hovered, &live) else {
                return gtk::glib::Propagation::Proceed;
            };
            // A wheel moves on from a composition the way a click does: a pre-edit is
            // dropped, not scrolled away from under the person's eyes.
            let events = scroll_ime.borrow_mut().cancel();
            if !events.is_empty()
                && let Some(focused) = focused_view(&live)
            {
                for event in events {
                    outbox.input(&PageInput::new(focused, PageEvent::Ime(event)));
                }
            }
            drop(live);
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

/// The pointer state the window keeps between events: where the pointer is, and the
/// cursor shape the toolkit is currently showing.
///
/// One value so the controllers and the window's poll loop share it without passing
/// two parallel handles around (ADR-092).
#[derive(Clone)]
pub(crate) struct Pointer {
    /// The view and point the pointer last entered.
    pub(crate) hovered: Rc<RefCell<Option<Hover>>>,
    /// The cursor shape currently applied to the page area.
    pub(crate) cursor: Rc<Cell<Option<Cursor>>>,
}

/// What the pointer last entered: the view and point the page was told, plus the point in
/// the page area it was at.
///
/// The frame point is the one a later state change has to be checked against: a view id
/// can survive a layout change while the rectangle under the pointer belongs to another
/// pane.
#[derive(Clone, Copy, Debug)]
pub(crate) struct Hover {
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

/// Set `area`'s pointer shape, remembering the last one so a moved pointer with
/// the same shape costs no toolkit call.
fn apply_cursor(area: &gtk::DrawingArea, state: &Rc<Cell<Option<Cursor>>>, cursor: Option<Cursor>) {
    if state.get() == cursor {
        return;
    }
    area.set_cursor_from_name(cursor.map(Cursor::name));
    state.set(cursor);
}

/// Apply the pointer shape of the pane under the pointer when the state changed.
///
/// A page can change its cursor without the pointer moving -- a click focuses a
/// field and turns the arrow into an I-beam -- so the window re-reads the shape
/// under the remembered point whenever new panes arrive.
pub(crate) fn refresh_cursor(
    area: &gtk::DrawingArea,
    panes: &[Pane],
    hovered: Option<&Hover>,
    state: &Rc<Cell<Option<Cursor>>>,
) {
    let cursor = hovered
        .and_then(|hover| pane_at(panes, hover.frame_x, hover.frame_y))
        .map(|(view, _)| {
            panes
                .iter()
                .find(|pane| pane.view() == view)
                .and_then(Pane::cursor)
                .unwrap_or_default()
        });
    apply_cursor(area, state, cursor);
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

/// One toolkit key press as the controller reports it.
///
/// A value rather than three parameters because [`key_pressed`] already takes the
/// panes, the held-key set, the claims and the two ways to emit; grouping the key's own
/// facts keeps the helper's signature readable and its unit tests above the lint's
/// argument limit.
#[derive(Clone, Copy)]
struct KeyPress {
    /// The keyval the toolkit reported.
    key: gtk::gdk::Key,
    /// The toolkit's hardware key code, or zero when it gave none.
    code: u32,
    /// The modifier mask the toolkit reported.
    modifiers: gtk::gdk::ModifierType,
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
    press: KeyPress,
    claims: &KeyClaims,
    ime: &mut impl FnMut(Option<&str>, bool) -> ImeAnswer,
    emit: &mut impl FnMut(PageInput),
) -> bool {
    let KeyPress {
        key,
        code,
        modifiers,
    } = press;
    // Every key is the page area's until the host's compiled keymap says otherwise:
    // the view is the one the key went down in, or the focused one for a new key.  A
    // repeat keeps the view its press went to even if the core moved focus while it
    // was held (ADR-045).
    let Some(focused) = focused_view(panes) else {
        let control = modifiers.contains(gtk::gdk::ModifierType::CONTROL_MASK);
        return quit_sequence(quit_prefix, key.to_unicode(), control);
    };
    quit_prefix.set(false);
    // The two-pass input method (ADR-083): the host's claim set is consulted before
    // the toolkit's method sees the key.  A chord the core's grammar claims cancels
    // any composition and reaches the host as a key; every other key is the method's
    // to compose or leave as ordinary typing.
    let claimed =
        chord_of_key(key, modifiers).is_some_and(|chord| claims.claims(&chord.canonical()));
    let typed = page_text(key, page_modifiers(modifiers));
    match ime(typed.as_deref(), claimed) {
        ImeAnswer::Composed(events) => {
            for event in events {
                emit(PageInput::new(focused, PageEvent::Ime(event)));
            }
            // The method consumed the key: the page never saw a press, so there is no
            // entry in `held` and no release to send later.
            return false;
        }
        ImeAnswer::Pass(events) => {
            for event in events {
                emit(PageInput::new(focused, PageEvent::Ime(event)));
            }
        }
    }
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
        Hover, ImeAnswer, ImeSignal, ImeState, KeyPress, chord_of_key, held_index, key_pressed,
        key_target, page_key, page_modifiers, page_text, pane_at, pane_point, pointer_button,
        quit_sequence, scroll_event, scroll_target,
    };
    use crate::claims::KeyClaims;
    use crate::page_input::{PageEvent, PageInput};
    use crate::window::Pane;
    use anansi_view::{ImeEvent, KeyEvent, KeyState};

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
            KeyPress {
                key: Key::g,
                code: 0,
                modifiers: ModifierType::empty(),
            },
            &KeyClaims::none(),
            &mut |_, _| ImeAnswer::Pass(Vec::new()),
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
            KeyPress {
                key: Key::F5,
                code: 0,
                modifiers: ModifierType::empty(),
            },
            &KeyClaims::none(),
            &mut |_, _| ImeAnswer::Pass(Vec::new()),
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
            KeyPress {
                key: Key::x,
                code: 0,
                modifiers: ModifierType::CONTROL_MASK,
            },
            &KeyClaims::none(),
            &mut |_, _| ImeAnswer::Pass(Vec::new()),
            &mut |input| emitted.push(input),
        );
        assert!(!close, "C-x is half a chord");
        assert!(prefix.get());
        let close = key_pressed(
            &empty,
            &mut held,
            &prefix,
            KeyPress {
                key: Key::c,
                code: 0,
                modifiers: ModifierType::CONTROL_MASK,
            },
            &KeyClaims::none(),
            &mut |_, _| ImeAnswer::Pass(Vec::new()),
            &mut |input| emitted.push(input),
        );
        assert!(close, "C-x C-c closes a window with no page");
        assert!(emitted.is_empty(), "there is no view to receive a key");
    }

    #[test]
    fn an_ime_contexts_ordinary_commit_is_typing_and_a_preedit_is_a_composition() {
        // GTK 4.16's simple context commits every printable key (`Commit("t")`) with no
        // pre-edit: that is ordinary typing, not an IME event.  A dead key emits a
        // pre-edit first, which is a composition, and its completion is a commit.
        let mut state = ImeState::default();
        assert_eq!(
            state.feed(&[ImeSignal::Commit("t".to_owned())], Some("t")),
            ImeAnswer::Pass(Vec::new()),
            "a printable key's own commit is passed through as the key and text it was"
        );
        assert_eq!(
            state.feed(&[ImeSignal::Commit("t".to_owned())], None),
            ImeAnswer::Composed(vec![ImeEvent::Commit {
                text: "t".to_owned()
            }]),
            "a commit the key did not type is a composition's"
        );

        let mut state = ImeState::default();
        assert_eq!(
            state.feed(
                &[ImeSignal::Preedit {
                    text: "´".to_owned(),
                    cursor: Some(1),
                }],
                None
            ),
            ImeAnswer::Composed(vec![ImeEvent::Preedit {
                text: "´".to_owned(),
                cursor: Some(1),
            }]),
            "a dead key's pre-edit is shown"
        );
        assert_eq!(
            state.feed(
                &[
                    ImeSignal::Preedit {
                        text: String::new(),
                        cursor: Some(0),
                    },
                    ImeSignal::End,
                    ImeSignal::Commit("é".to_owned()),
                ],
                Some("e"),
            ),
            ImeAnswer::Composed(vec![ImeEvent::Commit {
                text: "é".to_owned()
            }]),
            "the completion commits the composed character and does not resend the key"
        );

        // A composition that ends without a commit is a cancellation, and so is one
        // that is interrupted: both drop the pre-edit the page is showing.
        let mut state = ImeState::default();
        assert_eq!(
            state.feed(
                &[ImeSignal::Preedit {
                    text: "にほん".to_owned(),
                    cursor: Some(3),
                }],
                Some("n")
            ),
            ImeAnswer::Composed(vec![ImeEvent::Preedit {
                text: "にほん".to_owned(),
                cursor: Some(3),
            }])
        );
        assert_eq!(
            state.feed(&[ImeSignal::End], None),
            ImeAnswer::Composed(vec![ImeEvent::Cancelled])
        );
        assert_eq!(
            state.cancel(),
            Vec::<ImeEvent>::new(),
            "after an ending there is no composition left to cancel"
        );
    }

    #[test]
    fn a_shifted_character_does_not_gain_a_second_shift_modifier() {
        use gtk4::gdk::{Key, ModifierType};

        assert_eq!(
            chord_of_key(Key::H, ModifierType::SHIFT_MASK).map(|chord| chord.canonical()),
            Some("H".to_owned()),
            "Shift+h is the capital the keymap spells H, not S-H"
        );
        assert_eq!(
            chord_of_key(Key::less, ModifierType::ALT_MASK | ModifierType::SHIFT_MASK)
                .map(|chord| chord.canonical()),
            Some("M-<".to_owned()),
            "Alt+Shift+comma is the Emacs M-<, with no duplicate shift"
        );
        assert_eq!(
            chord_of_key(Key::exclam, ModifierType::SHIFT_MASK).map(|chord| chord.canonical()),
            Some("!".to_owned()),
            "Shift+1 is the character it types"
        );
        assert_eq!(
            chord_of_key(Key::Tab, ModifierType::SHIFT_MASK).map(|chord| chord.canonical()),
            Some("S-TAB".to_owned()),
            "a named key keeps its shift: S-TAB is not TAB"
        );
    }

    #[test]
    fn the_hosts_claim_set_is_consulted_before_the_method() {
        use gtk4::gdk::{Key, ModifierType};

        // `g` is a bound chord (reload in the emacs scheme), `C-x` opens a prefix; a
        // dead key is not bound at all.  The claim set is the host's answer, so the
        // window never needs the keymap itself.
        let claims = KeyClaims::from_chords(["g", "C-x", "ESC"]);
        assert_eq!(
            chord_of_key(Key::g, ModifierType::empty()).map(|chord| chord.canonical()),
            Some("g".to_owned())
        );
        assert_eq!(
            chord_of_key(Key::x, ModifierType::CONTROL_MASK).map(|chord| chord.canonical()),
            Some("C-x".to_owned())
        );
        assert_eq!(
            chord_of_key(Key::dead_acute, ModifierType::empty()),
            None,
            "a dead key has no chord, so the core cannot claim it"
        );

        let panes = [one_pane(0, 0, 200, 100)];
        let prefix = Cell::new(false);
        let mut held = Vec::new();
        let mut emitted = Vec::new();
        let mut state = ImeState::default();
        let mut answer = |key: Key, modifiers: ModifierType| {
            let typed = page_text(key, page_modifiers(modifiers));
            let claimed =
                chord_of_key(key, modifiers).is_some_and(|chord| claims.claims(&chord.canonical()));
            if claimed {
                return ImeAnswer::Pass(state.cancel());
            }
            if key == Key::dead_acute {
                return state.feed(
                    &[ImeSignal::Preedit {
                        text: "´".to_owned(),
                        cursor: Some(1),
                    }],
                    typed.as_deref(),
                );
            }
            ImeAnswer::Pass(Vec::new())
        };

        // The dead key is unclaimed: the method composes it, no Key line is written,
        // and nothing is held for a release.
        key_pressed(
            &panes,
            &mut held,
            &prefix,
            KeyPress {
                key: Key::dead_acute,
                code: 0,
                modifiers: ModifierType::empty(),
            },
            &claims,
            &mut |_, _| answer(Key::dead_acute, ModifierType::empty()),
            &mut |input| emitted.push(input),
        );
        assert_eq!(
            emitted,
            vec![PageInput::new(
                ViewId::new(1),
                PageEvent::Ime(ImeEvent::Preedit {
                    text: "´".to_owned(),
                    cursor: Some(1)
                })
            )],
            "the pre-edit reaches the page and the key does not"
        );
        assert!(held.is_empty(), "a composed key has no press to release");

        // `g` is claimed even while the method has a pre-edit: the composition is
        // cancelled, the pre-edit drops, and `g` reaches the host's router as a key.
        emitted.clear();
        key_pressed(
            &panes,
            &mut held,
            &prefix,
            KeyPress {
                key: Key::g,
                code: 0,
                modifiers: ModifierType::empty(),
            },
            &claims,
            &mut |_, _| answer(Key::g, ModifierType::empty()),
            &mut |input| emitted.push(input),
        );
        assert_eq!(
            emitted,
            vec![
                PageInput::new(ViewId::new(1), PageEvent::Ime(ImeEvent::Cancelled)),
                PageInput::new(
                    ViewId::new(1),
                    PageEvent::Key(KeyEvent {
                        key: "g".to_owned(),
                        state: KeyState::Pressed,
                        repeat: false,
                        modifiers: Modifiers::NONE,
                        native_code: None,
                    })
                ),
                PageInput::new(ViewId::new(1), PageEvent::Text("g".to_owned())),
            ],
            "the claimed key cancels the pre-edit and still reaches the core's path"
        );
        assert_eq!(held.len(), 1, "the claimed key is held for its release");
    }
}
