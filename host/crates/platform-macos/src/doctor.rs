// anansi-platform-macos -- the macOS implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `--doctor` report, as the macOS crate reaches it (README.md, the platform
//! model and tiers; task M10-01).
//!
//! The report itself lives in [`anansi_platform::doctor`]: it is the same report
//! on every tier, because every value in it is a question asked of the
//! [`anansi_platform::Platform`] trait -- the identity, the four directories, each
//! service's own answer, the crate's own version.  A report for macOS is
//! `Doctor::for_platform(&MacOsPlatform::new())`.

pub use anansi_platform::doctor::{
    Doctor, PathsReport, Platform, ReportedPaths, ServiceReport, VersionReport,
};
