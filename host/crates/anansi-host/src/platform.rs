// anansi-host -- the tier this build is (M8-02).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Which platform crate this host was built against, and how it is chosen.
//!
//! Everything else in the host writes `anansi_platform::Platform` and never a
//! tier's name: the trait is the contract, and this module is the one place that
//! answers "which crate implements it here".  The answer is a *build* decision --
//! a cargo feature, chosen once where the host names its dependencies -- and not a
//! conditional in the code that uses the platform.  That is invariant 12 of
//! README.md, the invariants, taken literally: the portability lint reads `cfg(...)`
//! for an operating system and would fail on `#[cfg(target_os = "…")]` here, and
//! a feature is not an operating system.  `platform-linux` is the default, which
//! is the tier 1.0 ships on; the macOS (M10) and Windows (M11) ports flip the
//! feature rather than rewrite the host.
//!
//! # One, and exactly one
//!
//! Three features name three crates, and none of the eight other combinations is a
//! host: no feature is a host with no platform, and two features are a host whose
//! platform is two answers at once.  Both are refused at compile time with a
//! sentence naming the features, because the alternative -- a build that quietly
//! picked the first one in some order -- would be a browser that says it is one
//! tier and behaves as another.
//!
//! # What this does not yet do
//!
//! Choosing the crate is not the same as being a port.  `anansi-ipc`'s transport
//! still names tokio's Unix socket types and `anansi-chrome` still links GTK 4:
//! those are the Windows (M11) and macOS (M10) ports' own work, and until they
//! land, `maak tiers` proves what can be proved -- that the host's own code
//! compiles and answers against each tier's platform crate.

#[cfg(not(any(
    feature = "platform-linux",
    feature = "platform-macos",
    feature = "platform-windows"
)))]
compile_error!(
    "anansi-host needs one platform feature: platform-linux, platform-macos or platform-windows"
);

#[cfg(any(
    all(feature = "platform-linux", feature = "platform-macos"),
    all(feature = "platform-linux", feature = "platform-windows"),
    all(feature = "platform-macos", feature = "platform-windows")
))]
compile_error!(
    "anansi-host takes exactly one platform feature, and more than one of platform-linux, platform-macos and platform-windows is on"
);

/// The platform crate this build answers with.
///
/// A type alias and not a newtype: the host wants the tier's value, and wrapping
/// it would mean writing the wrapper in every call that asks the platform
/// something.  Every method the host calls is a method of
/// [`anansi_platform::Platform`], so the crate behind the alias is invisible to
/// the code that uses it.
#[cfg(feature = "platform-linux")]
pub type HostPlatform = anansi_platform_linux::LinuxPlatform;

/// The platform crate this build answers with.
#[cfg(feature = "platform-macos")]
pub type HostPlatform = anansi_platform_macos::MacOsPlatform;

/// The platform crate this build answers with.
#[cfg(feature = "platform-windows")]
pub type HostPlatform = anansi_platform_windows::WindowsPlatform;

/// The platform this host was built for, which costs nothing to make.
///
/// It carries no state on any tier -- the answers are constants and the service
/// inventory comes from the platform crate's own table -- so the host calls this
/// where it needs a platform rather than threading one value through six modules
/// for no reason.
#[must_use]
pub fn platform() -> HostPlatform {
    HostPlatform::new()
}

#[cfg(test)]
mod tests {
    //! The seam's own test: the value the host hands to every platform call is
    //! the tier's crate, and it answers the trait.

    use anansi_platform::Platform as _;

    use super::platform;

    #[test]
    fn the_host_platform_is_the_tier_this_build_names() {
        let platform = platform();
        #[cfg(feature = "platform-linux")]
        assert_eq!(
            (platform.platform(), platform.tier()),
            ("linux", 1),
            "the default build is the Linux tier"
        );
        #[cfg(feature = "platform-macos")]
        assert_eq!((platform.platform(), platform.tier()), ("macos", 2));
        #[cfg(feature = "platform-windows")]
        assert_eq!((platform.platform(), platform.tier()), ("windows", 3));
        assert_eq!(
            platform.crate_name(),
            &format!("anansi-platform-{}", platform.platform()),
            "the crate name the doctor prints is the crate this build linked"
        );
    }
}
