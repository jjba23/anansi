// navigisto-engine-chromium-cef -- the stop-only CEF probe (M1-04).
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Run the CEF stop proof, or skip it before CEF's libraries are loaded.
//!
//! `cef-probe --stop-only` is the code that stops a load in progress, but that
//! binary links libcef, so a machine without a distribution cannot even reach
//! its `NAVIGISTO_CEF` check.  This entry point is plain `std`: it checks the
//! variable first, prints the named skip README.org Section 9 asks for, and only
//! then starts its sibling probe.  `maak cef-stop` builds and runs this entry
//! point; `maak cef` runs the full probe.

use std::path::PathBuf;
use std::process::Command;

fn main() {
    let Some(cef) = std::env::var_os("NAVIGISTO_CEF") else {
        println!(
            "skipped: NAVIGISTO_CEF is not set, so this machine has no pinned CEF distribution to drive (ADR-041; the CEF-runtime stop probe is not on this run's menu)"
        );
        return;
    };
    let probe = match probe_path() {
        Ok(probe) => probe,
        Err(reason) => {
            eprintln!("FAIL: {reason}");
            std::process::exit(1);
        }
    };
    let mut command = Command::new(&probe);
    command.arg("--stop-only");
    // Pass the gate explicitly: the child's own check is the same contract, and
    // this keeps the two processes from disagreeing about inheritance.
    command.env("NAVIGISTO_CEF", &cef);
    // CEF generally needs both names: NAVIGISTO_CEF is the gate, CEF_PATH is the
    // distribution root the adapter locates its resources under.
    if std::env::var_os("CEF_PATH").is_none() {
        command.env("CEF_PATH", cef);
    }
    // Cargo copies libcef beside the binary but sets no rpath.  Prepending the
    // target directory makes a direct run work without `maak cef`'s shell
    // environment; an existing library path still wins after this directory.
    #[cfg(unix)]
    if let Some(directory) = probe.parent() {
        let variable = if cfg!(target_os = "macos") {
            "DYLD_LIBRARY_PATH"
        } else {
            "LD_LIBRARY_PATH"
        };
        let mut value = std::ffi::OsString::from(directory);
        if let Some(existing) = std::env::var_os(variable) {
            value.push(":");
            value.push(existing);
        }
        command.env(variable, value);
    }
    match command.status() {
        Ok(status) => std::process::exit(status.code().unwrap_or(1)),
        Err(error) => {
            eprintln!(
                "FAIL: the stop probe {} could not start -- {error}",
                probe.display()
            );
            std::process::exit(1);
        }
    }
}

/// `cef-probe` in this binary's directory, which Cargo and `maak cef` build
/// beside it.
fn probe_path() -> Result<PathBuf, String> {
    let current = std::env::current_exe()
        .map_err(|error| format!("the stop probe's own path is unknown: {error}"))?;
    let name = format!("cef-probe{}", std::env::consts::EXE_SUFFIX);
    let probe = current.with_file_name(name);
    probe.is_file().then_some(probe.clone()).ok_or_else(|| {
        format!(
            "{} is not beside this probe; build it with `maak cef` or `cargo build --features cef-runtime --bin cef-probe`",
            probe.display()
        )
    })
}
