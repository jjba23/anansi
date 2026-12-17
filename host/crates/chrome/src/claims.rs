// anansi-chrome -- the declarative chrome state and the backends that draw it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Which chords the core's compiled grammar claims right now, as the host computed them.
//!
//! The window keeps no keymap (ADR-048): the core compiles the grammar, the host routes
//! keys with [`anansi_input::Router`], and the window translates a toolkit key into a
//! [`PageInput`](crate::page_input::PageInput) without deciding what it means.  A window
//! that owns an input method needs one more answer before the method sees a key: *is this
//! key the core's or the page's?*  A GTK input method offered a key before the key
//! controller consumes every printable character as a commit, which is the measurement
//! that made ADR-078 leave the window without one; a two-pass protocol consults the
//! core's map first, and this value is the answer it consults.
//!
//! The host derives it from the router it already has (`Router::claimed_next`) and
//! carries it in the window state, so the window stores data and not a second grammar:
//! nothing in `anansi-chrome` parses a binding, knows a mode or decides what `C-x` means.
//! A chord in the set is a key the window sends as a `PageEvent::Key` for the host to
//! route; a chord outside it is the page's, and the window's input method may compose it.

use std::collections::BTreeSet;

use serde::{Deserialize, Serialize};

/// The chords the core's compiled grammar claims in the state a window was sent.
///
/// It is a value and not a policy: the host builds it from the snapshot the core
/// compiled and from the prefix the router is in, and a window only asks
/// [`KeyClaims::claims`].  The empty value is a session with no compiled grammar, where
/// every key is the page's (the host forwards them all).
#[derive(Clone, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
pub struct KeyClaims {
    /// An open prompt owns the keyboard, so every key belongs to the core.
    ///
    /// The prompt's editing keys are the chrome's, and a chrome that let an input method
    /// compose a key the prompt owns would be typing into a page while the prompt is on
    /// screen.  `all` is the host saying "every key is claimed" in one field instead of
    /// listing the alphabet.
    #[serde(default)]
    pub all: bool,
    /// The canonical chords the grammar claims at the current prefix state, sorted.
    ///
    /// A single-chord binding such as `g`, a prefix's first chord such as `C-x`, the
    /// chord that continues a half-typed prefix such as `C-c` after `C-x`, and the
    /// leader, whichever mode the page is in.  A chord outside the set routes
    /// [`Route::Engine`](anansi_input::Route::Engine) in the host's router.
    #[serde(default)]
    pub chords: BTreeSet<String>,
}

impl KeyClaims {
    /// No chord is claimed: a session whose core has not pushed a keymap yet, or a page
    /// in an `insert` mode, where only the leader is claimed.
    #[must_use]
    pub fn none() -> Self {
        Self::default()
    }

    /// Every key belongs to the core, because a prompt owns the keyboard.
    #[must_use]
    pub fn all() -> Self {
        Self {
            all: true,
            chords: BTreeSet::new(),
        }
    }

    /// The claims for `chords`, the host's answer for the current prefix state.
    #[must_use]
    pub fn from_chords<I, S>(chords: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        Self {
            all: false,
            chords: chords.into_iter().map(Into::into).collect(),
        }
    }

    /// Whether a prompt owns every key, so no key is the input method's.
    #[must_use]
    pub const fn is_all(&self) -> bool {
        self.all
    }

    /// Whether the core's grammar claims `chord`, canonically spelled.
    #[must_use]
    pub fn claims(&self, chord: &str) -> bool {
        self.all || self.chords.contains(chord)
    }

    /// Whether this value is the empty one, so a state line can leave it out.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        !self.all && self.chords.is_empty()
    }
}

#[cfg(test)]
mod tests {
    //! The claim value's own answers, without a display or a keymap.

    use super::KeyClaims;

    #[test]
    fn a_claim_set_names_its_chords_and_an_open_prompt_claims_everything() {
        let claims = KeyClaims::from_chords(["g", "C-x", "ESC"]);
        assert!(claims.claims("g"));
        assert!(claims.claims("C-x"));
        assert!(claims.claims("ESC"));
        assert!(
            !claims.claims("t"),
            "a letter the map does not bind is the page's"
        );
        assert!(!claims.is_all());
        assert!(!claims.is_empty());

        let all = KeyClaims::all();
        assert!(all.is_all());
        assert!(all.claims("anything"));
        assert!(
            KeyClaims::none().is_empty(),
            "a session with no keymap claims nothing"
        );
        assert!(!KeyClaims::none().claims("g"));
    }

    #[test]
    fn a_claim_set_survives_the_window_state_line_as_the_value_it_was() {
        let claims = KeyClaims::from_chords(["C-x", "ESC"]);
        let json = serde_json::to_string(&claims).expect("a claim set is JSON");
        let back: KeyClaims = serde_json::from_str(&json).expect("and reads back");
        assert_eq!(back, claims);
        let older: KeyClaims =
            serde_json::from_str("{}").expect("a state from before the field claims nothing");
        assert_eq!(older, KeyClaims::none());
    }
}
