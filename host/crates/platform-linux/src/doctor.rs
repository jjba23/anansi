// anansi-platform-linux -- the Linux implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `--doctor` report, as the Linux crate reaches it (README.md, the platform model and tiers
//! and 11; task M0-04, printed by M0-09, moved to the contract by M8-02).
//!
//! The report itself lives in [`anansi_platform::doctor`]: it is the same report
//! on every tier, because every value in it is a question asked of the
//! [`anansi_platform::Platform`] trait -- the identity, the four directories, each
//! service's own answer, the crate's own version.  What is Linux about it is the
//! *answers*, and those are [`crate::LinuxPlatform`]'s.
//!
//! This module stays so that the names this crate has exported since M0-04 keep
//! resolving, and so that a reader of `platform-linux` finds the door to the report
//! where it has always been.  A report for Linux is
//! `Doctor::for_platform(&LinuxPlatform::new())`.

pub use anansi_platform::doctor::{
    Doctor, PathsReport, Platform, ReportedPaths, ServiceReport, VersionReport,
};
