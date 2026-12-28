// anansi-input -- the compiled keymap snapshot, decoded and checked.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The value the core compiles, as this side reads it.
//!
//! A [`Snapshot`] is data and nothing else: the mode its bindings apply in, the
//! bindings, the prefixes, the chords the page keeps, the leader and the which-key
//! settings.  It is `Deserialize` so that it can arrive as JSON -- which is what
//! `protocol/fixtures/keys-emacs.json` is, and what the core's
//! `scripts/policy-snapshot.scm` prints -- and [`Snapshot::from_json`] is the one
//! door: a value that has not been through it is not a snapshot the router will
//! accept, because [`crate::Router::new`] takes the validated type.
//!
//! # Why the validation is worth the lines
//!
//! The snapshot is compiled on the other side of a language boundary, so a
//! disagreement between what the core meant and what the host read has nowhere to
//! show up but a keystroke doing the wrong thing.  So the six checks below turn
//! that disagreement into a refusal at load time, with a sentence naming the field:
//!
//! 1. the mode is one of the three engine modes;
//! 2. every sequence parses in the chord grammar, on both sides of the map;
//! 3. no binding is a strict prefix of another (the core refuses to *make* one;
//!    the host refuses to *guess* between them if it is handed one);
//! 4. the `prefixes` list is exactly the strict prefixes of the bindings -- a
//!    snapshot whose list said otherwise would hold a prefix state that never
//!    matches anything, or miss one that is bound;
//! 5. the `passthrough` chords are single chords and none of them is bound, and the
//!    leader is one chord;
//! 6. the which-key delay is no more than the five seconds the core's row allows
//!    and its three drawing caps (characters, rows, lines) are inside the bounds
//!    of the core's config rows.
//!
//! Unknown *fields* are ignored rather than refused: the IPC's rule for the
//! envelope -- "unknown fields are ignored, unknown methods are errors" -- is the
//! rule that keeps a newer core loadable in an older host, and a snapshot is the
//! same kind of value.

use std::collections::BTreeMap;

use serde::Deserialize;

use crate::chord::{Chord, ChordError};
use crate::router::EngineMode;

/// One compiled keymap: exactly the six fields README.md, the key routing names.
///
/// The bindings are a [`BTreeMap`] rather than a `HashMap` so that a report, a diff
/// and this crate's own tests read in one order; the routing lookup is a lookup
/// either way.
#[derive(Clone, Debug, Deserialize, PartialEq, Eq)]
pub struct Snapshot {
    /// The engine mode the bindings apply in: `insert`, `normal` or `passthrough`.
    pub mode: String,
    /// Canonical sequence to command name, as the core compiled them.
    pub bindings: BTreeMap<String, String>,
    /// The sequences that are half-typed grammar.
    pub prefixes: Vec<String>,
    /// The chords the page keeps, whatever the mode says.
    pub passthrough: Vec<String>,
    /// The one chord the core receives in every engine mode.
    pub leader: String,
    /// Whether to show the keys under a half-typed prefix, and after how long.
    ///
    /// The field is optional on the wire so a snapshot from before which-key still
    /// routes.  The default is on, which is the setting a new session uses.
    #[serde(default, rename = "which-key")]
    pub which_key: WhichKeySettings,
}

/// The presentation rows of a compiled keymap.
///
/// They travel with the grammar because they describe how to present it, and the
/// host is where the prefix state lives.  The settings are still the core's: a
/// config file changes them, and the next `keymap.changed` carries the new value.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Eq)]
pub struct WhichKeySettings {
    /// Whether the host shows the keys under a pending prefix.
    #[serde(default = "enabled_by_default")]
    pub enabled: bool,
    /// How long the host waits before it shows them, in milliseconds.
    #[serde(default = "default_delay", rename = "delay-ms")]
    pub delay_ms: u64,
    /// The most characters a which-key row may ask for before it wraps.
    #[serde(default = "default_max_chars", rename = "max-chars")]
    pub max_chars: u32,
    /// The most choices the panel draws before it says how many it left out.
    #[serde(default = "default_max_rows", rename = "max-rows")]
    pub max_rows: u32,
    /// The most lines the panel may draw, wrapped rows included.
    #[serde(default = "default_max_lines", rename = "max-lines")]
    pub max_lines: u32,
}

fn enabled_by_default() -> bool {
    true
}

/// Check one which-key drawing cap against the core's row bounds.
fn check_which_key_limit(
    field: &'static str,
    value: u32,
    minimum: u32,
    maximum: u32,
) -> Result<(), SnapshotError> {
    if (minimum..=maximum).contains(&value) {
        Ok(())
    } else {
        Err(SnapshotError::BadWhichKeyLimit {
            field,
            value,
            minimum,
            maximum,
        })
    }
}

fn default_delay() -> u64 {
    600
}

fn default_max_chars() -> u32 {
    72
}

fn default_max_rows() -> u32 {
    12
}

fn default_max_lines() -> u32 {
    14
}

impl Default for WhichKeySettings {
    fn default() -> Self {
        Self {
            enabled: true,
            delay_ms: default_delay(),
            max_chars: default_max_chars(),
            max_rows: default_max_rows(),
            max_lines: default_max_lines(),
        }
    }
}

impl WhichKeySettings {
    /// The delay as a duration.  The snapshot check has already refused a delay
    /// above the five seconds the core's config row allows, so the cap here only
    /// keeps this method total for a value built without `from_json`.
    #[must_use]
    pub fn delay(&self) -> std::time::Duration {
        std::time::Duration::from_millis(self.delay_ms.min(5000))
    }
}

/// One key under a prefix, for the which-key display.
///
/// `group` is true when the next chord is another prefix rather than a command,
/// so the window can say that there is more grammar behind the key.  A direct
/// binding carries the command name the next chord runs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PrefixChoice {
    /// The next chord, canonical and without the prefix.
    pub key: String,
    /// The command it runs, or the empty string for a group.
    pub command: String,
    /// Whether the key opens a longer prefix.
    pub group: bool,
}

impl Snapshot {
    /// Read a snapshot from the JSON the core prints.
    ///
    /// # Errors
    ///
    /// [`SnapshotError::Malformed`] when the text is not the shape above, and one of
    /// the six disagreements in this module's documentation otherwise.  Each
    /// refusal carries the field and the value, so a host that meets one in a log
    /// knows which side to look at.
    pub fn from_json(text: &str) -> Result<Self, SnapshotError> {
        let snapshot: Self = serde_json::from_str(text)
            .map_err(|error| SnapshotError::Malformed(error.to_string()))?;
        snapshot.check()?;
        Ok(snapshot)
    }

    /// The mode the bindings apply in, as the enum the router routes by.
    ///
    /// It is infallible because [`Snapshot::check`] has already refused anything else;
    /// the `expect` is the price of keeping that knowledge in the type rather than
    /// re-deciding it per chord.
    #[must_use]
    pub fn engine_mode(&self) -> EngineMode {
        EngineMode::from_name(&self.mode).expect("a checked snapshot has an engine mode")
    }

    /// The command `sequence` runs, if the snapshot binds it.
    #[must_use]
    pub fn command(&self, sequence: &str) -> Option<&str> {
        self.bindings.get(sequence).map(String::as_str)
    }

    /// The keys that continue `prefix`, one row each, sorted by chord.
    ///
    /// A next chord that leads to another prefix is one row with `group` set, not
    /// one row per command below it: which-key shows the next choice, and the
    /// choice after that belongs to the next panel.  An empty answer means the
    /// snapshot has nothing under the prefix, which is what a stale prefix looks
    /// like after a new grammar arrives.
    #[must_use]
    pub fn prefix_choices(&self, prefix: &str) -> Vec<PrefixChoice> {
        let under = format!("{prefix} ");
        let mut choices: BTreeMap<String, PrefixChoice> = BTreeMap::new();
        for (sequence, command) in &self.bindings {
            let Some(rest) = sequence.strip_prefix(&under) else {
                continue;
            };
            let mut parts = rest.split(' ');
            let Some(key) = parts.next() else {
                continue;
            };
            let group = parts.next().is_some();
            let choice = PrefixChoice {
                key: key.to_owned(),
                command: if group {
                    String::new()
                } else {
                    command.clone()
                },
                group,
            };
            match choices.get(&choice.key) {
                Some(existing) if existing.group || !choice.group => {}
                _ => {
                    choices.insert(choice.key.clone(), choice);
                }
            }
        }
        choices.into_values().collect()
    }

    /// Whether `sequence` is a prefix the host waits in.
    #[must_use]
    pub fn is_prefix(&self, sequence: &str) -> bool {
        self.prefixes.iter().any(|prefix| prefix == sequence)
    }

    /// Whether `chord` belongs to the page.
    #[must_use]
    pub fn is_passthrough(&self, chord: &str) -> bool {
        self.passthrough.iter().any(|passed| passed == chord)
    }

    /// Every strict prefix of `sequence`, as canonical strings.
    #[must_use]
    pub fn prefixes_of(sequence: &str) -> Vec<String> {
        let chords: Vec<&str> = sequence.split(' ').collect();
        (1..chords.len())
            .map(|length| chords[..length].join(" "))
            .collect()
    }

    /// Check the six disagreements described in this module's documentation.
    ///
    /// Calls it once, in [`Snapshot::from_json`]; it is public because a host that
    /// builds a snapshot in a test should get the same refusals a decoded one does.
    ///
    /// # Errors
    ///
    /// [`SnapshotError`], one variant per disagreement.
    pub fn check(&self) -> Result<(), SnapshotError> {
        if EngineMode::from_name(&self.mode).is_none() {
            return Err(SnapshotError::UnknownMode(self.mode.clone()));
        }
        Chord::parse(&self.leader).map_err(|error| SnapshotError::BadLeader {
            leader: self.leader.clone(),
            reason: error.to_string(),
        })?;
        if self.which_key.delay_ms > 5000 {
            return Err(SnapshotError::BadWhichKeyDelay(self.which_key.delay_ms));
        }
        check_which_key_limit("max-chars", self.which_key.max_chars, 8, 200)?;
        check_which_key_limit("max-rows", self.which_key.max_rows, 1, 64)?;
        check_which_key_limit("max-lines", self.which_key.max_lines, 1, 64)?;
        for (sequence, command) in &self.bindings {
            check_sequence(sequence)?;
            if command.is_empty() {
                return Err(SnapshotError::EmptyCommand(sequence.clone()));
            }
        }
        for sequence in &self.prefixes {
            check_sequence(sequence)?;
        }
        for chord in &self.passthrough {
            Chord::parse(chord).map_err(|error| SnapshotError::BadPassthrough {
                chord: chord.clone(),
                reason: error.to_string(),
            })?;
            if self.bindings.contains_key(chord) {
                return Err(SnapshotError::BoundPassthrough(chord.clone()));
            }
        }
        self.check_prefixes()?;
        self.check_ambiguity()
    }

    /// Whether the `prefixes` list is exactly the strict prefixes of the bindings.
    fn check_prefixes(&self) -> Result<(), SnapshotError> {
        let mut derived: Vec<String> = Vec::new();
        for sequence in self.bindings.keys() {
            for prefix in Self::prefixes_of(sequence) {
                if !derived.contains(&prefix) {
                    derived.push(prefix);
                }
            }
        }
        derived.sort();
        let mut listed = self.prefixes.clone();
        listed.sort();
        for prefix in &listed {
            if !derived.contains(prefix) {
                return Err(SnapshotError::UnexpectedPrefix(prefix.clone()));
            }
        }
        for prefix in derived {
            if !listed.contains(&prefix) {
                return Err(SnapshotError::MissingPrefix(prefix));
            }
        }
        Ok(())
    }

    /// Whether any two bindings stand in a prefix relation.
    fn check_ambiguity(&self) -> Result<(), SnapshotError> {
        for sequence in self.bindings.keys() {
            for other in self.bindings.keys() {
                if Self::prefixes_of(other).contains(sequence) {
                    return Err(SnapshotError::Ambiguous {
                        prefix: sequence.clone(),
                        longer: other.clone(),
                    });
                }
            }
        }
        Ok(())
    }
}

/// Check that `sequence` is one or more chords in the chord grammar.
fn check_sequence(sequence: &str) -> Result<(), SnapshotError> {
    if sequence.is_empty() {
        return Err(SnapshotError::EmptySequence);
    }
    for chord in sequence.split(' ') {
        Chord::parse(chord).map_err(|error| SnapshotError::BadSequence {
            sequence: sequence.to_owned(),
            reason: error.to_string(),
        })?;
    }
    Ok(())
}

/// Why a snapshot was refused.
///
/// One variant per disagreement, each naming the field and the value, because a
/// refusal a log shows has to say which side to look at.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SnapshotError {
    /// The JSON is not the shape a snapshot has.
    Malformed(String),
    /// The mode is not `insert`, `normal` or `passthrough`.
    UnknownMode(String),
    /// A binding's or a prefix's sequence is not in the chord grammar.
    BadSequence {
        /// The sequence as the snapshot spelled it.
        sequence: String,
        /// Why the chord grammar refused it.
        reason: String,
    },
    /// A sequence is empty.
    EmptySequence,
    /// A binding names no command.
    EmptyCommand(String),
    /// The which-key delay is longer than the core's five-second maximum.
    BadWhichKeyDelay(u64),
    /// One of the which-key drawing caps is outside the core's row's bounds.
    BadWhichKeyLimit {
        /// The field name, as the core and the schema spell it.
        field: &'static str,
        /// The value the snapshot carried.
        value: u32,
        /// The lowest value the core's row allows.
        minimum: u32,
        /// The highest value the core's row allows.
        maximum: u32,
    },
    /// The leader is not one chord.
    BadLeader {
        /// The leader as the snapshot spelled it.
        leader: String,
        /// Why the chord grammar refused it.
        reason: String,
    },
    /// A passthrough is not one chord.
    BadPassthrough {
        /// The chord as the snapshot spelled it.
        chord: String,
        /// Why the chord grammar refused it.
        reason: String,
    },
    /// A passthrough chord is also a binding, so one key would have two owners.
    BoundPassthrough(String),
    /// The prefixes list names a sequence no binding has as a prefix.
    UnexpectedPrefix(String),
    /// A binding has a prefix the prefixes list does not name.
    MissingPrefix(String),
    /// One binding is a strict prefix of another, so the host could not tell whether
    /// the user is waiting.
    Ambiguous {
        /// The shorter sequence.
        prefix: String,
        /// The binding it is a prefix of.
        longer: String,
    },
}

impl std::fmt::Display for SnapshotError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Malformed(reason) => {
                write!(formatter, "the keymap snapshot is not a snapshot: {reason}")
            }
            Self::UnknownMode(mode) => write!(
                formatter,
                "the keymap snapshot names the mode {mode:?}, and the modes are insert, normal and passthrough"
            ),
            Self::BadSequence { sequence, reason } => {
                write!(formatter, "the sequence {sequence:?} is not one: {reason}")
            }
            Self::EmptySequence => {
                write!(
                    formatter,
                    "a key sequence is at least one chord, and one is empty"
                )
            }
            Self::EmptyCommand(sequence) => write!(
                formatter,
                "the binding {sequence:?} names no command, so pressing it would do nothing and say nothing"
            ),
            Self::BadWhichKeyDelay(delay) => write!(
                formatter,
                "the which-key delay {delay} is more than the core's 5000 milliseconds"
            ),
            Self::BadWhichKeyLimit {
                field,
                value,
                minimum,
                maximum,
            } => write!(
                formatter,
                "the which-key {field} {value} is outside the core's {minimum} through {maximum}"
            ),
            Self::BadLeader { leader, reason } => write!(
                formatter,
                "the leader {leader:?} is not one chord: {reason}"
            ),
            Self::BadPassthrough { chord, reason } => write!(
                formatter,
                "the passthrough {chord:?} is not one chord: {reason}"
            ),
            Self::BoundPassthrough(chord) => write!(
                formatter,
                "{chord:?} is both bound and passed through, so one key would have two owners"
            ),
            Self::UnexpectedPrefix(prefix) => write!(
                formatter,
                "{prefix:?} is listed as a prefix and no binding has it as one, so the host would wait for a sequence that cannot be finished"
            ),
            Self::MissingPrefix(prefix) => write!(
                formatter,
                "{prefix:?} is a prefix of a binding and is not listed as one, so the host would route half of a sequence to the page"
            ),
            Self::Ambiguous { prefix, longer } => write!(
                formatter,
                "{prefix:?} is bound and is also a prefix of {longer:?}, so the host could not tell whether the user is waiting"
            ),
        }
    }
}

impl std::error::Error for SnapshotError {}

impl From<ChordError> for SnapshotError {
    /// A chord refusal is a snapshot refusal: both come from the same grammar, and a
    /// caller of `check` has nothing to add to it.
    fn from(error: ChordError) -> Self {
        Self::Malformed(error.to_string())
    }
}
