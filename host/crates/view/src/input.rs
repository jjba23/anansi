// anansi-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The input a backend forwards to its engine.
//!
//! README.md, invariant 3 is the rule this module makes structural: *"Input has a
//! fast path.  Pointer, wheel, text, IME and unbound keys go from the view backend to
//! the engine directly."*  So the vocabulary here is the engine's, not the browser's:
//! there is no keymap, no mode, no binding, no "current buffer" and no command.  A
//! backend hands one of these values to [`Engine`](crate::Engine) and that is the end
//! of the journey -- a caller who wanted to route a keystroke through the core would
//! have to add a method to the engine trait, which is a design change and not a
//! mistake someone can make by accident.
//!
//! Two of the six exist because the platforms have two: a wheel reports *notches*
//! (integers, and a wheel's notch is what a wheel has), while a scroll reports a
//! *gesture* whose deltas are fractional pixels and whose phase says whether this is
//! the beginning, the middle or the end of it.  Both end up in the engine; neither is
//! a substitute for the other.
//!
//! Coordinates here are logical points relative to the view's top-left corner, the
//! same space as [`Rect`](crate::Rect), so the host can forward a position without
//! converting it and the engine without asking which unit it received.

use crate::geometry::Point;

/// Which modifier keys were held when an input event happened.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Modifiers {
    /// The shift key.
    pub shift: bool,
    /// The control key.
    pub control: bool,
    /// The alt key, or option on a Mac.
    pub alt: bool,
    /// The logo key: super on Linux and BSD, command on macOS, Windows on Windows.
    pub logo: bool,
}

impl Modifiers {
    /// No modifiers held.
    pub const NONE: Self = Self {
        shift: false,
        control: false,
        alt: false,
        logo: false,
    };

    /// No modifiers held.
    #[must_use]
    pub const fn new() -> Self {
        Self::NONE
    }

    /// These modifiers plus shift.
    #[must_use]
    pub const fn with_shift(self) -> Self {
        Self {
            shift: true,
            ..self
        }
    }

    /// These modifiers plus control.
    #[must_use]
    pub const fn with_control(self) -> Self {
        Self {
            control: true,
            ..self
        }
    }

    /// These modifiers plus alt.
    #[must_use]
    pub const fn with_alt(self) -> Self {
        Self { alt: true, ..self }
    }

    /// These modifiers plus logo.
    #[must_use]
    pub const fn with_logo(self) -> Self {
        Self { logo: true, ..self }
    }

    /// Whether no modifier was held.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        !self.shift && !self.control && !self.alt && !self.logo
    }
}

/// The pointer's shape over a view, in the vocabulary a page's CSS `cursor`
/// uses.
///
/// The engine owns the page and therefore knows which shape the page asked for:
/// a link is a pointing hand, a text field an I-beam, a resize handle a double
/// arrow.  The window owns the toolkit's cursor and is the only process that can
/// show one.  This value is the whole contract between them, and [`Cursor::name`]
/// is both the CSS keyword and the cursor-theme name the window looks up, so no
/// engine invents a toolkit cursor and no backend maps one twice.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Cursor {
    /// The platform's default arrow.
    #[default]
    Default,
    /// A link or other clickable control.
    Pointer,
    /// A context menu is available.
    ContextMenu,
    /// Context-sensitive help is available.
    Help,
    /// The page is busy but still interactive.
    Progress,
    /// The page or application is busy.
    Wait,
    /// A cell may be selected.
    Cell,
    /// A precise-selection crosshair.
    Crosshair,
    /// Text may be selected.
    Text,
    /// Vertical text may be selected.
    VerticalText,
    /// A shortcut or alias will be created.
    Alias,
    /// Something will be copied.
    Copy,
    /// Something can be moved.
    Move,
    /// Dropping here is not allowed.
    NoDrop,
    /// The action is not allowed.
    NotAllowed,
    /// Something can be grabbed.
    Grab,
    /// Something is being grabbed.
    Grabbing,
    /// The east edge can be resized.
    EastResize,
    /// The north edge can be resized.
    NorthResize,
    /// The north-east corner can be resized.
    NorthEastResize,
    /// The north-west corner can be resized.
    NorthWestResize,
    /// The south edge can be resized.
    SouthResize,
    /// The south-east corner can be resized.
    SouthEastResize,
    /// The south-west corner can be resized.
    SouthWestResize,
    /// The west edge can be resized.
    WestResize,
    /// An east-west splitter can be resized.
    EastWestResize,
    /// A north-south splitter can be resized.
    NorthSouthResize,
    /// A north-east/south-west splitter can be resized.
    NorthEastSouthWestResize,
    /// A north-west/south-east splitter can be resized.
    NorthWestSouthEastResize,
    /// A table column can be resized.
    ColumnResize,
    /// A table row can be resized.
    RowResize,
    /// The content can be scrolled in any direction.
    AllScroll,
    /// The content can be zoomed in.
    ZoomIn,
    /// The content can be zoomed out.
    ZoomOut,
}

impl Cursor {
    /// The cursor's name: the CSS keyword and the toolkit's cursor-theme name.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Default => "default",
            Self::Pointer => "pointer",
            Self::ContextMenu => "context-menu",
            Self::Help => "help",
            Self::Progress => "progress",
            Self::Wait => "wait",
            Self::Cell => "cell",
            Self::Crosshair => "crosshair",
            Self::Text => "text",
            Self::VerticalText => "vertical-text",
            Self::Alias => "alias",
            Self::Copy => "copy",
            Self::Move => "move",
            Self::NoDrop => "no-drop",
            Self::NotAllowed => "not-allowed",
            Self::Grab => "grab",
            Self::Grabbing => "grabbing",
            Self::EastResize => "e-resize",
            Self::NorthResize => "n-resize",
            Self::NorthEastResize => "ne-resize",
            Self::NorthWestResize => "nw-resize",
            Self::SouthResize => "s-resize",
            Self::SouthEastResize => "se-resize",
            Self::SouthWestResize => "sw-resize",
            Self::WestResize => "w-resize",
            Self::EastWestResize => "ew-resize",
            Self::NorthSouthResize => "ns-resize",
            Self::NorthEastSouthWestResize => "nesw-resize",
            Self::NorthWestSouthEastResize => "nwse-resize",
            Self::ColumnResize => "col-resize",
            Self::RowResize => "row-resize",
            Self::AllScroll => "all-scroll",
            Self::ZoomIn => "zoom-in",
            Self::ZoomOut => "zoom-out",
        }
    }

    /// The cursor a CSS keyword or cursor-theme name names, or [`Cursor::Default`]
    /// for a name outside the vocabulary (`auto`, a custom URL, an unknown cursor).
    #[must_use]
    pub fn from_name(name: &str) -> Self {
        match name.trim().to_ascii_lowercase().as_str() {
            "pointer" | "hand" => Self::Pointer,
            "context-menu" => Self::ContextMenu,
            "help" => Self::Help,
            "progress" => Self::Progress,
            "wait" => Self::Wait,
            "cell" => Self::Cell,
            "crosshair" => Self::Crosshair,
            "text" | "ibeam" => Self::Text,
            "vertical-text" => Self::VerticalText,
            "alias" => Self::Alias,
            "copy" => Self::Copy,
            "move" | "fleur" => Self::Move,
            "no-drop" => Self::NoDrop,
            "not-allowed" => Self::NotAllowed,
            "grab" => Self::Grab,
            "grabbing" => Self::Grabbing,
            "e-resize" => Self::EastResize,
            "n-resize" => Self::NorthResize,
            "ne-resize" => Self::NorthEastResize,
            "nw-resize" => Self::NorthWestResize,
            "s-resize" => Self::SouthResize,
            "se-resize" => Self::SouthEastResize,
            "sw-resize" => Self::SouthWestResize,
            "w-resize" => Self::WestResize,
            "ew-resize" | "east-west-resize" => Self::EastWestResize,
            "ns-resize" | "north-south-resize" => Self::NorthSouthResize,
            "nesw-resize" => Self::NorthEastSouthWestResize,
            "nwse-resize" => Self::NorthWestSouthEastResize,
            "col-resize" | "column-resize" => Self::ColumnResize,
            "row-resize" => Self::RowResize,
            "all-scroll" => Self::AllScroll,
            "zoom-in" => Self::ZoomIn,
            "zoom-out" => Self::ZoomOut,
            _ => Self::Default,
        }
    }
}

/// What a pointer did.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum PointerAction {
    /// The pointer entered the view.
    Entered,
    /// The pointer left the view.
    Left,
    /// The pointer moved inside the view.
    Moved,
    /// A button was pressed.
    Pressed,
    /// A button was released.
    Released,
}

/// Which pointer button an event is about.
///
/// Named by what it *is* rather than by where it sits on a mouse, because a trackpad,
/// a pen and a touchscreen all produce these five and the platform's numbering differs
/// between them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum PointerButton {
    /// The primary button: the left one on a mouse.
    Primary,
    /// The secondary button: the right one on a mouse.
    Secondary,
    /// The middle button.
    Middle,
    /// The "back" button on a mouse that has one.
    Back,
    /// The "forward" button.
    Forward,
}

/// A pointer event, in the view's own coordinates.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PointerEvent {
    /// What the pointer did.
    pub action: PointerAction,
    /// Where it happened, in logical points from the view's top-left corner.
    pub position: Point,
    /// The button the action is about, for [`PointerAction::Pressed`] and
    /// [`PointerAction::Released`].
    pub button: Option<PointerButton>,
    /// How many consecutive clicks of this button the event completes: `1` for a
    /// single click, `2` for a double click and `3` for a triple click.
    ///
    /// It is `1` on an event that is not a click as well, so a reader never has
    /// to treat zero as a special value; an engine uses it only where a click
    /// count means something (selection and click activation).
    pub click_count: u8,
    /// The modifiers that were held.
    pub modifiers: Modifiers,
}

impl PointerEvent {
    /// The pointer moved to `position`.
    #[must_use]
    pub const fn moved(position: Point) -> Self {
        Self {
            action: PointerAction::Moved,
            position,
            button: None,
            click_count: 1,
            modifiers: Modifiers::NONE,
        }
    }

    /// The pointer entered the view at `position`.
    #[must_use]
    pub const fn entered(position: Point) -> Self {
        Self {
            action: PointerAction::Entered,
            position,
            button: None,
            click_count: 1,
            modifiers: Modifiers::NONE,
        }
    }

    /// The pointer left the view from `position`.
    #[must_use]
    pub const fn left(position: Point) -> Self {
        Self {
            action: PointerAction::Left,
            position,
            button: None,
            click_count: 1,
            modifiers: Modifiers::NONE,
        }
    }

    /// `button` was pressed at `position`.
    #[must_use]
    pub const fn pressed(position: Point, button: PointerButton) -> Self {
        Self {
            action: PointerAction::Pressed,
            position,
            button: Some(button),
            click_count: 1,
            modifiers: Modifiers::NONE,
        }
    }

    /// `button` was released at `position`.
    #[must_use]
    pub const fn released(position: Point, button: PointerButton) -> Self {
        Self {
            action: PointerAction::Released,
            position,
            button: Some(button),
            click_count: 1,
            modifiers: Modifiers::NONE,
        }
    }

    /// The same event with `modifiers` held.
    #[must_use]
    pub const fn with_modifiers(self, modifiers: Modifiers) -> Self {
        Self { modifiers, ..self }
    }

    /// The same event completing `click_count` consecutive clicks.
    #[must_use]
    pub const fn with_click_count(self, click_count: u8) -> Self {
        Self {
            click_count: if click_count == 0 { 1 } else { click_count },
            ..self
        }
    }
}

/// A wheel event: how many notches the wheel turned.
///
/// Positive `delta_y` is down and positive `delta_x` is right, which is the direction
/// the content moves on screen and the one every engine's wheel event uses.  A notch is
/// an integer because that is what a wheel has; a trackpad's fractional scrolling is a
/// [`ScrollEvent`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct WheelEvent {
    /// Notches to the right (positive) or the left (negative).
    pub delta_x: i32,
    /// Notches down (positive) or up (negative).
    pub delta_y: i32,
    /// The modifiers that were held.
    pub modifiers: Modifiers,
}

impl WheelEvent {
    /// The wheel turned `delta_x` notches right and `delta_y` notches down.
    #[must_use]
    pub const fn new(delta_x: i32, delta_y: i32) -> Self {
        Self {
            delta_x,
            delta_y,
            modifiers: Modifiers::NONE,
        }
    }

    /// The same event with `modifiers` held.
    #[must_use]
    pub const fn with_modifiers(self, modifiers: Modifiers) -> Self {
        Self { modifiers, ..self }
    }
}

/// Whether a key went down or came up.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum KeyState {
    /// The key was pressed.
    Pressed,
    /// The key was released.
    Released,
}

/// A key event, as the platform named the key.
///
/// `key` is the platform's key name (`"a"`, `"Return"`, `"F1"`, `"Left"`), not a
/// translated character: a key that produces text produces a
/// [`text`](crate::ViewBackend::text) event beside this one, and a key that only has a
/// meaning to the engine (a shortcut in a page) must not be turned into text on the
/// way.  Normalising the platform's key names into one vocabulary belongs to the
/// input router, above this contract.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct KeyEvent {
    /// The platform's name for the key.
    pub key: String,
    /// Whether it went down or came up.
    pub state: KeyState,
    /// Whether this is an auto-repeat of a key that is already down.
    pub repeat: bool,
    /// The modifiers that were held.
    pub modifiers: Modifiers,
    /// The platform's hardware code for the key, when the caller has one.
    ///
    /// The name is what this contract routes on; the code is what an engine needs to tell
    /// a page *which physical key* it was, which is a different question: `Shift+2` types
    /// `"@"` and is still the `2` key, and a page's `KeyboardEvent.code` asks the second
    /// one.  `None` is a caller with no hardware code (a composed character, a unit test).
    pub native_code: Option<u32>,
}

impl KeyEvent {
    /// `key` was pressed.
    #[must_use]
    pub fn pressed(key: impl Into<String>) -> Self {
        Self {
            key: key.into(),
            state: KeyState::Pressed,
            repeat: false,
            modifiers: Modifiers::NONE,
            native_code: None,
        }
    }

    /// `key` was released.
    #[must_use]
    pub fn released(key: impl Into<String>) -> Self {
        Self {
            key: key.into(),
            state: KeyState::Released,
            repeat: false,
            modifiers: Modifiers::NONE,
            native_code: None,
        }
    }

    /// `key` repeated, which a keyboard does while a key is held down.
    #[must_use]
    pub fn repeated(key: impl Into<String>) -> Self {
        Self {
            key: key.into(),
            state: KeyState::Pressed,
            repeat: true,
            modifiers: Modifiers::NONE,
            native_code: None,
        }
    }

    /// The same event with `modifiers` held.
    #[must_use]
    pub fn with_modifiers(self, modifiers: Modifiers) -> Self {
        Self { modifiers, ..self }
    }

    /// The same event carrying the platform's hardware code for the key.
    #[must_use]
    pub fn with_native_code(self, code: u32) -> Self {
        Self {
            native_code: Some(code),
            ..self
        }
    }
}

/// An input method event: text being composed, committed, or abandoned.
///
/// A composition is three phases and not one string, because an engine needs to know
/// the difference: a pre-edit is text the user is still building (the page shows it,
/// but it is not in the field yet), a commit is text that is now real, and a
/// cancellation takes the pre-edit away.  Sending only the committed text would make
/// CJK typing look like a paste, which is how a browser loses a user's first
/// keystroke on every word.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum ImeEvent {
    /// The composition started or its pre-edit text changed.
    Preedit {
        /// The pre-edit text as the input method wrote it.
        text: String,
        /// The cursor's position inside `text`, in characters, when the input method
        /// reports one.
        cursor: Option<u32>,
    },
    /// The composition was committed as `text`.
    Commit {
        /// The text that is now in the field.
        text: String,
    },
    /// The composition was cancelled and its pre-edit text is gone.
    Cancelled,
}

impl ImeEvent {
    /// A pre-edit of `text` with the cursor at its end, which is the common case.
    #[must_use]
    pub fn preedit(text: impl Into<String>) -> Self {
        Self::Preedit {
            text: text.into(),
            cursor: None,
        }
    }

    /// A pre-edit of `text` with the cursor at `cursor`.
    #[must_use]
    pub fn preedit_at(text: impl Into<String>, cursor: u32) -> Self {
        Self::Preedit {
            text: text.into(),
            cursor: Some(cursor),
        }
    }

    /// `text` was committed.
    #[must_use]
    pub fn commit(text: impl Into<String>) -> Self {
        Self::Commit { text: text.into() }
    }
}

/// Which part of a scroll gesture an event reports.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ScrollPhase {
    /// The gesture started (`delta_x` and `delta_y` are usually zero).
    Began,
    /// The gesture continued.
    Changed,
    /// The gesture ended, and any kinetic scrolling after it is the platform's.
    Ended,
}

/// A scroll gesture: fractional deltas and a phase.
///
/// This is the event a trackpad, a touchscreen or a kinetic scroll produces, and it
/// exists beside [`WheelEvent`] because it is a different shape: pixels rather than
/// notches, and a beginning and an end rather than a stream of equal events.  Positive
/// `delta_y` is down, as in [`WheelEvent`]; the unit is logical points.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ScrollEvent {
    /// Which part of the gesture this is.
    pub phase: ScrollPhase,
    /// Logical points scrolled right (positive) or left (negative).
    pub delta_x: f64,
    /// Logical points scrolled down (positive) or up (negative).
    pub delta_y: f64,
}

impl ScrollEvent {
    /// A gesture event at `phase`, scrolled by `delta_x` and `delta_y` points.
    #[must_use]
    pub const fn new(phase: ScrollPhase, delta_x: f64, delta_y: f64) -> Self {
        Self {
            phase,
            delta_x,
            delta_y,
        }
    }

    /// The middle of a gesture, `delta_x` and `delta_y` points from the last one.
    #[must_use]
    pub const fn changed(delta_x: f64, delta_y: f64) -> Self {
        Self::new(ScrollPhase::Changed, delta_x, delta_y)
    }
}

#[cfg(test)]
mod tests {
    use super::{Cursor, Point, PointerButton, PointerEvent};

    #[test]
    fn a_cursor_name_round_trips_and_unknown_names_are_the_default() {
        for cursor in [
            Cursor::Default,
            Cursor::Pointer,
            Cursor::Text,
            Cursor::EastWestResize,
            Cursor::ZoomIn,
        ] {
            assert_eq!(Cursor::from_name(cursor.name()), cursor);
        }
        assert_eq!(Cursor::from_name("auto"), Cursor::Default);
        assert_eq!(Cursor::from_name("url(custom.cur) 4 4"), Cursor::Default);
    }

    #[test]
    fn a_click_count_defaults_to_one_and_zero_is_normalised() {
        let pressed = PointerEvent::pressed(Point::new(1, 2), PointerButton::Primary);
        assert_eq!(pressed.click_count, 1);
        assert_eq!(pressed.with_click_count(2).click_count, 2);
        assert_eq!(
            pressed.with_click_count(0).click_count,
            1,
            "zero is not a click count a page can receive"
        );
    }
}
