// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The page's input, from the window process to the host's engine.
//!
//! README.md, invariant 3 is the rule this module makes structural: *"Input has a
//! fast path.  Pointer, wheel, text, IME and unbound keys go from the view backend to
//! the engine directly."*  The window is that backend for a windowed session (ADR-043),
//! so what it sees on the page area is a [`PageInput`]: the view the event is for and
//! the event in the engine's own vocabulary ([`PointerEvent`], [`WheelEvent`],
//! [`KeyEvent`], [`ScrollEvent`], an [`ImeEvent`] composition, and
//! [`text`](PageEvent::Text)).  The composition is a variant of its own because an
//! engine needs the three phases apart (pre-edit, commit, cancel) -- the same reason
//! the engine contract has [`ImeEvent`] -- and a wire that carried only the committed
//! string would make CJK typing look like a paste (M7-04).
//!
//! # Why this is a wire and not just the view types
//!
//! The window and the host are two processes, and the view's input types are not
//! serializable and should not be: they are the engine contract, and a contract that
//! grew serde derives would be a contract whose shape is a pipe format.  So this
//! module owns the one encoding both sides use -- a compact JSON object per line, the
//! same pipe the state travels in the other direction (ADR-045) -- and converts at
//! each end.  The window builds a [`PageInput`] from the toolkit's event, the host
//! reads one from the line, and both are the same value.
//!
//! # What is deliberately not here
//!
//! No keymap, no mode, no binding, no command and no core: the window translates a key
//! and the host decides whether the compiled map claims it or the page gets it
//! (invariant 3, ADR-048).  No click count either: the
//! view's pointer event has none, so the window cannot yet tell a page that two clicks
//! were a double click (ADR-045 records the decision).

use serde::{Deserialize, Serialize};

use anansi_view::{
    ImeEvent, KeyEvent, KeyState, Modifiers, Point, PointerAction, PointerButton, PointerEvent,
    ScrollEvent, ScrollPhase, ViewId, WheelEvent,
};

/// The click count [`WireInput::Pointer`] defaults to when the line omits it.
const fn one_click() -> u8 {
    1
}

/// Whether a pointer event's click count is the ordinary single click.
const fn is_one_click(count: &u8) -> bool {
    *count == 1
}

/// One input event in the page area, addressed to one view.
///
/// The view is part of the value and not a field on the pipe line, because every
/// event is for exactly one view: the one under the pointer, or the one the core
/// focused for a key.  The host forwards the event to that view's engine and nowhere
/// else, which is what makes a split's pages independent.
#[derive(Clone, Debug, PartialEq)]
pub struct PageInput {
    view: ViewId,
    event: PageEvent,
}

/// What the window saw, in the view's own vocabulary.
#[derive(Clone, Debug, PartialEq)]
pub enum PageEvent {
    /// The pointer entered, left, moved, pressed or released.
    Pointer(PointerEvent),
    /// The wheel turned: whole notches.
    Wheel(WheelEvent),
    /// A key went down or up.
    Key(KeyEvent),
    /// Text was committed: the character or characters the keystroke produced.
    Text(String),
    /// An input method composed, committed or cancelled text.
    Ime(ImeEvent),
    /// A scroll gesture moved: fractional points.
    Scroll(ScrollEvent),
}

impl PageInput {
    /// The event `event`, for `view`.
    #[must_use]
    pub const fn new(view: ViewId, event: PageEvent) -> Self {
        Self { view, event }
    }

    /// The view this event is for.
    #[must_use]
    pub const fn view(&self) -> ViewId {
        self.view
    }

    /// What happened.
    #[must_use]
    pub const fn event(&self) -> &PageEvent {
        &self.event
    }
}

/// The view's four modifier flags, flat, so a line stays one short object.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
struct WireModifiers {
    shift: bool,
    control: bool,
    alt: bool,
    logo: bool,
}

impl From<Modifiers> for WireModifiers {
    fn from(modifiers: Modifiers) -> Self {
        Self {
            shift: modifiers.shift,
            control: modifiers.control,
            alt: modifiers.alt,
            logo: modifiers.logo,
        }
    }
}

impl From<WireModifiers> for Modifiers {
    fn from(wire: WireModifiers) -> Self {
        Self {
            shift: wire.shift,
            control: wire.control,
            alt: wire.alt,
            logo: wire.logo,
        }
    }
}

/// What a pointer did, as the line spells it.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum WireAction {
    Entered,
    Left,
    Moved,
    Pressed,
    Released,
}

impl From<PointerAction> for WireAction {
    fn from(action: PointerAction) -> Self {
        match action {
            PointerAction::Entered => Self::Entered,
            PointerAction::Left => Self::Left,
            PointerAction::Moved => Self::Moved,
            PointerAction::Pressed => Self::Pressed,
            PointerAction::Released => Self::Released,
        }
    }
}

impl From<WireAction> for PointerAction {
    fn from(action: WireAction) -> Self {
        match action {
            WireAction::Entered => Self::Entered,
            WireAction::Left => Self::Left,
            WireAction::Moved => Self::Moved,
            WireAction::Pressed => Self::Pressed,
            WireAction::Released => Self::Released,
        }
    }
}

/// Which button a pointer event is about, as the line spells it.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum WireButton {
    Primary,
    Secondary,
    Middle,
    Back,
    Forward,
}

impl From<PointerButton> for WireButton {
    fn from(button: PointerButton) -> Self {
        match button {
            PointerButton::Primary => Self::Primary,
            PointerButton::Secondary => Self::Secondary,
            PointerButton::Middle => Self::Middle,
            PointerButton::Back => Self::Back,
            PointerButton::Forward => Self::Forward,
        }
    }
}

impl From<WireButton> for PointerButton {
    fn from(button: WireButton) -> Self {
        match button {
            WireButton::Primary => Self::Primary,
            WireButton::Secondary => Self::Secondary,
            WireButton::Middle => Self::Middle,
            WireButton::Back => Self::Back,
            WireButton::Forward => Self::Forward,
        }
    }
}

/// Whether a key went down or came up, as the line spells it.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum WireKeyState {
    Pressed,
    Released,
}

impl From<KeyState> for WireKeyState {
    fn from(state: KeyState) -> Self {
        match state {
            KeyState::Pressed => Self::Pressed,
            KeyState::Released => Self::Released,
        }
    }
}

impl From<WireKeyState> for KeyState {
    fn from(state: WireKeyState) -> Self {
        match state {
            WireKeyState::Pressed => Self::Pressed,
            WireKeyState::Released => Self::Released,
        }
    }
}

/// Which part of a scroll gesture a line reports.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum WirePhase {
    Began,
    Changed,
    Ended,
}

impl From<ScrollPhase> for WirePhase {
    fn from(phase: ScrollPhase) -> Self {
        match phase {
            ScrollPhase::Began => Self::Began,
            ScrollPhase::Changed => Self::Changed,
            ScrollPhase::Ended => Self::Ended,
        }
    }
}

impl From<WirePhase> for ScrollPhase {
    fn from(phase: WirePhase) -> Self {
        match phase {
            WirePhase::Began => Self::Began,
            WirePhase::Changed => Self::Changed,
            WirePhase::Ended => Self::Ended,
        }
    }
}

/// Which phase of a composition an IME event is, as the line spells it.
#[derive(Clone, Copy, Debug, Deserialize, Serialize)]
#[serde(rename_all = "kebab-case")]
enum WireImePhase {
    Preedit,
    Commit,
    Cancelled,
}

impl From<&ImeEvent> for WireImePhase {
    fn from(event: &ImeEvent) -> Self {
        match event {
            ImeEvent::Preedit { .. } => Self::Preedit,
            ImeEvent::Commit { .. } => Self::Commit,
            ImeEvent::Cancelled => Self::Cancelled,
        }
    }
}

/// One event as it travels: the fields are the view's, flattened, plus the kind tag.
///
/// The tag is `kind` and its values are kebab-case words, so a person reading a stuck
/// session's pipe sees `{"kind":"pointer",…}` and knows what they are looking at.
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "kebab-case")]
enum WireInput {
    Pointer {
        view: u64,
        action: WireAction,
        x: i32,
        y: i32,
        #[serde(skip_serializing_if = "Option::is_none", default)]
        button: Option<WireButton>,
        /// How many consecutive clicks this event completes; omitted for the
        /// ordinary single click so a move line stays short.
        #[serde(default = "one_click", skip_serializing_if = "is_one_click")]
        click_count: u8,
        #[serde(flatten)]
        modifiers: WireModifiers,
    },
    Wheel {
        view: u64,
        dx: i32,
        dy: i32,
        #[serde(flatten)]
        modifiers: WireModifiers,
    },
    Key {
        view: u64,
        key: String,
        state: WireKeyState,
        repeat: bool,
        /// The toolkit's hardware code, when it has one: what a page's
        /// `KeyboardEvent.code` is derived from.  Absent means the caller had none.
        #[serde(skip_serializing_if = "Option::is_none", default)]
        native_code: Option<u32>,
        #[serde(flatten)]
        modifiers: WireModifiers,
    },
    Text {
        view: u64,
        text: String,
    },
    /// A composition phase: `text` for a pre-edit or a commit (absent when
    /// cancelled), `cursor` in characters inside a pre-edit when the method
    /// reported one.
    Ime {
        view: u64,
        phase: WireImePhase,
        #[serde(skip_serializing_if = "Option::is_none", default)]
        text: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none", default)]
        cursor: Option<u32>,
    },
    Scroll {
        view: u64,
        phase: WirePhase,
        dx: f64,
        dy: f64,
    },
}

impl From<&PageInput> for WireInput {
    fn from(input: &PageInput) -> Self {
        let view = input.view().get();
        match input.event() {
            PageEvent::Pointer(event) => Self::Pointer {
                view,
                action: event.action.into(),
                x: event.position.x,
                y: event.position.y,
                button: event.button.map(Into::into),
                click_count: event.click_count,
                modifiers: event.modifiers.into(),
            },
            PageEvent::Wheel(event) => Self::Wheel {
                view,
                dx: event.delta_x,
                dy: event.delta_y,
                modifiers: event.modifiers.into(),
            },
            PageEvent::Key(event) => Self::Key {
                view,
                key: event.key.clone(),
                state: event.state.into(),
                repeat: event.repeat,
                native_code: event.native_code,
                modifiers: event.modifiers.into(),
            },
            PageEvent::Text(text) => Self::Text {
                view,
                text: text.clone(),
            },
            PageEvent::Ime(event) => Self::Ime {
                view,
                phase: WireImePhase::from(event),
                text: match event {
                    ImeEvent::Preedit { text, .. } | ImeEvent::Commit { text } => {
                        Some(text.clone())
                    }
                    ImeEvent::Cancelled => None,
                },
                cursor: match event {
                    ImeEvent::Preedit { cursor, .. } => *cursor,
                    ImeEvent::Commit { .. } | ImeEvent::Cancelled => None,
                },
            },
            PageEvent::Scroll(event) => Self::Scroll {
                view,
                phase: event.phase.into(),
                dx: event.delta_x,
                dy: event.delta_y,
            },
        }
    }
}

impl From<WireInput> for PageInput {
    fn from(wire: WireInput) -> Self {
        match wire {
            WireInput::Pointer {
                view,
                action,
                x,
                y,
                button,
                click_count,
                modifiers,
            } => Self::new(
                ViewId::new(view),
                PageEvent::Pointer(PointerEvent {
                    action: action.into(),
                    position: Point::new(x, y),
                    button: button.map(Into::into),
                    click_count: if click_count == 0 { 1 } else { click_count },
                    modifiers: modifiers.into(),
                }),
            ),
            WireInput::Wheel {
                view,
                dx,
                dy,
                modifiers,
            } => Self::new(
                ViewId::new(view),
                PageEvent::Wheel(WheelEvent {
                    delta_x: dx,
                    delta_y: dy,
                    modifiers: modifiers.into(),
                }),
            ),
            WireInput::Key {
                view,
                key,
                state,
                repeat,
                native_code,
                modifiers,
            } => Self::new(
                ViewId::new(view),
                PageEvent::Key(KeyEvent {
                    key,
                    state: state.into(),
                    repeat,
                    modifiers: modifiers.into(),
                    native_code,
                }),
            ),
            WireInput::Text { view, text } => Self::new(ViewId::new(view), PageEvent::Text(text)),
            WireInput::Ime {
                view,
                phase,
                text,
                cursor,
            } => {
                let event = match phase {
                    WireImePhase::Preedit => ImeEvent::Preedit {
                        text: text.unwrap_or_default(),
                        cursor,
                    },
                    WireImePhase::Commit => ImeEvent::Commit {
                        text: text.unwrap_or_default(),
                    },
                    WireImePhase::Cancelled => ImeEvent::Cancelled,
                };
                Self::new(ViewId::new(view), PageEvent::Ime(event))
            }
            WireInput::Scroll {
                view,
                phase,
                dx,
                dy,
            } => Self::new(
                ViewId::new(view),
                PageEvent::Scroll(ScrollEvent {
                    phase: phase.into(),
                    delta_x: dx,
                    delta_y: dy,
                }),
            ),
        }
    }
}

impl Serialize for PageInput {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        WireInput::from(self).serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for PageInput {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        WireInput::deserialize(deserializer).map(Self::from)
    }
}

#[cfg(test)]
mod tests {
    //! The wire: every event a window can send comes back as the event that was sent,
    //! and the line says what it is in words a person can read.

    use anansi_view::{
        ImeEvent, KeyEvent, Modifiers, Point, PointerButton, PointerEvent, ScrollPhase, ViewId,
        WheelEvent,
    };

    use super::{PageEvent, PageInput};

    /// The view every test's event is for.
    fn view() -> ViewId {
        ViewId::new(3)
    }

    /// One line, through the encoder and back.
    fn round_trip(input: &PageInput) -> PageInput {
        let line = serde_json::to_string(input).expect("a page input is serializable");
        serde_json::from_str(&line).expect("the line it wrote is one it reads")
    }

    #[test]
    fn every_pointer_event_comes_back() {
        let base = PointerEvent::pressed(Point::new(12, 34), PointerButton::Secondary)
            .with_modifiers(Modifiers {
                shift: true,
                control: true,
                alt: false,
                logo: true,
            });
        for event in [
            PointerEvent::entered(Point::new(1, 2)),
            PointerEvent::left(Point::new(3, 4)),
            PointerEvent::moved(Point::new(5, 6)),
            base,
            PointerEvent::released(Point::new(7, 8), PointerButton::Back),
        ] {
            let input = PageInput::new(view(), PageEvent::Pointer(event));
            assert_eq!(round_trip(&input), input, "{event:?} must survive the wire");
        }
    }

    #[test]
    fn every_composition_phase_comes_back() {
        for event in [
            ImeEvent::preedit_at("こ", 1),
            ImeEvent::preedit("こん"),
            ImeEvent::commit("こんにちは"),
            ImeEvent::Cancelled,
        ] {
            let input = PageInput::new(view(), PageEvent::Ime(event.clone()));
            assert_eq!(round_trip(&input), input, "{event:?} must survive the wire");
        }
        let line =
            serde_json::to_string(&PageInput::new(view(), PageEvent::Ime(ImeEvent::Cancelled)))
                .expect("a cancelled composition is serializable");
        assert_eq!(
            line, r#"{"kind":"ime","view":3,"phase":"cancelled"}"#,
            "a cancelled composition carries no text and says so in one short line"
        );
    }

    #[test]
    fn a_double_click_carries_its_count_and_a_single_click_does_not_write_one() {
        let double = PageInput::new(
            view(),
            PageEvent::Pointer(
                PointerEvent::pressed(Point::new(1, 2), PointerButton::Primary).with_click_count(2),
            ),
        );
        let line = serde_json::to_string(&double).expect("a page input is serializable");
        assert!(line.contains("\"click_count\":2"), "the line is {line}");
        assert_eq!(round_trip(&double), double);

        let single = PageInput::new(
            view(),
            PageEvent::Pointer(PointerEvent::moved(Point::new(3, 4))),
        );
        let line = serde_json::to_string(&single).expect("a page input is serializable");
        assert!(
            !line.contains("click_count"),
            "an ordinary single click keeps the line short: {line}"
        );
    }

    #[test]
    fn a_wheel_and_a_scroll_keep_their_units() {
        let wheel = PageInput::new(
            view(),
            PageEvent::Wheel(WheelEvent::new(-1, 2).with_modifiers(Modifiers::new().with_shift())),
        );
        let scroll = PageInput::new(
            view(),
            PageEvent::Scroll(anansi_view::ScrollEvent::new(
                ScrollPhase::Ended,
                -12.5,
                40.25,
            )),
        );
        assert_eq!(round_trip(&wheel), wheel, "notches are integers");
        assert_eq!(round_trip(&scroll), scroll, "a gesture keeps its fractions");
    }

    #[test]
    fn a_key_keeps_its_name_state_and_repeat() {
        for event in [
            KeyEvent::pressed("Return"),
            KeyEvent::released("a"),
            KeyEvent::repeated("Backspace").with_modifiers(Modifiers::new().with_control()),
        ] {
            let input = PageInput::new(view(), PageEvent::Key(event.clone()));
            assert_eq!(round_trip(&input), input, "{event:?} must survive the wire");
        }
    }

    #[test]
    fn a_key_can_carry_the_physical_key_it_was() {
        // The name is what the contract routes on; the hardware code is what a page's
        // `KeyboardEvent.code` needs, and a caller without one does not invent one.
        let physical = PageInput::new(
            view(),
            PageEvent::Key(KeyEvent::pressed("2").with_native_code(11)),
        );
        let line = serde_json::to_string(&physical).expect("a page input is serializable");
        assert!(line.contains("\"native_code\":11"), "the line is {line}");
        assert_eq!(round_trip(&physical), physical);

        let named = PageInput::new(view(), PageEvent::Key(KeyEvent::pressed("Return")));
        let line = serde_json::to_string(&named).expect("a page input is serializable");
        assert!(
            !line.contains("native_code"),
            "a key with no hardware code writes none: {line}"
        );
    }

    #[test]
    fn committed_text_keeps_its_characters() {
        let input = PageInput::new(view(), PageEvent::Text("héllo, 世界".to_owned()));
        assert_eq!(round_trip(&input), input);
    }

    #[test]
    fn the_line_names_the_kind_and_the_view() {
        let input = PageInput::new(view(), PageEvent::Text("hi".to_owned()));
        let line = serde_json::to_string(&input).expect("a page input is serializable");
        assert!(line.contains("\"kind\":\"text\""), "the line is {line}");
        assert!(line.contains("\"view\":3"), "the line is {line}");
        assert!(!line.contains("modifiers"), "text has no modifiers: {line}");
    }

    #[test]
    fn a_pointer_with_no_button_does_not_write_one() {
        let input = PageInput::new(
            view(),
            PageEvent::Pointer(PointerEvent::moved(Point::ORIGIN)),
        );
        let line = serde_json::to_string(&input).expect("a page input is serializable");
        assert!(!line.contains("button"), "a move has no button: {line}");
    }

    #[test]
    fn an_unknown_kind_is_refused() {
        let refused = serde_json::from_str::<PageInput>(r#"{"kind":"teleport","view":1}"#);
        assert!(refused.is_err(), "an unknown event is not a page input");
    }
}
