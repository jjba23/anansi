// anansi-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The Linux platform services of anansi (README.md, the platform model and tiers and the modules;
//! task M0-04).
//!
//! This crate is where the tree's OS-specific code is *allowed* to live.  The
//! host, the core and everything between them are written against a portable
//! vocabulary -- paths, a clipboard, notifications, an IME, menus, a URL scheme,
//! a single instance, file dialogs, fonts, dark mode, power events, signing hooks
//! (the platform model and tiers) -- and the only place that vocabulary meets a system call is a
//! `platform-*` crate.  Invariant 12 of the invariants is the rule this crate exists
//! to satisfy: no OS conditional outside `platform/`, `view/` and the engine
//! adapters, and a lint enforces it.
//!
//! # What is implemented today, and what is only declared
//!
//! *Implemented* is [`Paths`]: the config, data, cache and runtime directories
//! resolved by the XDG base-directory rules with explicit overrides, an error that
//! names the variable it needed, [`Paths::create`] making them with the modes this
//! design promises, and the socket and data-file paths derived from them.  Paths
//! are a capability and not a guess (the configuration): with this module in place the
//! rest of the tree may hold a `PathBuf` and no rule about where it came from.
//!
//! *Implemented* beside the paths are the capabilities the host used to reach an
//! OS for on its own: the private filesystem (`make_private_directory`,
//! `make_private_socket`, `is_socket`), the two process calls the launcher needs
//! (`exec_command`, `stop_request`) and the local socket the REPL client connects
//! to (`connect_local`).  They are the same kind of thing as the path rules: a
//! Linux answer to a portable question, so that nothing outside a `platform-*`
//! crate names `std::os::unix` or `tokio::signal::unix`.
//!
//! *Declared and refusing* is every other service in the list.  [`services`]
//! carries the two traits this milestone needs ([`Clipboard`] and
//! [`Notifications`]) and a Linux implementation of each which returns
//! [`ServiceError`] with a reason that names what the service still needs; the
//! ten remaining services are declared as values of [`Service`] with the same kind
//! of reason.  A silent no-op is the one thing none of them does, and nothing is
//! emulated by a different service -- `wl-copy`, `xclip`, `notify-send` and the
//! desktop portal are all *different* services with different semantics, which
//! The platform model and tiers forbids substituting, so no program is spawned and no portal,
//! D-Bus or GTK dependency is taken on.
//!
//! [`doctor`] assembles both halves into the report `--doctor` will print
//! (M0-09): the tier, the resolved paths, every service with its reason, and the
//! versions this crate can state without guessing.
//!
//! # Why there is no OS conditional in this crate
//!
//! There is nothing for one to select.  This crate *is* the Linux implementation,
//! so an OS conditional here would mean the code it guards belongs in a generic
//! module instead, and a second platform crate reads the same shapes without it.
//!
//! Which platform crate a host builds against is a decision made once, where the
//! host names its dependency, and cargo resolves it at build time; it is not a
//! conditional sprinkled through the code that uses the services.  This crate
//! carries no conditional-compilation attribute of any kind, so
//! `grep -rn 'cfg(target_os' host/crates/platform-linux` finds nothing and the
//! portability lint of M0-04 has nothing to except here.
//!
//! # The public surface carries no OS type
//!
//! Every public item here is `PathBuf`, `String`, a number or one of this crate's
//! own types.  A caller never names a Unix type, which is what the modules ask of
//! a `platform-*` module ("must never leak OS types into the core") and what makes
//! `platform-windows` a counterpart rather than a rewrite.  The unix imports in
//! the crate live in [`paths`], where a directory or socket mode is set or a
//! path's type is read, in [`transport`], where a socket is connected, and in
//! [`process`], where a program image is replaced, and each is named there for
//! what it selects.
//!
//! # No `unsafe`, no thread of our own, no blocking call on an interactive path
//!
//! The crate forbids unsafe code, starts no thread and has no clock: every
//! function is a computation, a single filesystem call or a call into the tokio
//! runtime the *caller* already runs ([`process::stop_request`], which installs a
//! signal handler and answers a future).  [`Paths::create`] does touch the
//! filesystem, and it is meant to be called once, at start-up, by the process
//! that owns the platform state (invariant 4) -- there is no UI path in this build
//! for it to block, and there will not be one when the chrome arrives, because
//! nothing here is called per frame.

#![deny(missing_docs)]
#![deny(unsafe_op_in_unsafe_fn)]
#![forbid(unsafe_code)]

pub mod doctor;
pub mod paths;
pub mod process;
pub mod services;
pub mod transport;

use std::path::Path;

pub use doctor::{Doctor, PathsReport, Platform, ReportedPaths, ServiceReport, VersionReport};
pub use paths::{DirKind, PathError, Paths, PathsExt};
pub use services::{
    Clipboard, LinuxClipboard, LinuxNotifications, LinuxServices, Notifications, Service,
    ServiceError,
};

/// The name this crate answers to, in a report and in a sentence.
///
/// It is the package name, spelled the way a log line and a JSON field would want
/// it: lowercase, hyphenated, and the same token the workspace's member list uses.
pub const NAME: &str = "anansi-platform-linux";

/// The platform's name, as the platform tier table spells it (README.md,
/// the platform model and tiers).
pub const PLATFORM: &str = "linux";

/// The platform tier this crate is: Linux is tier 1, the tier 1.0 ships on.
///
/// The number is the table's, not an invention: the platform model and tiers order Linux first
/// because it is the only tier where every engine of the portfolio has an
/// embedding path today.
pub const TIER: u8 = 1;

/// The version this crate was built as.
///
/// The package inherits the workspace version, so the number is written once, in
/// the root `Cargo.toml`, and this reads it at compile time.  The doctor report
/// publishes it; nothing else reads it, and nothing should have to.
#[must_use]
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

/// The Linux platform, as the portable [`Platform`](anansi_platform::Platform)
/// trait answers it.
///
/// It carries no state: the Linux answers are constants and the service inventory
/// comes from [`Service::ALL`], so there is one table of services and not two.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LinuxPlatform;

impl LinuxPlatform {
    /// The Linux platform, which costs nothing to make.
    #[must_use]
    pub const fn new() -> Self {
        Self
    }
}

impl anansi_platform::Platform for LinuxPlatform {
    fn platform(&self) -> &'static str {
        PLATFORM
    }

    fn tier(&self) -> u8 {
        TIER
    }

    fn version(&self) -> &'static str {
        version()
    }

    fn crate_name(&self) -> &'static str {
        NAME
    }

    fn services(&self) -> Vec<anansi_platform::ServiceStatus> {
        Service::ALL
            .iter()
            .map(|service| match service.availability() {
                // M7-06's R-2: the peer-credential gate is the one service this
                // build answers, so the inventory has to say so rather than report
                // every row absent.
                Ok(()) => anansi_platform::ServiceStatus::available(service.name()),
                Err(refusal) => {
                    anansi_platform::ServiceStatus::unavailable(service.name(), refusal.reason)
                }
            })
            .collect()
    }

    fn make_private_directory(&self, path: &Path) -> std::io::Result<()> {
        crate::paths::make_private_directory(path)
    }

    fn make_private_socket(&self, path: &Path) -> std::io::Result<()> {
        crate::paths::make_private_socket(path)
    }

    fn is_socket(&self, path: &Path) -> std::io::Result<bool> {
        crate::paths::is_socket(path)
    }

    fn paths(&self) -> Result<Paths, PathError> {
        <Paths as crate::paths::PathsExt>::from_env()
    }

    fn create_paths(&self, paths: &Paths) -> Result<(), PathError> {
        crate::paths::PathsExt::create(paths)
    }

    fn exec(&self, command: std::process::Command) -> std::io::Error {
        crate::process::exec_command(command)
    }

    fn stop_request(&self) -> std::io::Result<anansi_platform::StopFuture> {
        crate::process::stop_request()
    }

    fn connect_local(&self, path: &Path) -> std::io::Result<anansi_platform::LocalConnection> {
        crate::transport::connect_local(path)
    }

    fn bind_local(&self, path: &Path) -> std::io::Result<Box<dyn anansi_platform::LocalListener>> {
        crate::transport::bind_local(path)
    }

    fn connect_local_stream(&self, path: &Path) -> anansi_platform::BoxedConnect {
        crate::transport::connect_local_stream(path)
    }
}

impl Clipboard for LinuxPlatform {
    fn text(&self) -> Result<String, ServiceError> {
        LinuxClipboard::new().text()
    }

    fn set_text(&self, text: &str) -> Result<(), ServiceError> {
        LinuxClipboard::new().set_text(text)
    }
}

impl Notifications for LinuxPlatform {
    fn notify(&self, summary: &str, body: &str) -> Result<(), ServiceError> {
        LinuxNotifications::new().notify(summary, body)
    }
}
