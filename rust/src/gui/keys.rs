// navigisto -- an Emacs-like browser whose engine is a choice, not a fact
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What a keystroke is called.
//!
//! A key is named the way a keymap in the browser spells it -- `C-x`,
//! `M-x`, `TAB`, `<return>`, `SPC`, `DEL`, `<next>` -- so the keymaps a
//! person wrote for a browser that had no window are keymaps that still mean
//! what they say.  The naming is here rather than in the window because it
//! is a grammar and not a drawing, and because a grammar can be tested
//! without a display.

use gtk::gdk;

/// Return the name of the key KEYVAL is, with its modifiers, or `None` when
/// it is not a keystroke a browser binds.
pub fn name(keyval: gdk::Key, state: gdk::ModifierType) -> Option<String> {
    let named = match keyval {
        gdk::Key::Return | gdk::Key::KP_Enter => Some("<return>"),
        gdk::Key::Tab | gdk::Key::ISO_Left_Tab => Some("TAB"),
        gdk::Key::space => Some("SPC"),
        gdk::Key::BackSpace => Some("DEL"),
        gdk::Key::Delete => Some("<delete>"),
        gdk::Key::Escape => Some("escape"),
        gdk::Key::Up => Some("<up>"),
        gdk::Key::Down => Some("<down>"),
        gdk::Key::Left => Some("<left>"),
        gdk::Key::Right => Some("<right>"),
        gdk::Key::Page_Up => Some("<prior>"),
        gdk::Key::Page_Down => Some("<next>"),
        gdk::Key::Home => Some("<home>"),
        gdk::Key::End => Some("<end>"),
        _ => None,
    };
    let control = state.contains(gdk::ModifierType::CONTROL_MASK);
    let meta = state.contains(gdk::ModifierType::ALT_MASK);
    if let Some(name) = named {
        return Some(with_modifiers(name, control, meta));
    }
    let ch = keyval.to_unicode()?;
    if ch.is_control() {
        return None;
    }
    // `C-x` is one key and `C-X` is not: a control character has no case, and
    // a keymap that had to spell both would be a keymap with two bindings for
    // one keystroke.
    let base = if control { ch.to_ascii_lowercase() } else { ch };
    Some(with_modifiers(&base.to_string(), control, meta))
}

fn with_modifiers(name: &str, control: bool, meta: bool) -> String {
    let mut answer = String::new();
    if control {
        answer.push_str("C-");
    }
    if meta {
        answer.push_str("M-");
    }
    answer.push_str(name);
    answer
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pressed(keyval: gdk::Key, state: gdk::ModifierType) -> Option<String> {
        name(keyval, state)
    }

    const NONE: gdk::ModifierType = gdk::ModifierType::empty();

    #[test]
    fn a_control_key_is_named_the_way_a_keymap_spells_it() {
        assert_eq!(
            pressed(gdk::Key::x, gdk::ModifierType::CONTROL_MASK).as_deref(),
            Some("C-x")
        );
        assert_eq!(pressed(gdk::Key::x, NONE).as_deref(), Some("x"));
        assert_eq!(pressed(gdk::Key::Return, NONE).as_deref(), Some("<return>"));
        assert_eq!(
            pressed(gdk::Key::Page_Down, NONE).as_deref(),
            Some("<next>")
        );
    }

    #[test]
    fn a_meta_key_carries_its_modifier_into_the_name() {
        assert_eq!(
            pressed(gdk::Key::x, gdk::ModifierType::ALT_MASK).as_deref(),
            Some("M-x")
        );
        assert_eq!(
            pressed(
                gdk::Key::less,
                gdk::ModifierType::ALT_MASK | gdk::ModifierType::SHIFT_MASK
            )
            .as_deref(),
            Some("M-<")
        );
    }

    #[test]
    fn a_named_key_keeps_its_name_under_a_modifier() {
        assert_eq!(
            pressed(gdk::Key::Up, gdk::ModifierType::CONTROL_MASK).as_deref(),
            Some("C-<up>")
        );
    }

    #[test]
    fn a_shifted_letter_is_the_letter_it_types() {
        // GTK hands over the translated keyval, so `shift+a' arrives as `A'
        // and a keymap spells it `A', the way a terminal sent it.
        assert_eq!(
            pressed(gdk::Key::A, gdk::ModifierType::SHIFT_MASK).as_deref(),
            Some("A")
        );
    }
}
