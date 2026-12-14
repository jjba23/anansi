// anansi-platform -- the portable path value and its error.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The four directories a process uses, as a portable value, and the error a
//! platform's resolution answers with (README.org, Section 4.4; task M8-02).
//!
//! The *rules* for where those directories live are the platform's: XDG on
//! Linux, the Library directories on macOS, `%APPDATA%` on Windows.  This module
//! is the value those rules produce and the arithmetic over it that is the same
//! on every tier: the socket, bookmarks, history and session paths, and the
//! answer "is the runtime directory this run's to remove?".  A platform crate
//! resolves its four directories and builds a [`Paths`] with [`Paths::new`].

use std::fmt;
use std::io;
use std::path::{Path, PathBuf};

/// The socket's file name inside the runtime directory (README.org, Section 5.3).
pub const SOCKET_FILE: &str = "anansi.sock";

/// The bookmarks file's name inside the data directory.
pub const BOOKMARKS_FILE: &str = "bookmarks.scm";

/// The visit tree's file name inside the data directory.
pub const HISTORY_FILE: &str = "history.sexp";

/// The session's file name inside the data directory.
pub const SESSION_FILE: &str = "session.sexp";

/// Which of the four directories a rule, an error or a sentence is about.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DirKind {
    /// The directory that holds configuration.
    Config,
    /// The directory that holds the user's data: trees, session, downloads.
    Data,
    /// The directory that holds files that can be lost and rebuilt.
    Cache,
    /// The directory that holds the socket, the REPL and this run's state.
    Runtime,
}

impl DirKind {
    /// The name of the directory in a sentence: `config`, `data`, `cache`,
    /// `runtime`.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::Config => "config",
            Self::Data => "data",
            Self::Cache => "cache",
            Self::Runtime => "runtime",
        }
    }
}

impl fmt::Display for DirKind {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

/// Why the four directories could not be resolved or could not be created.
///
/// Every variant names the thing that failed: a variable that was not set, a
/// variable that was set to something impossible, the operating system's own
/// words, or a platform crate that has not implemented the capability yet.  A
/// caller's best move is to print the [`Display`] form -- it is a sentence, and
/// it is the sentence the doctor report carries.
///
/// [`Display`]: fmt::Display
#[derive(Debug)]
pub enum PathError {
    /// A variable this rule needs is not set, and there is no fallback left.
    Missing {
        /// Which directory the rule was resolving.
        kind: DirKind,
        /// The variable that is not set.
        variable: &'static str,
        /// What was already tried, as a clause the sentence can carry.
        because: &'static str,
    },
    /// A variable is set, and to something that cannot be the directory it names.
    NotAbsolute {
        /// Which directory the rule was resolving.
        kind: DirKind,
        /// The variable that holds the value.
        variable: &'static str,
        /// The value, as it was found.
        value: PathBuf,
    },
    /// A directory could not be created, or could not be made private.
    Io {
        /// What was being done, as a phrase a sentence can carry.
        doing: String,
        /// The path it was being done to.
        path: PathBuf,
        /// What the operating system said.
        error: io::Error,
    },
    /// This platform crate has not implemented the path capability yet.
    Unsupported {
        /// Why the capability is missing, in one clause.
        reason: &'static str,
    },
}

impl fmt::Display for PathError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Missing {
                kind,
                variable,
                because,
            } => write!(
                formatter,
                "the {kind} directory cannot be resolved: the environment variable {variable} is not set, and {because}"
            ),
            Self::NotAbsolute {
                kind,
                variable,
                value,
            } => write!(
                formatter,
                "the {kind} directory cannot be resolved: the environment variable {variable} is set to {value:?}, which is not an absolute path"
            ),
            Self::Io { doing, path, error } => write!(
                formatter,
                "the platform could not {doing} ({}): {error}",
                path.display()
            ),
            Self::Unsupported { reason } => write!(
                formatter,
                "the platform cannot resolve or create the paths: {reason}"
            ),
        }
    }
}

impl std::error::Error for PathError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io { error, .. } => Some(error),
            Self::Missing { .. } | Self::NotAbsolute { .. } | Self::Unsupported { .. } => None,
        }
    }
}

/// The four directories this process uses, resolved once.
///
/// The values are private and read through accessors because a `Paths` is a
/// verdict about this process, not a bag to be edited: a caller that could assign
/// `paths.data` would be writing the rule again (invariant 4, one writer per
/// state).  A platform crate resolves the four directories and hands them to
/// [`Paths::new`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paths {
    /// The configuration directory, which is not created unless asked.
    config: PathBuf,
    /// The data directory: trees, session, downloads.
    data: PathBuf,
    /// The cache directory: files that can be lost and rebuilt.
    cache: PathBuf,
    /// The runtime directory: the socket and this run's state.
    runtime: PathBuf,
    /// Whether the runtime directory is this run's own, and so this run's to
    /// remove.
    runtime_owned: bool,
}

impl Paths {
    /// Build a `Paths` from the four directories a platform crate resolved.
    ///
    /// The constructor is public so a platform crate can answer
    /// `Platform::paths`; it does no resolution itself and invents nothing.
    #[must_use]
    pub fn new(
        config: PathBuf,
        data: PathBuf,
        cache: PathBuf,
        runtime: PathBuf,
        runtime_owned: bool,
    ) -> Self {
        Self {
            config,
            data,
            cache,
            runtime,
            runtime_owned,
        }
    }

    /// The configuration directory.
    #[must_use]
    pub fn config(&self) -> &Path {
        &self.config
    }

    /// The data directory: the visit tree, the bookmark tree, the session,
    /// downloads.
    #[must_use]
    pub fn data(&self) -> &Path {
        &self.data
    }

    /// The cache directory.
    #[must_use]
    pub fn cache(&self) -> &Path {
        &self.cache
    }

    /// The runtime directory: the IPC socket, the REPL socket, this run's state.
    #[must_use]
    pub fn runtime(&self) -> &Path {
        &self.runtime
    }

    /// Whether the runtime directory is this run's own, and is therefore removed
    /// on the way out.
    #[must_use]
    pub fn runtime_owned(&self) -> bool {
        self.runtime_owned
    }

    /// The IPC socket's path inside the runtime directory.
    #[must_use]
    pub fn socket(&self) -> PathBuf {
        self.runtime.join(SOCKET_FILE)
    }

    /// The bookmarks file's path inside the data directory.
    #[must_use]
    pub fn bookmarks(&self) -> PathBuf {
        self.data.join(BOOKMARKS_FILE)
    }

    /// The visit tree's file path inside the data directory.
    #[must_use]
    pub fn history(&self) -> PathBuf {
        self.data.join(HISTORY_FILE)
    }

    /// The session's file path inside the data directory.
    #[must_use]
    pub fn session(&self) -> PathBuf {
        self.data.join(SESSION_FILE)
    }
}
