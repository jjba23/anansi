// anansi-platform -- the portable platform contract.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The platform contract: what every `platform-*` crate answers about itself
//! (README.org, Section 3.5; task M8-02).
//!
//! The design gives one crate per tier -- `platform-linux`, `platform-macos` and
//! `platform-windows` -- and says they implement one trait, with paths and the
//! services of Section 3.5 and a missing service a runtime error with a reason
//! rather than a silent no-op.  This crate is that trait, and the small portable
//! value a service's state is reported as.  It names no operating system and
//! calls no system service, so its tests run on every tier without needing the
//! other two.
//!
//! # What the trait answers today
//!
//! [`Platform::platform`], [`Platform::tier`] and [`Platform::version`] are the
//! identity the tier table (Section 3.5) gives: Linux is tier 1, macOS tier 2
//! and Windows tier 3.  [`Platform::services`] is the inventory: one
//! [`ServiceStatus`] per service in [`SERVICE_NAMES`], with the reason it is
//! unavailable or `None` when this build has it.  The names are the contract's
//! own [`SERVICE_NAMES`], and [`check_inventory`] is the shared assertion the
//! platform crates' tests make, so three crates cannot disagree about the list.
//!
//! # What is not here yet
//!
//! The trait does not carry paths or the clipboard and notification methods
//! yet: `platform-linux` owns the `Paths`, `Clipboard` and `Notifications` shapes
//! M0-04 landed, and lifting them behind this trait is the rest of M8-02.  Today
//! the trait is the identity and the service inventory, which is what the macOS
//! and Windows stubs compile against and what a host can ask without naming a
//! platform crate.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

use std::io;
use std::path::Path;

/// The twelve services of Section 3.5 plus the socket's peer-credential gate, in
/// the order every platform crate reports them.
///
/// The names are kebab-case and are the wire spelling `--doctor` prints.  The
/// list is canonical: a platform crate's [`Platform::services`] reports one entry
/// per name here, and its test checks the two agree.
pub const SERVICE_NAMES: [&str; 12] = [
    "clipboard",
    "notifications",
    "url-scheme",
    "single-instance",
    "ime",
    "menus",
    "file-dialogs",
    "fonts",
    "dark-mode",
    "power-events",
    "signing-hooks",
    "peer-credentials",
];

/// One service's state on one platform: its name and, when it is unavailable,
/// the sentence saying what it still needs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ServiceStatus {
    /// The service's name, one of [`SERVICE_NAMES`].
    pub name: &'static str,
    /// Why the service is unavailable, or `None` when this build has it.  A
    /// reason is a clause a report completes: it names what is missing and never
    /// ends in a period.
    pub reason: Option<&'static str>,
}

impl ServiceStatus {
    /// A service this build can use.
    #[must_use]
    pub const fn available(name: &'static str) -> Self {
        Self { name, reason: None }
    }

    /// A service this build cannot use, with the clause saying what it needs.
    #[must_use]
    pub const fn unavailable(name: &'static str, reason: &'static str) -> Self {
        Self {
            name,
            reason: Some(reason),
        }
    }

    /// Whether this build can use the service.
    #[must_use]
    pub const fn is_available(&self) -> bool {
        self.reason.is_none()
    }
}

/// One platform crate's answer about itself and its services.
///
/// The host builds against one platform crate and asks it through this trait, so
/// a caller writes `Platform` and not `LinuxPlatform`; the three crates are
/// interchangeable at compile time, and the macOS and Windows ones are
/// compile-checked stubs today.
pub trait Platform {
    /// The platform's name, as the tier table spells it: `linux`, `macos` or
    /// `windows`.
    fn platform(&self) -> &'static str;

    /// The platform tier: Linux 1, macOS 2, Windows 3 (README.org, Section 3.5).
    fn tier(&self) -> u8;

    /// The version the platform crate was built as.
    fn version(&self) -> &'static str;

    /// The service inventory, one [`ServiceStatus`] per [`SERVICE_NAMES`] entry,
    /// in that order.
    fn services(&self) -> Vec<ServiceStatus>;

    /// Create `path` as a directory only this user can enter (mode 0700 on
    /// Linux), creating any missing parents.
    ///
    /// The default refuses with [`io::ErrorKind::Unsupported`] naming the path: a
    /// platform crate that has not implemented this capability must not leave a
    /// world-readable directory behind a silent success.
    ///
    /// # Errors
    ///
    /// The operating system's error when the directory cannot be created or made
    /// private, or [`io::ErrorKind::Unsupported`] from the default.
    fn make_private_directory(&self, path: &Path) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate has no private-directory support yet: {}",
                path.display()
            ),
        ))
    }

    /// Make the socket at `path` readable and writable only by its owner (mode
    /// 0600 on Linux).
    ///
    /// The default refuses; see [`Platform::make_private_directory`].
    ///
    /// # Errors
    ///
    /// The operating system's error when the mode cannot be set, or
    /// [`io::ErrorKind::Unsupported`] from the default.
    fn make_private_socket(&self, path: &Path) -> io::Result<()> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate has no private-socket support yet: {}",
                path.display()
            ),
        ))
    }

    /// Whether `path` is a socket.
    ///
    /// The default refuses; see [`Platform::make_private_directory`].
    ///
    /// # Errors
    ///
    /// The operating system's error when the path cannot be inspected (including
    /// [`io::ErrorKind::NotFound`] for a missing path), or
    /// [`io::ErrorKind::Unsupported`] from the default.
    fn is_socket(&self, path: &Path) -> io::Result<bool> {
        Err(io::Error::new(
            io::ErrorKind::Unsupported,
            format!(
                "this platform crate cannot tell a socket yet: {}",
                path.display()
            ),
        ))
    }
}

/// Check that `services` covers [`SERVICE_NAMES`] in order and that every stated
/// reason is a non-empty clause, answering the first problem.
///
/// It is the shared assertion each platform crate's own test makes, so the three
/// crates cannot disagree about the inventory or ship an empty reason.
///
/// # Errors
///
/// Returns the sentence naming the first mismatch: a wrong length, a service out
/// of order, or a reason that is blank.
pub fn check_inventory(services: &[ServiceStatus]) -> Result<(), String> {
    if services.len() != SERVICE_NAMES.len() {
        return Err(format!(
            "the inventory has {} services and the contract names {}",
            services.len(),
            SERVICE_NAMES.len()
        ));
    }
    for (status, expected) in services.iter().zip(SERVICE_NAMES) {
        if status.name != expected {
            return Err(format!(
                "the inventory lists {} where the contract names {expected}",
                status.name
            ));
        }
        if let Some(reason) = status.reason
            && reason.trim().is_empty()
        {
            return Err(format!(
                "{} has an empty reason, which says nothing",
                status.name
            ));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    //! The contract's own tests: a fake platform implements the trait without
    //! any operating system, which is what M8-02 asks of the platform trait.

    use super::{Platform, SERVICE_NAMES, ServiceStatus, check_inventory};

    /// A platform nobody ships: it exists only to prove the trait is implementable
    /// and testable with no other OS.
    struct FakePlatform;

    impl Platform for FakePlatform {
        fn platform(&self) -> &'static str {
            "test"
        }

        fn tier(&self) -> u8 {
            0
        }

        fn version(&self) -> &'static str {
            "0.0.0"
        }

        fn services(&self) -> Vec<ServiceStatus> {
            SERVICE_NAMES
                .into_iter()
                .map(|name| ServiceStatus::unavailable(name, "the test platform has no service"))
                .collect()
        }
    }

    #[test]
    fn the_unimplemented_capabilities_refuse_by_name() {
        let platform = FakePlatform;
        for error in [
            platform
                .make_private_directory(std::path::Path::new("/x"))
                .unwrap_err(),
            platform
                .make_private_socket(std::path::Path::new("/x"))
                .unwrap_err(),
            platform.is_socket(std::path::Path::new("/x")).unwrap_err(),
        ] {
            assert_eq!(error.kind(), std::io::ErrorKind::Unsupported);
            assert!(
                error.to_string().contains("/x"),
                "the refusal names the path: {error}"
            );
        }
    }

    #[test]
    fn the_trait_is_implementable_and_testable_without_another_os() {
        let platform = FakePlatform;
        assert_eq!(platform.platform(), "test");
        assert_eq!(platform.tier(), 0);
        assert_eq!(platform.version(), "0.0.0");
        let services = platform.services();
        assert_eq!(services.len(), SERVICE_NAMES.len());
        check_inventory(&services).expect("the fake platform covers the inventory");
    }

    #[test]
    fn an_inventory_with_a_wrong_name_or_empty_reason_is_refused() {
        let mut services: Vec<ServiceStatus> = SERVICE_NAMES
            .into_iter()
            .map(|name| ServiceStatus::unavailable(name, "a clause long enough to say something"))
            .collect();
        check_inventory(&services).expect("the baseline inventory is valid");

        services[0] = ServiceStatus::unavailable("clipboard", "   ");
        assert!(
            check_inventory(&services).is_err(),
            "an empty reason is refused"
        );

        services[0] = ServiceStatus::available("clipboard");
        check_inventory(&services)
            .expect("an available service is legitimate once a backend lands");
        assert!(services[0].is_available());

        services[1] = ServiceStatus::unavailable("nope", "a clause");
        assert!(
            check_inventory(&services).is_err(),
            "a name the contract does not list is refused"
        );
    }
}
