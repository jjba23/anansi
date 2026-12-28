// anansi-platform-macos -- the macOS implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The macOS platform crate (README.md, the platform model and tiers; task M8-02,
//! M10-01).
//!
//! This crate is where the macOS answers live.  It implements the portable
//! [`anansi_platform::Platform`] trait with macOS's tier and service inventory,
//! and it carries no OS conditional, so the workspace compiles it on every tier --
//! that is what "compile-checked" means here: the macOS port (M10) fills the
//! services in rather than inventing the crate.
//!
//! # What is implemented today, and what is only declared
//!
//! *Implemented* is the part of macOS that is a rule or a POSIX call rather than a
//! macOS framework:
//!
//! - the four **directories**, in Apple's Library layout
//!   ([`paths`]: `$HOME/Library/Application Support/anansi/config`,
//!   `$HOME/Library/Application Support/anansi/data`,
//!   `$HOME/Library/Caches/anansi`, and a per-process runtime directory under the
//!   temporary directory, with the `ANANSI_*_DIR` overrides used as given and a
//!   refusal naming `HOME` when there is none);
//! - the **private filesystem** (`make_private_directory`, `make_private_socket`,
//!   `is_socket`): a POSIX mode and a socket's file type, the same calls Linux
//!   uses;
//! - the **process and local transport** (`exec` through `execvp`,
//!   `stop_request` through `SIGINT`/`SIGTERM`, and `connect_local`,
//!   `bind_local` and `connect_local_stream` over an `AF_UNIX` socket).
//!
//! *Declared and refusing* are the twelve services of [`SERVICE_NAMES`]: every
//! one needs a macOS framework (`NSPasteboard`, `UserNotifications`,
//! `CFBundleURLTypes`, `NSTextInputClient`, `NSMenu`, `NSOpenPanel`, `CoreText`,
//! `NSApp.effectiveAppearance`, `NSWorkspace`, the signing hook, `LOCAL_PEERCRED`)
//! that arrives with the macOS port (M10).  Nothing is emulated and nothing is
//! spawned: a macOS API this build does not link is a refusal with a reason, the
//! same rule the Linux crate follows.
//!
//! # No `unsafe`, no thread of our own, no blocking call on an interactive path
//!
//! The crate forbids unsafe code, starts no thread and has no clock: every
//! function is a computation, a single filesystem call or a call into the tokio
//! runtime the *caller* already runs ([`process::stop_request`], which installs a
//! signal handler and answers a future).

#![deny(missing_docs)]
#![deny(unsafe_op_in_unsafe_fn)]
#![forbid(unsafe_code)]

pub mod doctor;
pub mod paths;
pub mod process;
pub mod transport;

use std::path::Path;

use anansi_platform::{
    BoxedConnect, Clipboard, LocalConnection, LocalListener, Notifications, SERVICE_NAMES, Service,
    ServiceError, ServiceStatus, StopFuture,
};

pub use doctor::{Doctor, PathsReport, Platform, ReportedPaths, ServiceReport, VersionReport};
pub use paths::{
    APP_DIR, APPLICATION_SUPPORT_DIR, CACHE_DIR_VARIABLE, CACHES_DIR, CONFIG_DIR_NAME,
    CONFIG_DIR_VARIABLE, DATA_DIR_NAME, DATA_DIR_VARIABLE, DirKind, HOME_VARIABLE, LIBRARY_DIR,
    PathError, Paths, PathsExt, RUNTIME_DIR_VARIABLE,
};

/// The name this crate answers to, in a report and in a sentence.
pub const NAME: &str = "anansi-platform-macos";

/// The platform's name, as the tier table spells it (README.md, the platform model and tiers).
pub const PLATFORM: &str = "macos";

/// The platform tier: macOS is tier 2.
pub const TIER: u8 = 2;

/// The version this crate was built as.
#[must_use]
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

/// Why each service refuses on macOS, in [`SERVICE_NAMES`] order.
const REASONS: [&str; 12] = [
    "the macOS clipboard is not implemented yet: reading and writing it needs NSPasteboard, which arrives with the macOS port (M10)",
    "macOS notifications are not implemented yet: posting one needs the UserNotifications framework, which arrives with the macOS port (M10)",
    "the anansi: URL scheme is not claimed on macOS: it needs a CFBundleURLTypes registration, which arrives with the macOS port (M10)",
    "there is no macOS single-instance lock: one arrives with the macOS port (M10), and a lock invented here would outlive a crash",
    "macOS text composition is not implemented yet: it needs NSTextInputClient, which arrives with the macOS port (M10)",
    "there is no macOS menu bar: it needs NSMenu, which arrives with the macOS port (M10)",
    "no macOS file dialog can be opened: it needs NSOpenPanel and NSSavePanel, which arrive with the macOS port (M10)",
    "no macOS font enumeration: it needs CoreText, which arrives with the macOS port (M10)",
    "the macOS appearance is not read: it needs NSApp.effectiveAppearance, which arrives with the macOS port (M10)",
    "macOS sleep and resume are not observed: they need NSWorkspace notifications, which arrive with the macOS port (M10)",
    "there is nothing to sign yet: the macOS signing hook arrives with packaging for the macOS port (M10)",
    "the socket's peer-credential gate is not in place on macOS: it needs LOCAL_PEERCRED, which arrives with the macOS port (M10)",
];

/// The macOS platform, as the portable [`Platform`] trait answers it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MacOsPlatform;

impl MacOsPlatform {
    /// The macOS platform, which costs nothing to make.
    #[must_use]
    pub const fn new() -> Self {
        Self
    }
}

impl anansi_platform::Platform for MacOsPlatform {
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

    fn services(&self) -> Vec<ServiceStatus> {
        SERVICE_NAMES
            .into_iter()
            .zip(REASONS)
            .map(|(name, reason)| ServiceStatus::unavailable(name, reason))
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

    fn stop_request(&self) -> std::io::Result<StopFuture> {
        crate::process::stop_request()
    }

    fn connect_local(&self, path: &Path) -> std::io::Result<LocalConnection> {
        crate::transport::connect_local(path)
    }

    fn bind_local(&self, path: &Path) -> std::io::Result<Box<dyn LocalListener>> {
        crate::transport::bind_local(path)
    }

    fn connect_local_stream(&self, path: &Path) -> BoxedConnect {
        crate::transport::connect_local_stream(path)
    }
}

impl Clipboard for MacOsPlatform {
    fn text(&self) -> Result<String, ServiceError> {
        Err(ServiceError::new(Service::Clipboard, REASONS[0]))
    }

    fn set_text(&self, _text: &str) -> Result<(), ServiceError> {
        Err(ServiceError::new(Service::Clipboard, REASONS[0]))
    }
}

impl Notifications for MacOsPlatform {
    fn notify(&self, _summary: &str, _body: &str) -> Result<(), ServiceError> {
        Err(ServiceError::new(Service::Notifications, REASONS[1]))
    }
}

#[cfg(test)]
mod tests {
    //! The crate's own tests: it answers the trait and covers the contract's
    //! inventory, and its macOS path rules resolve from a table with no other OS
    //! involved.

    use std::ffi::OsString;
    use std::path::PathBuf;

    use anansi_platform::{
        Clipboard, Notifications, Platform, SERVICE_NAMES, Service, check_inventory,
    };

    use super::{
        APP_DIR, APPLICATION_SUPPORT_DIR, CACHES_DIR, CONFIG_DIR_NAME, CONFIG_DIR_VARIABLE,
        DATA_DIR_NAME, DATA_DIR_VARIABLE, HOME_VARIABLE, LIBRARY_DIR, MacOsPlatform, Paths,
        PathsExt, RUNTIME_DIR_VARIABLE,
    };

    /// A lookup over a variable table, so the rules are proved with no environment
    /// touched.
    fn lookup(table: Vec<(&str, PathBuf)>) -> impl Fn(&str) -> Option<OsString> {
        move |variable| {
            table
                .iter()
                .find(|(name, _)| *name == variable)
                .map(|(_, path)| path.clone().into_os_string())
        }
    }

    #[test]
    fn macos_answers_the_platform_trait_and_covers_the_inventory() {
        let platform = MacOsPlatform::new();
        assert_eq!(platform.platform(), "macos");
        assert_eq!(platform.tier(), 2);
        assert_eq!(platform.version(), env!("CARGO_PKG_VERSION"));

        let services = platform.services();
        assert_eq!(services.len(), SERVICE_NAMES.len());
        check_inventory(&services).expect("the macOS inventory matches the contract");
        for status in services {
            assert!(
                status.reason.is_some(),
                "{} is not implemented on macOS yet and should refuse",
                status.name
            );
        }

        let clipboard = platform.text().expect_err("macOS has no clipboard yet");
        assert_eq!(clipboard.service, Service::Clipboard);
        assert!(
            clipboard.reason.contains("NSPasteboard"),
            "the refusal names the macOS API: {clipboard}"
        );
        let notified = platform
            .notify("anansi", "ready")
            .expect_err("macOS has no notifications yet");
        assert_eq!(notified.service, Service::Notifications);
        assert!(
            notified.reason.contains("UserNotifications"),
            "the refusal names the macOS framework: {notified}"
        );
    }

    #[test]
    fn the_macos_library_rules_resolve_config_data_and_cache_under_home() {
        let home = PathBuf::from("/Users/someone");
        let paths = Paths::resolve(lookup(vec![(HOME_VARIABLE, home.clone())]))
            .expect("HOME names the four directories");
        let support = home.join(LIBRARY_DIR).join(APPLICATION_SUPPORT_DIR);
        assert_eq!(
            paths.config(),
            support.join(APP_DIR).join(CONFIG_DIR_NAME),
            "the config directory is the application's config folder in Application Support"
        );
        assert_eq!(
            paths.data(),
            support.join(APP_DIR).join(DATA_DIR_NAME),
            "the data directory is the application's data folder in Application Support"
        );
        assert_eq!(
            paths.cache(),
            home.join(LIBRARY_DIR).join(CACHES_DIR).join(APP_DIR),
            "the cache directory is the application's folder in Caches"
        );
        let pid = std::process::id();
        assert_eq!(
            paths.runtime(),
            std::env::temp_dir().join(format!("{APP_DIR}-{pid}")),
            "macOS has no XDG_RUNTIME_DIR, so the runtime directory is this run's own under TMPDIR"
        );
        assert!(
            paths.runtime_owned(),
            "the temporary-directory fallback is this run's to remove"
        );
    }

    #[test]
    fn overrides_are_used_as_given_and_a_relative_one_is_refused() {
        let paths = Paths::resolve(lookup(vec![
            (HOME_VARIABLE, PathBuf::from("/Users/someone")),
            (CONFIG_DIR_VARIABLE, PathBuf::from("/tmp/mac-config")),
            (DATA_DIR_VARIABLE, PathBuf::from("/tmp/mac-data")),
            (RUNTIME_DIR_VARIABLE, PathBuf::from("/tmp/mac-runtime")),
        ]))
        .expect("the overrides resolve");
        assert_eq!(paths.config(), std::path::Path::new("/tmp/mac-config"));
        assert_eq!(paths.data(), std::path::Path::new("/tmp/mac-data"));
        assert_eq!(paths.runtime(), std::path::Path::new("/tmp/mac-runtime"));
        assert!(!paths.runtime_owned(), "a named runtime directory is kept");

        let relative = Paths::resolve(lookup(vec![
            (HOME_VARIABLE, PathBuf::from("/Users/someone")),
            (DATA_DIR_VARIABLE, PathBuf::from("data")),
        ]));
        assert!(
            matches!(relative, Err(super::PathError::NotAbsolute { .. })),
            "a relative override is refused by name"
        );

        let missing_home = Paths::resolve(lookup(vec![]));
        assert!(
            matches!(
                missing_home,
                Err(super::PathError::Missing {
                    variable: HOME_VARIABLE,
                    ..
                })
            ),
            "a process with no HOME is refused with a sentence that names HOME"
        );
    }

    #[test]
    fn the_macos_doctor_report_is_tier_two_and_refuses_every_service() {
        let platform = MacOsPlatform::new();
        let home = PathBuf::from("/Users/someone");
        let paths = Paths::resolve(lookup(vec![(HOME_VARIABLE, home)]))
            .expect("HOME names the four directories");
        let doctor = anansi_platform::doctor::Doctor::with_paths(&platform, &paths);
        assert_eq!(doctor.platform.name, "macos");
        assert_eq!(doctor.platform.tier, 2);
        assert_eq!(
            doctor.versions.first().map(|entry| entry.name),
            Some("anansi-platform-macos"),
            "the report names the crate whose version it prints"
        );
        assert!(
            doctor.services.iter().all(|entry| !entry.available),
            "every macOS framework service is still unavailable"
        );
        assert!(
            matches!(
                doctor.paths,
                anansi_platform::doctor::PathsReport::Resolved(_)
            ),
            "the macOS path rules resolve, so the doctor reports them"
        );
    }
}
