// anansi-platform-windows -- the Windows platform services, as a compile-checked stub.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The Windows platform crate (README.org, Section 3.5; task M8-02).
//!
//! This is a *compile-checked stub*: it implements the portable
//! [`anansi_platform::Platform`] trait with Windows's tier and service inventory,
//! and every service refuses with a sentence naming the Windows API it needs.  It
//! carries no OS conditional, so the workspace compiles it on every tier -- that
//! is what "compile-checked" means here: the Windows port (M11) fills the
//! services in rather than inventing the crate.
//!
//! Nothing is emulated and nothing is spawned: a Windows API this build does not
//! link is a refusal with a reason, the same rule the Linux crate follows.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

use anansi_platform::{
    Clipboard, Notifications, Platform, SERVICE_NAMES, Service, ServiceError, ServiceStatus,
};

/// The name this crate answers to, in a report and in a sentence.
pub const NAME: &str = "anansi-platform-windows";

/// The platform's name, as the tier table spells it (README.org, Section 3.5).
pub const PLATFORM: &str = "windows";

/// The platform tier: Windows is tier 3.
pub const TIER: u8 = 3;

/// The version this crate was built as.
#[must_use]
pub fn version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

/// Why each service refuses on Windows, in [`SERVICE_NAMES`] order.
const REASONS: [&str; 12] = [
    "the Windows clipboard is a stub: reading and writing it needs the Win32 clipboard API, which arrives with the Windows port (M11)",
    "Windows notifications are a stub: posting one needs the WinRT toast API, which arrives with the Windows port (M11)",
    "the anansi: URL scheme is not claimed on Windows: it needs a registry entry under HKCU, which arrives with the Windows port (M11)",
    "there is no Windows single-instance lock: one arrives with the Windows port (M11), and a lock invented here would outlive a crash",
    "Windows text composition is a stub: it needs the TSF input processor, which arrives with the Windows port (M11)",
    "there is no Windows menu bar: it needs a Win32 or XAML menu, which arrives with the Windows port (M11)",
    "no Windows file dialog can be opened: it needs IFileOpenDialog, which arrives with the Windows port (M11)",
    "no Windows font enumeration: it needs DirectWrite, which arrives with the Windows port (M11)",
    "the Windows appearance is not read: it needs the registry's AppsUseLightTheme, which arrives with the Windows port (M11)",
    "Windows sleep and resume are not observed: they need WM_POWERBROADCAST, which arrives with the Windows port (M11)",
    "there is nothing to sign yet: the Windows signing hook arrives with packaging for the Windows port (M11)",
    "the socket's peer-credential gate is not in place on Windows: it needs GetNamedPipeClientProcessId, which arrives with the Windows port (M11)",
];

/// The Windows platform, as the portable [`Platform`] trait answers it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct WindowsPlatform;

impl WindowsPlatform {
    /// The Windows platform, which costs nothing to make.
    #[must_use]
    pub const fn new() -> Self {
        Self
    }
}

impl Platform for WindowsPlatform {
    fn platform(&self) -> &'static str {
        PLATFORM
    }

    fn tier(&self) -> u8 {
        TIER
    }

    fn version(&self) -> &'static str {
        version()
    }

    fn services(&self) -> Vec<ServiceStatus> {
        SERVICE_NAMES
            .into_iter()
            .zip(REASONS)
            .map(|(name, reason)| ServiceStatus::unavailable(name, reason))
            .collect()
    }
}

impl Clipboard for WindowsPlatform {
    fn text(&self) -> Result<String, ServiceError> {
        Err(ServiceError::new(Service::Clipboard, REASONS[0]))
    }

    fn set_text(&self, _text: &str) -> Result<(), ServiceError> {
        Err(ServiceError::new(Service::Clipboard, REASONS[0]))
    }
}

impl Notifications for WindowsPlatform {
    fn notify(&self, _summary: &str, _body: &str) -> Result<(), ServiceError> {
        Err(ServiceError::new(Service::Notifications, REASONS[1]))
    }
}

#[cfg(test)]
mod tests {
    //! The stub's own test: it answers the trait and covers the contract's
    //! inventory, with no other OS involved.

    use super::WindowsPlatform;
    use anansi_platform::{
        Clipboard, Notifications, Platform, SERVICE_NAMES, Service, check_inventory,
    };

    #[test]
    fn windows_answers_the_platform_trait_and_covers_the_inventory() {
        let platform = WindowsPlatform::new();
        assert_eq!(platform.platform(), "windows");
        assert_eq!(platform.tier(), 3);
        assert_eq!(platform.version(), env!("CARGO_PKG_VERSION"));

        let services = platform.services();
        assert_eq!(services.len(), SERVICE_NAMES.len());
        check_inventory(&services).expect("the Windows inventory matches the contract");
        for status in services {
            assert!(
                status.reason.is_some(),
                "{} is a stub and should refuse",
                status.name
            );
        }

        let clipboard = platform.text().expect_err("Windows is a stub");
        assert_eq!(clipboard.service, Service::Clipboard);
        assert!(
            clipboard.reason.contains("Win32 clipboard"),
            "the refusal names the Windows API: {clipboard}"
        );
        let notified = platform
            .notify("anansi", "ready")
            .expect_err("Windows is a stub");
        assert_eq!(notified.service, Service::Notifications);
        assert!(
            platform.paths().is_err(),
            "the Windows path rules arrive with the Windows port (M11)"
        );
    }
}
