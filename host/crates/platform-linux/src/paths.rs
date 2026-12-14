// anansi-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The four directories anansi keeps, resolved the way the XDG base-directory
//! rules describe them (README.org, Sections 3.5, 4.4 and 5.3; task M0-04).
//!
//! Paths are a *capability*, not a guess (README.org, Section 4.4).  Neither the
//! core nor the host contains a `/usr/share` literal or a home-directory rule of
//! its own: they are handed directories by this module, which is the only place in
//! the tree where "where does this OS put a config file" is asked and answered.
//!
//! # The rules, in order
//!
//! | Directory | Override (used as given) | XDG base (with `anansi` appended) | Fallback |
//! |-----------+--------------------------+--------------------------------------+----------|
//! | config | `ANANSI_CONFIG_DIR` | `$XDG_CONFIG_HOME` | `$HOME/.config` |
//! | data | `ANANSI_DATA_DIR` | `$XDG_DATA_HOME` | `$HOME/.local/share` |
//! | cache | `ANANSI_CACHE_DIR` | `$XDG_CACHE_HOME` | `$HOME/.cache` |
//! | runtime | `ANANSI_RUNTIME_DIR` | `$XDG_RUNTIME_DIR` | the temporary directory, per process |
//!
//! An override names the directory *itself* and is used as given, because the
//! person who set it has already decided where the files go.  An XDG variable is a
//! *base*: `anansi` is appended to it, so that an `XDG_DATA_HOME` shared with
//! fifty other programs keeps one directory per program.  The three
//! home-directory fallbacks are the ones the XDG specification names; they are the
//! rule and not a guess, and a process with no `HOME` is a process whose
//! configuration directory has no documented location -- which is
//! [`PathError::Missing`] naming `HOME`, never a directory under the current
//! working directory.
//!
//! The runtime directory keeps the three rules the launcher has had since M0-02
//! (`anansi_host::launcher::runtime_dir`), including the last one: a session
//! with no desktop has no `$XDG_RUNTIME_DIR`, so the fallback is a directory of
//! this run's own under the temporary directory, named after the process id so
//! that two launchers cannot share a socket by accident.  [`Paths::runtime_owned`]
//! says whether the directory is that fallback, which is the one a process removes
//! on the way out; a directory a user or a desktop named is theirs to keep.  The
//! *names* here match the launcher's on purpose, and the launcher's own copy of
//! the rule goes away when its task points it at this module.
//!
//! # Refusals, and the one place this module is stricter than the letter of XDG
//!
//! The specification says a *relative* value of an `XDG_*` variable is invalid and
//! must be ignored, as if unset.  Ignoring it here would write a user's
//! configuration next to whatever directory the browser happened to be started
//! in, and files that move depending on the working directory are worse than a
//! sentence saying what is wrong.  So a relative value -- and an empty one -- is
//! refused with [`PathError::NotAbsolute`], which names the variable and the
//! value.  Every refusal names the variable: a message that says "cannot resolve
//! the config directory" and not *why* sends the reader to the source.
//!
//! # What is created, and what is only a path
//!
//! [`Paths::create`] makes the four directories.  The config and runtime
//! directories are made private (mode 0700): the runtime directory is where the
//! IPC socket and the core's REPL socket live (Section 5.3, Section 4.8), and the
//! config directory holds what the user's policy *is*.  The data and cache
//! directories are created with the mode the umask gives them -- the data
//! directory's *files* are the private thing (Section 8: history and bookmark
//! files are created 0600), and a cache directory is disposable, so neither
//! directory asks for a mode of its own.
//!
//! Nothing else is created.  [`Paths::socket`], [`Paths::bookmarks`],
//! [`Paths::history`] and [`Paths::session`] are path arithmetic: the socket is
//! bound by the host that owns it, and the tree files are the core's to write, in
//! their own formats, with their own atomic-write rule (Section 4.5).  They are
//! here because a path *is* a platform question -- two crates inventing two names
//! for the same file is a bug with a delay on it -- and the SQLite index is
//! deliberately absent: it is derived (Section 4.7) and its path belongs to the
//! store that rebuilds it.

use std::ffi::OsString;
use std::fmt;
use std::io;
use std::path::{Path, PathBuf};

// The one OS-specific import in this crate: a directory mode is a POSIX call, and
// `std` only offers it per platform.  It is used by `Paths::create` and by nothing
// else, so no caller of this crate ever names a Unix type (README.org, Section
// 5.1: a platform module must not leak OS types upward).
use std::os::unix::fs::PermissionsExt as _;

/// The directory name anansi appends to every XDG base directory.
pub const APP_DIR: &str = "anansi";

/// The variable that overrides the config directory.
pub const CONFIG_DIR_VARIABLE: &str = "ANANSI_CONFIG_DIR";

/// The variable that overrides the data directory.
pub const DATA_DIR_VARIABLE: &str = "ANANSI_DATA_DIR";

/// The variable that overrides the cache directory.
pub const CACHE_DIR_VARIABLE: &str = "ANANSI_CACHE_DIR";

/// The variable that overrides the runtime directory.
///
/// The name is the launcher's, not a new one: `anansi_host::launcher` reads it
/// today, and one variable with two spellings would be two contracts.
pub const RUNTIME_DIR_VARIABLE: &str = "ANANSI_RUNTIME_DIR";

/// The base directory a desktop session sets for non-essential configuration.
pub const XDG_CONFIG_HOME_VARIABLE: &str = "XDG_CONFIG_HOME";

/// The base directory for the user's data files.
pub const XDG_DATA_HOME_VARIABLE: &str = "XDG_DATA_HOME";

/// The base directory for the user's non-essential cache files.
pub const XDG_CACHE_HOME_VARIABLE: &str = "XDG_CACHE_HOME";

/// The base directory a desktop session sets for sockets and other run-time files.
pub const XDG_RUNTIME_DIR_VARIABLE: &str = "XDG_RUNTIME_DIR";

/// The variable the home-directory fallbacks are built from.
///
/// It is read from the environment like any other, and it is the one variable
/// whose absence has no fallback: there is no documented location for
/// `$HOME/.config` in a process that does not have a home.
pub const HOME_VARIABLE: &str = "HOME";

/// The socket's file name inside the runtime directory (README.org, Section 5.3).
pub const SOCKET_FILE: &str = "anansi.sock";

/// The bookmarks file's name inside the data directory.
///
/// It is a Scheme file because the bookmark tree's canonical form is the
/// `lenkesamler` bookmarks module itself (README.org, Section 4.5), and a name
/// that says `.scm` keeps that honest in a directory listing.
pub const BOOKMARKS_FILE: &str = "bookmarks.scm";

/// The visit tree's file name inside the data directory.
///
/// A versioned s-expression adjacency list (README.org, Section 4.5), so `.sexp`
/// and not `.scm`: it is data, and only the bookmarks are code.
pub const HISTORY_FILE: &str = "history.sexp";

/// The session's file name inside the data directory.
///
/// The tab forest, its groups, collapse state and strip layout (README.org,
/// Sections 4.6 and 4.7), also an s-expression.
pub const SESSION_FILE: &str = "session.sexp";

/// The mode of a directory that only this user may look inside.
///
/// Owner read, write and traverse.  It is written in octal because that is how
/// every other mode in this tree's documentation is written, and a decimal 448
/// would be a puzzle.
pub const PRIVATE_DIR_MODE: u32 = 0o700;

/// The mode of a socket that only this user may connect to.
///
/// Owner read and write.  It is the second gate of Section 5.3: a peer that can
/// open the socket still has to pass the handshake, and a peer that cannot open
/// it never gets that far.
pub const PRIVATE_SOCKET_MODE: u32 = 0o600;

/// Which of the four directories a rule, an error or a sentence is about.
///
/// It is an enum rather than a string because three of the four rules are the same
/// rule with three different variables and suffixes (and the fourth is nearly the
/// same): the shared code is written once, and this is what it says when it
/// refuses.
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
    ///
    /// Lowercase and one word, because it is read inside a phrase ("the config
    /// directory") and appears in a JSON field name of the doctor report.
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

/// Why the four directories could not be resolved, or could not be created.
///
/// Every variant names the thing that failed: a variable that was not set, a
/// variable that was set to something impossible, or the path and the operating
/// system's own words.  A caller's best move is to print the [`Display`] form --
/// it is a sentence, and it is the sentence the doctor report carries -- and stop;
/// inventing a directory instead is exactly the home-directory guess that
/// README.org, Section 4.4 forbids.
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
        /// What was already tried, as a clause the sentence can carry: the
        /// doctor report and a user's terminal both read better for it than a
        /// bare "is not set".
        because: &'static str,
    },
    /// A variable is set, and to something that cannot be the directory it names.
    NotAbsolute {
        /// Which directory the rule was resolving.
        kind: DirKind,
        /// The variable that holds the value.
        variable: &'static str,
        /// The value, as it was found.  A path that is not UTF-8 is shown by its
        /// [`Debug`](std::fmt::Debug) form, because losing bytes to make a message
        /// pretty would defeat the message.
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
        }
    }
}

impl std::error::Error for PathError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io { error, .. } => Some(error),
            Self::Missing { .. } | Self::NotAbsolute { .. } => None,
        }
    }
}

/// The four directories this process uses, resolved once.
///
/// The values are private and read through accessors because a `Paths` is a
/// verdict about this process, not a bag to be edited: a caller that could assign
/// `paths.data` would be a caller writing the rule again, which is the thing this
/// module exists to prevent (invariant 4, one writer per state -- and this is the
/// writer of "where things go").
///
/// Resolution takes no lock, starts no thread and reads nothing but the closure it
/// is handed, so it cannot fail for a reason a test cannot reproduce.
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
    /// The four directories for this process, from its own environment.
    ///
    /// This is the entry point the host and the launcher use; it reads the process
    /// environment exactly once, here, so that nothing else in the tree has to
    /// know that an environment exists.  It is the only function in this crate
    /// that touches the environment at all.
    pub fn from_env() -> Result<Self, PathError> {
        Self::resolve(|variable| std::env::var_os(variable))
    }

    /// The four directories for a variable table given as a function.
    ///
    /// The lookup is a parameter for the same reason the launcher's is: the rules
    /// can then be proved without mutating a process's environment, which is
    /// process-global state that neither `unsafe`-free code nor a test binary
    /// running its tests in parallel can change safely.  `from_env` is this
    /// function handed `std::env::var_os`.
    pub fn resolve(lookup: impl Fn(&str) -> Option<OsString>) -> Result<Self, PathError> {
        let lookup = &lookup;
        let runtime = resolve_runtime(lookup)?;
        Ok(Self {
            config: resolve_config(lookup)?,
            data: resolve_data(lookup)?,
            cache: resolve_cache(lookup)?,
            runtime: runtime.0,
            runtime_owned: runtime.1,
        })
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
    ///
    /// True only for the fallback under the temporary directory, which is named
    /// after this process and so cannot be anyone else's.  A directory a user
    /// named with `ANANSI_RUNTIME_DIR`, or a desktop named with
    /// `XDG_RUNTIME_DIR`, is theirs to keep: a browser that deleted it would take
    /// the sockets of everything else in it.  The removal itself belongs to
    /// whichever process owns the session end (the launcher, until its task points
    /// it at this module).
    #[must_use]
    pub fn runtime_owned(&self) -> bool {
        self.runtime_owned
    }

    /// The IPC socket's path inside the runtime directory.
    ///
    /// A path and not a socket: the host binds it (README.org, Section 5.3), and
    /// this module never opens a file it was not asked to create.
    #[must_use]
    pub fn socket(&self) -> PathBuf {
        self.runtime.join(SOCKET_FILE)
    }

    /// The bookmarks file's path inside the data directory.
    ///
    /// Nothing is created, and the format is M4's: the file is the `lenkesamler`
    /// bookmarks module (README.org, Section 4.5).
    #[must_use]
    pub fn bookmarks(&self) -> PathBuf {
        self.data.join(BOOKMARKS_FILE)
    }

    /// The visit tree's file path inside the data directory.
    ///
    /// Nothing is created, and the file is written atomically by its owner: the
    /// core (README.org, Section 4.5, rule 1).
    #[must_use]
    pub fn history(&self) -> PathBuf {
        self.data.join(HISTORY_FILE)
    }

    /// The session's file path inside the data directory.
    ///
    /// Nothing is created; the tab forest is serialised by the core
    /// (README.org, Section 4.7).
    #[must_use]
    pub fn session(&self) -> PathBuf {
        self.data.join(SESSION_FILE)
    }

    /// Create the four directories, with the modes this design promises.
    ///
    /// The config and runtime directories are made private (mode 0700); the data
    /// and cache directories are created with the mode the umask gives them.  The
    /// mode is *set* rather than only requested at creation, because a directory
    /// may predate this run: a runtime directory a predecessor left readable is
    /// exactly the directory the socket must not live in.
    ///
    /// The call is idempotent and it is meant for start-up: it is filesystem work,
    /// and the tree's rule is that no UI path waits on a blocking call (invariant
    /// 5).  Nothing inside the directories is created, and no file path returned by
    /// this type is touched.
    pub fn create(&self) -> Result<(), PathError> {
        private_dir(DirKind::Config, &self.config)?;
        private_dir(DirKind::Runtime, &self.runtime)?;
        directory(DirKind::Data, &self.data)?;
        directory(DirKind::Cache, &self.cache)?;
        Ok(())
    }
}

/// The config directory: override, else `$XDG_CONFIG_HOME/anansi`, else
/// `$HOME/.config/anansi`.
fn resolve_config(lookup: &dyn Fn(&str) -> Option<OsString>) -> Result<PathBuf, PathError> {
    base(
        lookup,
        DirKind::Config,
        CONFIG_DIR_VARIABLE,
        XDG_CONFIG_HOME_VARIABLE,
        ".config",
    )
}

/// The data directory: override, else `$XDG_DATA_HOME/anansi`, else
/// `$HOME/.local/share/anansi`.
fn resolve_data(lookup: &dyn Fn(&str) -> Option<OsString>) -> Result<PathBuf, PathError> {
    base(
        lookup,
        DirKind::Data,
        DATA_DIR_VARIABLE,
        XDG_DATA_HOME_VARIABLE,
        ".local/share",
    )
}

/// The cache directory: override, else `$XDG_CACHE_HOME/anansi`, else
/// `$HOME/.cache/anansi`.
fn resolve_cache(lookup: &dyn Fn(&str) -> Option<OsString>) -> Result<PathBuf, PathError> {
    base(
        lookup,
        DirKind::Cache,
        CACHE_DIR_VARIABLE,
        XDG_CACHE_HOME_VARIABLE,
        ".cache",
    )
}

/// The one rule the config, data and cache directories share.
///
/// They differ in three strings and nothing else, so they are one function: three
/// copies of "override, then XDG base, then home" would be three chances to spell
/// `anansi` differently.
fn base(
    lookup: &dyn Fn(&str) -> Option<OsString>,
    kind: DirKind,
    override_variable: &'static str,
    xdg_variable: &'static str,
    home_suffix: &'static str,
) -> Result<PathBuf, PathError> {
    if let Some(value) = lookup(override_variable) {
        return absolute(kind, override_variable, value);
    }
    if let Some(base) = lookup(xdg_variable) {
        return Ok(absolute(kind, xdg_variable, base)?.join(APP_DIR));
    }
    match lookup(HOME_VARIABLE) {
        Some(home) => Ok(absolute(kind, HOME_VARIABLE, home)?
            .join(home_suffix)
            .join(APP_DIR)),
        None => Err(PathError::Missing {
            kind,
            variable: HOME_VARIABLE,
            because: match kind {
                DirKind::Config => {
                    "XDG_CONFIG_HOME is not set either, so the documented fallback is $HOME/.config"
                }
                DirKind::Data => {
                    "XDG_DATA_HOME is not set either, so the documented fallback is $HOME/.local/share"
                }
                DirKind::Cache => {
                    "XDG_CACHE_HOME is not set either, so the documented fallback is $HOME/.cache"
                }
                DirKind::Runtime => {
                    "XDG_RUNTIME_DIR is not set either, so the documented fallback is a directory under the temporary directory"
                }
            },
        }),
    }
}

/// The runtime directory, and whether it is this run's own.
///
/// Three rules, in the launcher's order: the override as given, the desktop's
/// runtime directory with `anansi` inside it, and the per-process directory
/// under the temporary directory.  The temporary directory itself comes from
/// [`std::env::temp_dir`], which is `TMPDIR` when it is set and `/tmp` otherwise;
/// asking `std` rather than spelling `TMPDIR` is what keeps the fallback from
/// growing a second opinion about where the temporary directory is.
///
/// This rule never fails for a missing variable: a session with no desktop is a
/// session that gets the fallback, which is why the runtime directory is the one
/// directory a process without a home can still have.
fn resolve_runtime(
    lookup: &dyn Fn(&str) -> Option<OsString>,
) -> Result<(PathBuf, bool), PathError> {
    if let Some(value) = lookup(RUNTIME_DIR_VARIABLE) {
        return Ok((
            absolute(DirKind::Runtime, RUNTIME_DIR_VARIABLE, value)?,
            false,
        ));
    }
    if let Some(base) = lookup(XDG_RUNTIME_DIR_VARIABLE) {
        return Ok((
            absolute(DirKind::Runtime, XDG_RUNTIME_DIR_VARIABLE, base)?.join(APP_DIR),
            false,
        ));
    }
    Ok((
        std::env::temp_dir().join(format!("{APP_DIR}-{}", std::process::id())),
        true,
    ))
}

/// The value of a variable that names a directory, checked to be absolute.
///
/// An empty value fails this check, which is the intended answer: `XDG_CACHE_HOME=`
/// is a program asking for a directory called nothing.
fn absolute(kind: DirKind, variable: &'static str, value: OsString) -> Result<PathBuf, PathError> {
    let path = PathBuf::from(value);
    if path.is_absolute() {
        Ok(path)
    } else {
        Err(PathError::NotAbsolute {
            kind,
            variable,
            value: path,
        })
    }
}

/// Create one directory, and everything above it.
fn directory(kind: DirKind, path: &Path) -> Result<(), PathError> {
    std::fs::create_dir_all(path).map_err(|error| PathError::Io {
        doing: format!("create the {kind} directory"),
        path: path.to_path_buf(),
        error,
    })
}

/// Create one directory and make it private (mode 0700).
fn private_dir(kind: DirKind, path: &Path) -> Result<(), PathError> {
    directory(kind, path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(PRIVATE_DIR_MODE)).map_err(
        |error| PathError::Io {
            doing: format!("make the {kind} directory private"),
            path: path.to_path_buf(),
            error,
        },
    )
}

/// Create `path` as a directory only its owner can enter (mode 0700), and its
/// parents.
pub(crate) fn make_private_directory(path: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(path)?;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(PRIVATE_DIR_MODE))
}

/// Make the socket at `path` private to its owner (mode 0600).
pub(crate) fn make_private_socket(path: &Path) -> std::io::Result<()> {
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(PRIVATE_SOCKET_MODE))
}

/// Whether `path` is a socket.
pub(crate) fn is_socket(path: &Path) -> std::io::Result<bool> {
    use std::os::unix::fs::FileTypeExt as _;
    Ok(std::fs::metadata(path)?.file_type().is_socket())
}
