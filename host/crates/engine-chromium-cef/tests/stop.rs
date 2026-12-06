// navigisto-engine-chromium-cef -- the stop probe's skip (M1-04).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The stop probe must skip before CEF is loaded, not fail in its loader.

use std::process::Command;

#[test]
fn the_stop_probe_names_its_skip_without_cef() {
    let output = Command::new(env!("CARGO_BIN_EXE_cef-stop-probe"))
        .env_remove("NAVIGISTO_CEF")
        .env_remove("CEF_PATH")
        .env_remove("LD_LIBRARY_PATH")
        .env_remove("DYLD_LIBRARY_PATH")
        .output()
        .expect("the stop probe starts");
    assert!(
        output.status.success(),
        "the stop probe exited {}: {}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        stdout.contains("skipped: NAVIGISTO_CEF is not set"),
        "the probe did not name its skip: {stdout}"
    );
}
