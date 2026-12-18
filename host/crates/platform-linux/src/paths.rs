// anansi-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The four directories anansi keeps, resolved the way the XDG base-directory
//! rules describe them (README.md, the platform model and tiers, the configuration and the IPC; task M0-04).
//!
//! Paths are a *capability*, not a guess (README.md, the configuration).  Neither the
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
//! IPC socket and the core's REPL socket live (the IPC, the REPL), and the
//! config directory holds what the user's policy *is*.  The data and cache
//! directories are created with the mode the umask gives them -- the data
//! directory's *files* are the private thing (the security and privacy chapter: history and bookmark
//! files are created 0600), and a cache directory is disposable, so neither
//! directory asks for a mode of its own.
//!
//! Nothing else is created.  [`Paths::socket`], [`Paths::bookmarks`],
//! [`Paths::history`] and [`Paths::session`] are path arithmetic: the socket is
//! bound by the host that owns it, and the tree files are the core's to write, in
//! their own formats, with their own atomic-write rule (the trees).  They are
//! here because a path *is* a platform question -- two crates inventing two names
//! for the same file is a bug with a delay on it -- and the SQLite index is
//! deliberately absent: it is derived (the persistence) and its path belongs to the
//! store that rebuilds it.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

// The one OS-specific import in this crate: a directory mode is a POSIX call, and
// `std` only offers it per platform.  It is used by `Paths::create` and by nothing
// else, so no caller of this crate ever names a Unix type (README.md, the modules: a platform module must not leak OS types upward).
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

pub use anansi_platform::{
    BOOKMARKS_FILE, DirKind, HISTORY_FILE, PathError, Paths, SESSION_FILE, SOCKET_FILE,
};

/// The mode of a directory that only this user may look inside.
///
/// Owner read, write and traverse.  It is written in octal because that is how
/// every other mode in this tree's documentation is written, and a decimal 448
/// would be a puzzle.
pub const PRIVATE_DIR_MODE: u32 = 0o700;

/// The mode of a socket that only this user may connect to.
///
/// Owner read and write.  It is the second gate of the IPC: a peer that can
/// open the socket still has to pass the handshake, and a peer that cannot open
/// it never gets that far.
pub const PRIVATE_SOCKET_MODE: u32 = 0o600;

/// The Linux rules for the four directories, and the Linux way to create them.
///
/// The portable [`Paths`] value and [`PathError`] live in `anansi-platform`; the
/// rules that read the XDG variables and the `ANANSI_*` overrides are this
/// crate's, because they are Linux's.  The trait keeps the method names this
/// crate has used since M0-04 (`from_env`, `resolve`, `create`) on the shared
/// value, so a caller in this crate writes `Paths::from_env()` with the trait in
/// scope.
pub trait PathsExt: Sized {
    /// The four directories for this process, from its own environment.
    ///
    /// # Errors
    ///
    /// The [`PathError`] naming the variable that could not be resolved.
    fn from_env() -> Result<Self, PathError>;

    /// The four directories for a variable table given as a function.
    ///
    /// # Errors
    ///
    /// The [`PathError`] naming the variable that could not be resolved.
    fn resolve<F: Fn(&str) -> Option<OsString>>(lookup: F) -> Result<Self, PathError>;

    /// Create the four directories, with the modes this design promises.
    ///
    /// # Errors
    ///
    /// The [`PathError`] naming the directory and the operating system's words.
    fn create(&self) -> Result<(), PathError>;
}

impl PathsExt for Paths {
    fn from_env() -> Result<Self, PathError> {
        Self::resolve(|variable| std::env::var_os(variable))
    }

    fn resolve<F: Fn(&str) -> Option<OsString>>(lookup: F) -> Result<Self, PathError> {
        let lookup = &lookup;
        let runtime = resolve_runtime(lookup)?;
        Ok(Paths::new(
            resolve_config(lookup)?,
            resolve_data(lookup)?,
            resolve_cache(lookup)?,
            runtime.0,
            runtime.1,
        ))
    }

    fn create(&self) -> Result<(), PathError> {
        private_dir(DirKind::Config, self.config())?;
        private_dir(DirKind::Runtime, self.runtime())?;
        directory(DirKind::Data, self.data())?;
        directory(DirKind::Cache, self.cache())?;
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
