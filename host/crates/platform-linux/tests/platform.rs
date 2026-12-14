// anansi-platform-linux -- the portable platform contract, as Linux answers it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The Linux half of M8-02: `platform-linux` implements the portable
//! `anansi_platform::Platform` trait, and its service inventory matches the
//! contract's canonical names in `anansi_platform::SERVICE_NAMES`.

use anansi_platform::{Platform, SERVICE_NAMES, check_inventory};
use anansi_platform_linux::LinuxPlatform;

#[test]
fn linux_answers_the_platform_trait_and_covers_the_inventory() {
    let platform = LinuxPlatform::new();
    assert_eq!(platform.platform(), "linux");
    assert_eq!(platform.tier(), 1);
    assert_eq!(platform.version(), env!("CARGO_PKG_VERSION"));

    let services = platform.services();
    assert_eq!(
        services.len(),
        SERVICE_NAMES.len(),
        "the Linux inventory must report one service per contract name"
    );
    check_inventory(&services).expect("the Linux inventory matches the contract");
    for status in services {
        assert!(
            status.reason.is_some(),
            "{} should refuse in this build",
            status.name
        );
    }
}
