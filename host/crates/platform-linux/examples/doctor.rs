// anansi-platform-linux -- the `--doctor` report for this machine.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Print the platform doctor report as JSON, the way `--doctor` will.
//!
//! This is the by-hand form of [`anansi_platform_linux::Doctor`]: an example
//! rather than a test, because the point is to read the report of *this* machine
//! with *this* environment, including an override one has just set.  The CLI
//! (M0-09) prints the same value; until it exists, this is how the report is seen.
//!
//! ```text
//! ANANSI_DATA_DIR=/tmp/anansi-data cargo run -p anansi-platform-linux \
//!     --example doctor
//! ```
//!
//! A path that cannot be resolved is not a failure of the report: the report says
//! which variable was missing and prints everything else, because a diagnostic that
//! refuses to run in the case it was written for is not a diagnostic.

use std::process::ExitCode;

use anansi_platform_linux::{Doctor, LinuxPlatform};

fn main() -> ExitCode {
    let doctor = Doctor::for_platform(&LinuxPlatform::new());
    match serde_json::to_string_pretty(&doctor) {
        Ok(json) => {
            println!("{json}");
            ExitCode::SUCCESS
        }
        Err(error) => {
            // Serialisation cannot fail for these types today (every field is a
            // string, a bool, a number or one of them in a list), so getting here
            // means a field was added that JSON cannot carry.  Saying so is still
            // better than a panic, and much better than an empty report.
            eprintln!(
                "anansi-platform-linux: the doctor report could not be written as JSON: {error}"
            );
            ExitCode::FAILURE
        }
    }
}
