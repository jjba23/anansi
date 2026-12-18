// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Everything the boundary refuses, and why it refused.
//!
//! A Scheme exception never becomes a Rust panic and never unwinds through a
//! foreign frame (README.md, the guile-safe rules, rule 3).  It becomes an [`Error`],
//! and the error carries what the caller needs to fix the Scheme that raised:
//! which form was being evaluated, the exception's key, and Guile's own report
//! of the message and its arguments.
//!
//! The rest of the variants are the boundary saying no: a walk that hit its
//! cap, a value that pointed back at itself, a name that was neither a symbol
//! nor a string, a module with no such public procedure.  Each one is a case
//! that a naive bridge silently gets wrong -- truncating a list, hanging on a
//! cycle, calling a false sentinel -- and that this crate turns into a value a
//! caller can match on.

use std::error;
use std::fmt;

/// The most elements one walk of a list, alist or vector will visit.
///
/// Configuration is user input (README.md, the guile-safe rules, rule 6), so a walk is
/// bounded by construction rather than by the size of whatever the file
/// happened to build.  4096 is far more than any real settings file needs and
/// far less than anything that would exhaust memory.
pub const MAX_ELEMENTS: usize = 4096;

/// The deepest nesting of lists or vectors the boundary will convert.
///
/// The cap above bounds a walk's *width*; this one bounds its depth, because
/// the conversion recurses and a deeply nested structure would exhaust the
/// Rust stack instead of returning an error.
pub const MAX_DEPTH: usize = 64;

/// The most arguments one procedure call may carry.
pub const MAX_ARGUMENTS: usize = 16;

/// The most characters of Scheme source an error message will quote back.
pub const MAX_FORM_CHARS: usize = 120;

/// What the boundary refused, and the smallest useful detail about it.
///
/// The type is `#[non_exhaustive]`: a new refusal later (a shape Guile grows
/// that this crate does not convert, say) must not be a breaking change for a
/// caller that matches on it.
#[derive(Debug, Clone, PartialEq, Eq)]
#[non_exhaustive]
pub enum Error {
    /// Guile is already running in this process.
    ///
    /// Guile is global: it is started once, by the thread that owns it, and a
    /// second start corrupts it (README.md, the guile-safe rules, rules 1 and 11).  A
    /// failed second attempt answers this instead, which is also what a caller
    /// sees after a first `init` that failed half way.
    AlreadyInitialized,

    /// Guile belongs to another thread.
    ///
    /// The interpreter was started on one thread and something tried to touch
    /// it from another.  Guile is thread-affine: a worker must marshal its work
    /// to the owner instead (README.md, the guile-safe rules, rule 1).
    WrongThread,

    /// Scheme raised, and the exception was caught at the boundary.
    ///
    /// `form` names what was being run, `key` is the exception key as Scheme
    /// spelled it (`misc-error`, `wrong-type-arg`, ...), and `report` is what
    /// Guile printed for the message and its arguments -- for
    /// `(error "boom: ~a" 42)` that is `boom: ~a 42`.
    Raised {
        /// The form, one line, truncated to [`MAX_FORM_CHARS`].
        form: String,
        /// The exception key, as text.
        key: String,
        /// Guile's own report: the message and its irritants.
        report: String,
    },

    /// A walk met more elements than [`MAX_ELEMENTS`].
    ///
    /// The walk was refused rather than truncated: half a configuration is a
    /// worse answer than an error that says the list was too long.
    CapExceeded {
        /// What was being walked: `"list"`, `"alist"` or `"vector"`.
        what: &'static str,
        /// The cap that was passed, which is [`MAX_ELEMENTS`].
        cap: usize,
    },

    /// A walk met a structure that points back at itself.
    ///
    /// Scheme can build a circular list with `set-cdr!`, and walking one never
    /// ends.  The boundary notices the repeat and refuses.
    Circular {
        /// What was being walked.
        what: &'static str,
    },

    /// A value nested deeper than [`MAX_DEPTH`].
    TooDeep {
        /// The cap that was passed, which is [`MAX_DEPTH`].
        cap: usize,
    },

    /// A value was not of the shape the call needed.
    ///
    /// Both halves are phrased for a person reading a build log: `expected` is
    /// what the call wanted ("a string", "a symbol or a string", "a proper
    /// list"), `found` is what Guile actually had there ("an exact integer").
    NotOfShape {
        /// What the call needed.
        expected: &'static str,
        /// What was found instead.
        found: &'static str,
    },

    /// A module could not be resolved.
    NoSuchModule {
        /// The module name as it was asked for.
        name: String,
    },

    /// A module has no public procedure under that name.
    ///
    /// A public reference that is missing or is not a procedure is a degraded
    /// answer, not a reason to abort on someone's event loop (README.md,
    /// the guile-safe rules, rule 4).
    NoPublicProcedure {
        /// The module it was looked for in.
        module: String,
        /// The name it was looked for under.
        name: String,
    },

    /// A Scheme string could not be read as UTF-8.
    ///
    /// Guile answers a freshly allocated UTF-8 buffer through
    /// `scm_to_utf8_stringn`; a buffer that is not valid UTF-8, or that could
    /// not be allocated at all, is refused rather than guessed at.
    NotUtf8,

    /// A call was given more arguments than [`MAX_ARGUMENTS`].
    TooManyArguments {
        /// The cap that was passed, which is [`MAX_ARGUMENTS`].
        cap: usize,
    },

    /// Guile could not be started.
    ///
    /// The interpreter itself started, but the values this crate caches (the
    /// interpreter's `#t`, `#f`, `'()` and its exception describer) could not be
    /// built.  The process keeps running; the boundary does not.
    Startup {
        /// What failed, in one line.
        reason: String,
    },
}

impl Error {
    /// Whether this error means Guile is not usable in this process at all.
    ///
    /// A caller that gets `true` has nothing to retry: the interpreter could
    /// not be started, or belongs to another thread.
    pub fn is_fatal(&self) -> bool {
        matches!(
            self,
            Error::AlreadyInitialized | Error::WrongThread | Error::Startup { .. }
        )
    }

    /// The exception key, when this error is a caught Scheme exception.
    pub fn key(&self) -> Option<&str> {
        match self {
            Error::Raised { key, .. } => Some(key.as_str()),
            _ => None,
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::AlreadyInitialized => formatter.write_str(
                "Guile is already running in this process: it is started exactly once, by the \
                 thread that owns it",
            ),
            Error::WrongThread => formatter.write_str(
                "Guile belongs to another thread: the interpreter is created on one thread and \
                 used from that thread only",
            ),
            Error::Raised { form, key, report } => {
                write!(formatter, "{form} raised {key}: {report}")
            }
            Error::CapExceeded { what, cap } => write!(
                formatter,
                "a {what} longer than {cap} elements was refused, not truncated"
            ),
            Error::Circular { what } => write!(
                formatter,
                "a {what} that points back at itself was refused: it has no end to walk to"
            ),
            Error::TooDeep { cap } => write!(
                formatter,
                "a structure nested deeper than {cap} levels was refused"
            ),
            Error::NotOfShape { expected, found } => {
                write!(formatter, "expected {expected}, found {found}")
            }
            Error::NoSuchModule { name } => write!(formatter, "no module named {name}"),
            Error::NoPublicProcedure { module, name } => {
                write!(formatter, "({module}) exports no procedure named {name}")
            }
            Error::NotUtf8 => formatter.write_str("a Scheme string could not be read as UTF-8"),
            Error::TooManyArguments { cap } => {
                write!(formatter, "a call carried more than {cap} arguments")
            }
            Error::Startup { reason } => write!(formatter, "Guile did not start: {reason}"),
        }
    }
}

impl error::Error for Error {}

#[cfg(test)]
mod tests {
    use super::{Error, MAX_ELEMENTS};

    // These cases touch no interpreter: they are plain values, so libtest's
    // worker threads are fine here (the Guile-touching tests are the five
    // `harness = false` binaries).
    #[test]
    fn every_error_says_something() {
        let cases = [
            Error::AlreadyInitialized,
            Error::WrongThread,
            Error::Raised {
                form: "(error \"boom\")".to_owned(),
                key: "misc-error".to_owned(),
                report: "boom".to_owned(),
            },
            Error::CapExceeded {
                what: "list",
                cap: MAX_ELEMENTS,
            },
            Error::Circular { what: "alist" },
            Error::TooDeep { cap: 64 },
            Error::NotOfShape {
                expected: "a string",
                found: "an exact integer",
            },
            Error::NoSuchModule {
                name: "(anansi config)".to_owned(),
            },
            Error::NoPublicProcedure {
                module: "(anansi config)".to_owned(),
                name: "missing".to_owned(),
            },
            Error::NotUtf8,
            Error::TooManyArguments { cap: 16 },
            Error::Startup {
                reason: "no code for module".to_owned(),
            },
        ];

        for error in cases {
            let rendered = error.to_string();

            assert!(!rendered.is_empty(), "{error:?} renders as nothing");
            assert!(
                rendered.len() > 10,
                "{error:?} renders as {rendered}, which explains nothing"
            );
        }
    }

    #[test]
    fn the_cap_is_the_documented_number() {
        assert_eq!(MAX_ELEMENTS, 4096);
    }
}
