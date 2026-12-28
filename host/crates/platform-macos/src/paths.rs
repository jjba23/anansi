// anansi-platform-macos -- the macOS implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The four directories anansi keeps, resolved the way macOS lays out a user's
//! Library directory (README.md, the platform model and tiers, the configuration
//! and the IPC; task M10-01).
//!
//! Paths are a *capability*, not a guess (README.md, the configuration).  Neither
//! the core nor the host contains a `/usr/share` literal or a home-directory rule
//! of its own: they are handed directories by this module, which is the only place
//! in the tree where "where does this OS put a config file" is asked and answered.
//! The macOS answers are Apple's `Library` layout, not XDG's, so a macOS build
//! keeps its files where every other macOS program keeps its own.
//!
//! # The rules, in order
//!
//! | Directory | Override (used as given) | macOS rule |
//! |-----------+--------------------------+------------|
//! | config | `ANANSI_CONFIG_DIR` | `$HOME/Library/Application Support/anansi/config` |
//! | data | `ANANSI_DATA_DIR` | `$HOME/Library/Application Support/anansi/data` |
//! | cache | `ANANSI_CACHE_DIR` | `$HOME/Library/Caches/anansi` |
//! | runtime | `ANANSI_RUNTIME_DIR` | the temporary directory, per process |
//!
//! An override names the directory *itself* and is used as given, because the
//! person who set it has already decided where the files go.  The two Application
//! Support directories are distinct siblings under the application's own folder:
//! macOS has one Application Support area for both the configuration and the data,
//! and anansi keeps the same two-kind split Linux has rather than folding them
//! together.  The cache directory is `~/Library/Caches/anansi`, which is where
//! macOS expects files that can be lost and rebuilt.
//!
//! macOS has no `XDG_RUNTIME_DIR`, so the runtime directory has two rules instead
//! of Linux's three: the override as given, and a directory of this run's own
//! under the temporary directory (`std::env::temp_dir()`, which is the per-user
//! `TMPDIR` on macOS).  [`Paths::runtime_owned`] says whether the directory is
//! that fallback, which is the one a process removes on the way out.  The
//! *names* match the launcher's and Linux's on purpose: one environment contract
//! for every tier.
//!
//! # Refusals
//!
//! A relative or empty override is refused with [`PathError::NotAbsolute`], which
//! names the variable and the value: files that move depending on the working
//! directory are worse than a sentence saying what is wrong.  A process with no
//! `HOME` is refused with [`PathError::Missing`] naming `HOME`, never a directory
//! under the current working directory: there is no documented location for
//! `$HOME/Library` in a process that does not have a home.
//!
//! # What is created, and what is only a path
//!
//! [`Paths::create`] makes the four directories.  The config and runtime
//! directories are made private (mode 0700): the runtime directory is where the
//! IPC socket and the core's REPL socket live (the IPC, the REPL), and the config
//! directory holds what the user's policy *is*.  The data and cache directories are
//! created with the mode the umask gives them -- the data directory's *files* are
//! the private thing (the security and privacy chapter: history and bookmark files
//! are created 0600), and a cache directory is disposable, so neither directory
//! asks for a mode of its own.
//!
//! Nothing else is created.  [`Paths::socket`], [`Paths::bookmarks`],
//! [`Paths::history`] and [`Paths::session`] are path arithmetic: the socket is
//! bound by the host that owns it, and the tree files are the core's to write, in
//! their own formats, with their own atomic-write rule (the trees).

use std::ffi::OsString;
use std::path::{Path, PathBuf};

// The one OS-specific import in this crate: a directory mode is a POSIX call, and
// `std` only offers it per platform.  It is used by `Paths::create` and by nothing
// else, so no caller of this crate ever names a Unix type (README.md, the modules:
// a platform module must not leak OS types upward).
use std::os::unix::fs::PermissionsExt as _;

/// The directory name anansi uses for its own folder in Application Support and
/// Caches.
pub const APP_DIR: &str = "anansi";

/// The variable that overrides the config directory.
pub const CONFIG_DIR_VARIABLE: &str = "ANANSI_CONFIG_DIR";

/// The variable that overrides the data directory.
pub const DATA_DIR_VARIABLE: &str = "ANANSI_DATA_DIR";

/// The variable that overrides the cache directory.
pub const CACHE_DIR_VARIABLE: &str = "ANANSI_CACHE_DIR";

/// The variable that overrides the runtime directory.
pub const RUNTIME_DIR_VARIABLE: &str = "ANANSI_RUNTIME_DIR";

/// The variable the Library-directory fallbacks are built from.
///
/// It is read from the environment like any other, and it is the one variable
/// whose absence has no fallback: anansi does not invent a home.
pub const HOME_VARIABLE: &str = "HOME";

/// The user's Library directory, inside `$HOME`.
pub const LIBRARY_DIR: &str = "Library";

/// The Application Support directory, where the config and data directories live.
pub const APPLICATION_SUPPORT_DIR: &str = "Application Support";

/// The Caches directory, where the cache directory lives.
pub const CACHES_DIR: &str = "Caches";

/// The config directory's name inside the application's Application Support folder.
pub const CONFIG_DIR_NAME: &str = "config";

/// The data directory's name inside the application's Application Support folder.
pub const DATA_DIR_NAME: &str = "data";

pub use anansi_platform::{
    BOOKMARKS_FILE, DirKind, HISTORY_FILE, PathError, Paths, SESSION_FILE, SOCKET_FILE,
};

/// The mode of a directory that only this user may look inside.
pub const PRIVATE_DIR_MODE: u32 = 0o700;

/// The mode of a socket that only this user may connect to.
pub const PRIVATE_SOCKET_MODE: u32 = 0o600;

/// The macOS rules for the four directories, and the macOS way to create them.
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

/// The config directory: override, else `$HOME/Library/Application Support/anansi/config`.
fn resolve_config(lookup: &dyn Fn(&str) -> Option<OsString>) -> Result<PathBuf, PathError> {
    base(
        lookup,
        DirKind::Config,
        CONFIG_DIR_VARIABLE,
        &[
            LIBRARY_DIR,
            APPLICATION_SUPPORT_DIR,
            APP_DIR,
            CONFIG_DIR_NAME,
        ],
    )
}

/// The data directory: override, else `$HOME/Library/Application Support/anansi/data`.
fn resolve_data(lookup: &dyn Fn(&str) -> Option<OsString>) -> Result<PathBuf, PathError> {
    base(
        lookup,
        DirKind::Data,
        DATA_DIR_VARIABLE,
        &[LIBRARY_DIR, APPLICATION_SUPPORT_DIR, APP_DIR, DATA_DIR_NAME],
    )
}

/// The cache directory: override, else `$HOME/Library/Caches/anansi`.
fn resolve_cache(lookup: &dyn Fn(&str) -> Option<OsString>) -> Result<PathBuf, PathError> {
    base(
        lookup,
        DirKind::Cache,
        CACHE_DIR_VARIABLE,
        &[LIBRARY_DIR, CACHES_DIR, APP_DIR],
    )
}

/// The one rule the config, data and cache directories share.
fn base(
    lookup: &dyn Fn(&str) -> Option<OsString>,
    kind: DirKind,
    override_variable: &'static str,
    home_parts: &[&str],
) -> Result<PathBuf, PathError> {
    if let Some(value) = lookup(override_variable) {
        return absolute(kind, override_variable, value);
    }
    match lookup(HOME_VARIABLE) {
        Some(home) => {
            let mut path = absolute(kind, HOME_VARIABLE, home)?;
            for part in home_parts {
                path = path.join(part);
            }
            Ok(path)
        }
        None => Err(PathError::Missing {
            kind,
            variable: HOME_VARIABLE,
            because: match kind {
                DirKind::Config => {
                    "macOS puts the config directory at $HOME/Library/Application Support/anansi/config, and no override was set"
                }
                DirKind::Data => {
                    "macOS puts the data directory at $HOME/Library/Application Support/anansi/data, and no override was set"
                }
                DirKind::Cache => {
                    "macOS puts the cache directory at $HOME/Library/Caches/anansi, and no override was set"
                }
                DirKind::Runtime => {
                    "the runtime directory falls back to the temporary directory, which a process with no HOME still has"
                }
            },
        }),
    }
}

/// The runtime directory, and whether it is this run's own.
///
/// Two rules: the override as given, and a directory of this run's own under the
/// temporary directory.  macOS has no `XDG_RUNTIME_DIR`; `std::env::temp_dir()` is
/// the per-user `TMPDIR` there, which is the right place for a socket of this
/// run's own.  The name carries the process id so two launchers cannot share a
/// socket by accident.
fn resolve_runtime(
    lookup: &dyn Fn(&str) -> Option<OsString>,
) -> Result<(PathBuf, bool), PathError> {
    if let Some(value) = lookup(RUNTIME_DIR_VARIABLE) {
        return Ok((
            absolute(DirKind::Runtime, RUNTIME_DIR_VARIABLE, value)?,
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
/// An empty value fails this check, which is the intended answer: an empty
/// override is a program asking for a directory called nothing.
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
