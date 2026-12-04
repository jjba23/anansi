// navigisto-input -- one chord, in the spelling the snapshot uses.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The chord grammar, on the host side of the compiled keymap.
//!
//! The snapshot the core compiles is a map keyed by strings, so the host has to
//! spell a key the same way the core does or every lookup would miss.  This module
//! is that spelling and only that: a modifier set and a key, canonicalised the way
//! `core/navigisto/keys.scm` canonicalises them -- `C`, `M` and `S` in that order,
//! then a single character as the toolkit reports it or a named key in upper case.
//!
//! It is a *second* implementation of one grammar, and that is deliberate rather
//! than an oversight: the core compiles the map and the host reads it, so both need
//! to know what `"C-x"` means, and the language boundary is the point of the design
//! (Section 3.2).  What keeps the two honest is not a promise but a test:
//! `tests/snapshot.rs` re-spells every sequence in `protocol/fixtures/keys-emacs.json`
//! and fails if this side would key its lookup with anything else.

use std::fmt;

/// A key that is not a character: the named keys a browser's grammar uses, and the
/// function keys.
///
/// The variants are the ones `core/navigisto/keys.scm` names, so
/// [`Key::name`] and the core's table are one vocabulary in two languages.  A
/// character is not a variant because [`Key::Char`] is where every other key goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Key {
    /// A character, as the toolkit reports it: `'x'`, `'('`, `' '` for the space bar.
    ///
    /// The case is not normalised.  A toolkit reports shift-f as `'F'`, and a host
    /// that lower-cased it would then have to decide what the shift modifier meant
    /// for a letter -- a decision the platform crate already made when it filled in
    /// [`Chord::shift`].
    Char(char),
    /// Return / Enter.
    Ret,
    /// Tab.
    Tab,
    /// Escape.
    Esc,
    /// Space, when a toolkit reports it as a named key rather than as `' '`.
    Spc,
    /// Forward delete.
    Del,
    /// Backspace.
    Bs,
    /// The up arrow.
    Up,
    /// The down arrow.
    Down,
    /// The left arrow.
    Left,
    /// The right arrow.
    Right,
    /// Home.
    Home,
    /// End.
    End,
    /// Page up.
    PgUp,
    /// Page down.
    PgDn,
    /// Insert.
    Ins,
    /// A function key, `F1` to `F24`.
    F(u8),
}

impl Key {
    /// The named keys, so that a table-driven test and a report can walk them.
    pub const NAMED: [Self; 15] = [
        Self::Ret,
        Self::Tab,
        Self::Esc,
        Self::Spc,
        Self::Del,
        Self::Bs,
        Self::Up,
        Self::Down,
        Self::Left,
        Self::Right,
        Self::Home,
        Self::End,
        Self::PgUp,
        Self::PgDn,
        Self::Ins,
    ];

    /// The key's canonical spelling -- what the core's snapshot keys a binding by.
    ///
    /// A character is itself and a named key is upper case, which is the whole rule.
    #[must_use]
    pub fn name(self) -> String {
        match self {
            Self::Char(character) => character.to_string(),
            Self::Ret => "RET".to_owned(),
            Self::Tab => "TAB".to_owned(),
            Self::Esc => "ESC".to_owned(),
            Self::Spc => "SPC".to_owned(),
            Self::Del => "DEL".to_owned(),
            Self::Bs => "BS".to_owned(),
            Self::Up => "UP".to_owned(),
            Self::Down => "DOWN".to_owned(),
            Self::Left => "LEFT".to_owned(),
            Self::Right => "RIGHT".to_owned(),
            Self::Home => "HOME".to_owned(),
            Self::End => "END".to_owned(),
            Self::PgUp => "PGUP".to_owned(),
            Self::PgDn => "PGDN".to_owned(),
            Self::Ins => "INS".to_owned(),
            Self::F(number) => format!("F{number}"),
        }
    }

    /// Read one key part: a single character, or one of the core's named keys.
    ///
    /// # Errors
    ///
    /// [`ChordError::UnknownKey`] when `text` is neither one character nor a name
    /// this grammar knows.  The refusal carries the text, because a key a toolkit
    /// invented is a name that belongs on this list.
    pub fn parse(text: &str) -> Result<Self, ChordError> {
        let lower = text.to_lowercase();
        let named = match lower.as_str() {
            "ret" | "return" => Some(Self::Ret),
            "tab" => Some(Self::Tab),
            "esc" | "escape" => Some(Self::Esc),
            "spc" | "space" => Some(Self::Spc),
            "del" | "delete" => Some(Self::Del),
            "bs" | "backspace" => Some(Self::Bs),
            "up" => Some(Self::Up),
            "down" => Some(Self::Down),
            "left" => Some(Self::Left),
            "right" => Some(Self::Right),
            "home" => Some(Self::Home),
            "end" => Some(Self::End),
            "pgup" => Some(Self::PgUp),
            "pgdn" => Some(Self::PgDn),
            "ins" => Some(Self::Ins),
            _ => None,
        };
        if let Some(key) = named {
            return Ok(key);
        }
        if let Some(number) = self::function_number(&lower) {
            return Ok(Self::F(number));
        }
        let mut characters = text.chars();
        match (characters.next(), characters.next()) {
            (Some(character), None) => Ok(Self::Char(character)),
            _ => Err(ChordError::UnknownKey(text.to_owned())),
        }
    }
}

impl fmt::Display for Key {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.name())
    }
}

/// The number in an `f`-prefixed function key name, if that is what `text` is.
fn function_number(text: &str) -> Option<u8> {
    let digits = text.strip_prefix('f')?;
    if digits.is_empty() || !digits.chars().all(|character| character.is_ascii_digit()) {
        return None;
    }
    match digits.parse::<u8>() {
        Ok(number) if (1..=24).contains(&number) => Some(number),
        _ => None,
    }
}

/// One chord: up to three modifiers and a key.
///
/// The fields are public because the toolkit side of the host fills them in from an
/// event and has nothing else to say about a key: there is no policy in this type,
/// only a spelling.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Chord {
    /// Control is held.
    pub control: bool,
    /// Meta (Alt, or Option) is held.
    pub meta: bool,
    /// Shift is held.
    pub shift: bool,
    /// The key itself.
    pub key: Key,
}

impl Chord {
    /// A chord with no modifiers.
    #[must_use]
    pub const fn new(key: Key) -> Self {
        Self {
            control: false,
            meta: false,
            shift: false,
            key,
        }
    }

    /// The same chord with Control added.
    #[must_use]
    pub const fn with_control(mut self) -> Self {
        self.control = true;
        self
    }

    /// The same chord with Meta added.
    #[must_use]
    pub const fn with_meta(mut self) -> Self {
        self.meta = true;
        self
    }

    /// The same chord with Shift added.
    #[must_use]
    pub const fn with_shift(mut self) -> Self {
        self.shift = true;
        self
    }

    /// The chord's canonical spelling, which is what the snapshot keys a binding by.
    ///
    /// Modifiers in the order `C`, `M`, `S` and then the key, so `control + meta + x`
    /// is `"C-M-x"` whatever order the caller set the flags in.  This is the same
    /// rule `core/navigisto/keys.scm` applies, and the two are what make one spelling
    /// possible across the language boundary.
    #[must_use]
    pub fn canonical(&self) -> String {
        let mut spelling = String::new();
        for (held, name) in [(self.control, "C-"), (self.meta, "M-"), (self.shift, "S-")] {
            if held {
                spelling.push_str(name);
            }
        }
        spelling.push_str(&self.key.name());
        spelling
    }

    /// Read a chord from its canonical spelling, or from one a user typed.
    ///
    /// The modifiers are consumed from the front, `X-` at a time, so a key that *is*
    /// a dash (`"C--"`) survives: what is left after the modifiers is the key,
    /// whether it is one character or a name.  Case does not matter to a modifier,
    /// and a named key is accepted in any case.
    ///
    /// # Errors
    ///
    /// [`ChordError::NoKey`] for a chord of modifiers alone, and
    /// [`ChordError::DuplicateModifier`] for `"C-C-x"`: two spellings of one modifier
    /// would otherwise have to be decided, and the snapshot has one key per chord.
    pub fn parse(text: &str) -> Result<Self, ChordError> {
        let mut chord = Self::new(Key::Char(' '));
        let mut seen: Vec<char> = Vec::new();
        let mut index = 0;
        let characters: Vec<char> = text.chars().collect();
        while index + 1 < characters.len() && characters[index + 1] == '-' {
            let modifier = characters[index].to_ascii_uppercase();
            match modifier {
                'C' | 'M' | 'S' => {
                    if seen.contains(&modifier) {
                        return Err(ChordError::DuplicateModifier(modifier));
                    }
                    seen.push(modifier);
                    match modifier {
                        'C' => chord.control = true,
                        'M' => chord.meta = true,
                        _ => chord.shift = true,
                    }
                    index += 2;
                }
                _ => break,
            }
        }
        let key: String = characters[index..].iter().collect();
        if key.is_empty() {
            return Err(ChordError::NoKey(text.to_owned()));
        }
        chord.key = Key::parse(&key)?;
        Ok(chord)
    }
}

impl fmt::Display for Chord {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.canonical())
    }
}

/// Why a chord could not be read.
///
/// Every variant names what is wrong in the words a toolkit's author needs, because
/// the only caller that can produce one is a platform crate mapping an event this
/// grammar has not heard of.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ChordError {
    /// The chord is modifiers and nothing else: `"C-"`.
    NoKey(String),
    /// One modifier was named twice: `"C-C-x"`.
    DuplicateModifier(char),
    /// The last part is not one character or a name this grammar knows.
    UnknownKey(String),
}

impl fmt::Display for ChordError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NoKey(text) => write!(
                formatter,
                "the chord {text:?} has modifiers and no key, so it is not a key anybody can press"
            ),
            Self::DuplicateModifier(modifier) => write!(
                formatter,
                "the chord names the modifier {modifier} twice, and one chord has one meaning"
            ),
            Self::UnknownKey(key) => write!(
                formatter,
                "{key:?} is not a key: the chord grammar knows one character, the named keys and F1 to F24"
            ),
        }
    }
}

impl std::error::Error for ChordError {}
