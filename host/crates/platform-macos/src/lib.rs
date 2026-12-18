// anansi-platform-macos -- the macOS platform services, as a compile-checked stub.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The macOS platform crate (README.md, the platform model and tiers; task M8-02).
//!
//! This is a *compile-checked stub*: it implements the portable
//! [`anansi_platform::Platform`] trait with macOS's tier and service inventory,
//! and every service refuses with a sentence naming the macOS API it needs.  It
//! carries no OS conditional, so the workspace compiles it on every tier -- that
//! is what "compile-checked" means here: the macOS port (M10) fills the services
//! in rather than inventing the crate.
//!
//! Nothing is emulated and nothing is spawned: a macOS API this build does not
//! link is a refusal with a reason, the same rule the Linux crate follows.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

use std::path::Path;

use anansi_platform::{
    BoxedConnect, Clipboard, LocalConnection, LocalListener, Notifications, Platform,
    SERVICE_NAMES, Service, ServiceError, ServiceStatus, StopFuture,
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
    "the macOS clipboard is a stub: reading and writing it needs NSPasteboard, which arrives with the macOS port (M10)",
    "macOS notifications are a stub: posting one needs the UserNotifications framework, which arrives with the macOS port (M10)",
    "the anansi: URL scheme is not claimed on macOS: it needs a CFBundleURLTypes registration, which arrives with the macOS port (M10)",
    "there is no macOS single-instance lock: one arrives with the macOS port (M10), and a lock invented here would outlive a crash",
    "macOS text composition is a stub: it needs NSTextInputClient, which arrives with the macOS port (M10)",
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

impl Platform for MacOsPlatform {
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

    fn exec(&self, command: std::process::Command) -> std::io::Error {
        std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            format!(
                "no process can be replaced on macOS yet: it needs execvp, which arrives with the macOS port (M10), so {} was not started",
                command.get_program().to_string_lossy()
            ),
        )
    }

    fn stop_request(&self) -> std::io::Result<StopFuture> {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "macOS cannot listen for a stop request yet: it needs a kqueue EVFILT_SIGNAL source, which arrives with the macOS port (M10)",
        ))
    }

    fn connect_local(&self, path: &Path) -> std::io::Result<LocalConnection> {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            format!(
                "no macOS local socket can be connected yet: it needs an AF_UNIX connect, which arrives with the macOS port (M10): {}",
                path.display()
            ),
        ))
    }

    fn bind_local(&self, path: &Path) -> std::io::Result<Box<dyn LocalListener>> {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            format!(
                "no macOS local endpoint can be bound yet: it needs an AF_UNIX bind, which arrives with the macOS port (M10): {}",
                path.display()
            ),
        ))
    }

    fn connect_local_stream(&self, path: &Path) -> BoxedConnect {
        let message = format!(
            "no macOS local stream can be opened yet: it needs an AF_UNIX connect, which arrives with the macOS port (M10): {}",
            path.display()
        );
        Box::pin(async move {
            Err(std::io::Error::new(
                std::io::ErrorKind::Unsupported,
                message,
            ))
        })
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
    //! The stub's own test: it answers the trait and covers the contract's
    //! inventory, with no other OS involved.

    use super::MacOsPlatform;
    use anansi_platform::{
        Clipboard, Notifications, Platform, SERVICE_NAMES, Service, check_inventory,
    };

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
                "{} is a stub and should refuse",
                status.name
            );
        }

        let clipboard = platform.text().expect_err("macOS is a stub");
        assert_eq!(clipboard.service, Service::Clipboard);
        assert!(
            clipboard.reason.contains("NSPasteboard"),
            "the refusal names the macOS API: {clipboard}"
        );
        let notified = platform
            .notify("anansi", "ready")
            .expect_err("macOS is a stub");
        assert_eq!(notified.service, Service::Notifications);
        assert!(
            platform.paths().is_err(),
            "the macOS path rules arrive with the macOS port (M10)"
        );
    }

    #[test]
    fn the_macos_stub_refuses_the_process_and_transport_capabilities_by_name() {
        let platform = MacOsPlatform::new();

        let replaced = platform.exec(std::process::Command::new("anansi-core"));
        assert_eq!(replaced.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            replaced.to_string().contains("M10"),
            "the refusal names the port that brings it: {replaced}"
        );

        let stop = match platform.stop_request() {
            Err(error) => error,
            Ok(_) => panic!("the macOS stub cannot listen for a stop request"),
        };
        assert_eq!(stop.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            stop.to_string().contains("EVFILT_SIGNAL"),
            "the refusal names the macOS API: {stop}"
        );

        let connected = platform
            .connect_local(std::path::Path::new("/tmp/repl.sock"))
            .expect_err("the macOS stub has no local socket");
        assert_eq!(connected.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            connected.to_string().contains("/tmp/repl.sock"),
            "the refusal names the path: {connected}"
        );

        let bound = match platform.bind_local(std::path::Path::new("/tmp/anansi.sock")) {
            Err(error) => error,
            Ok(_) => panic!("the macOS stub has no local endpoint"),
        };
        assert_eq!(bound.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            bound.to_string().contains("AF_UNIX bind"),
            "the refusal names the macOS API: {bound}"
        );

        let opened = tokio::runtime::Builder::new_current_thread()
            .build()
            .expect("a runtime for one future")
            .block_on(platform.connect_local_stream(std::path::Path::new("/tmp/anansi.sock")));
        let opened = match opened {
            Err(error) => error,
            Ok(_) => panic!("the macOS stub has no local stream"),
        };
        assert_eq!(opened.kind(), std::io::ErrorKind::Unsupported);
        assert!(
            opened.to_string().contains("M10"),
            "the refusal names the port that brings it: {opened}"
        );
    }

    #[test]
    fn the_macos_doctor_report_is_tier_two_and_refuses_every_service() {
        let doctor = anansi_platform::doctor::Doctor::for_platform(&MacOsPlatform::new());
        assert_eq!(doctor.platform.name, "macos");
        assert_eq!(doctor.platform.tier, 2);
        assert_eq!(
            doctor.versions.first().map(|entry| entry.name),
            Some("anansi-platform-macos"),
            "the report names the crate whose version it prints"
        );
        assert!(
            doctor.services.iter().all(|entry| !entry.available),
            "every service of a stub is unavailable"
        );
        assert!(
            matches!(
                doctor.paths,
                anansi_platform::doctor::PathsReport::Unresolved { .. }
            ),
            "the macOS path rules arrive with the macOS port (M10), and the report says so instead of failing"
        );
    }
}
