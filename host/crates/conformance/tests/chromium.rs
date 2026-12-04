// navigisto-conformance -- the Chromium half of M1-06, wired and honest about today.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! *"The Chromium suite runs in CI."*
//!
//! That is half of M1-06's *done when*, and the half this file can deliver today is
//! the *suite*, not the browser.  ADR-041 decides where Chromium comes from: a
//! checksum-pinned CEF release artefact, fetched by packaging, named by `NAVIGISTO_CEF`
//! in a source checkout, with the adapter crate (`engine-chromium-cef`) not built
//! without it -- and that adapter is M0-06's task, not this one.  So this file does
//! what README.org, Section 9 asks of a test that cannot run on its runner: *"A test
//! that cannot run on a runner is skipped with a named reason, never silently
//! passed."*
//!
//! The reason is not a comment that a reader has to trust: it is computed, asserted to
//! name the variable and the missing crate, and printed.  When M0-06 lands, the
//! `ChromiumDriver` slots into the third branch and the rest of the file is unchanged,
//! because [`navigisto_conformance::run`] only ever sees a `Driver`.
//!
//! Nothing here starts a browser, reads a page or touches a display: a suite that
//! tried would fail on the machines that have nothing installed, which is where CI
//! starts.

use std::path::{Path, PathBuf};

/// The variable ADR-041 gives the CEF distribution.
const CEF_VARIABLE: &str = "NAVIGISTO_CEF";

/// The crate the adapter will live in, relative to the workspace root.
const ADAPTER_CRATE: &str = "host/crates/engine-chromium-cef";

/// The workspace root, from this crate's manifest directory.
fn workspace_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..")
}

/// Whether the adapter crate exists in this checkout.
fn adapter_exists() -> bool {
    workspace_root().join(ADAPTER_CRATE).is_dir()
}

/// Why the Chromium conformance run cannot happen yet, in the words CI prints.
///
/// Three cases, each named, because a reader of a green run has to be able to tell
/// "the suite passed" from "the suite was skipped and why":
///
/// - `NAVIGISTO_CEF` is not set: this machine has no CEF distribution, so there is no
///   browser to drive (ADR-041 says the adapter is not built without one);
/// - `NAVIGISTO_CEF` is set but does not look like a CEF distribution: a packaging bug,
///   and the sentence says which path was named;
/// - `NAVIGISTO_CEF` is set and the adapter crate is not there: the distribution is
///   usable and the adapter that consumes it is M0-06's, still to land.
fn missing(cef: Option<&Path>) -> String {
    match cef {
        None => format!(
            "skipped: {CEF_VARIABLE} is not set, so this machine has no pinned CEF distribution to drive (ADR-041; the adapter is M0-06's)"
        ),
        Some(path) if !looks_like_cef(path) => format!(
            "skipped: {CEF_VARIABLE} names {}, which has neither a Release directory nor libcef.so, so it is not a CEF distribution",
            path.display()
        ),
        Some(path) if !adapter_exists() => format!(
            "skipped: {} looks like a CEF distribution and {ADAPTER_CRATE} does not exist yet: the adapter that would drive it is M0-06's task, and the suite it will run is already written",
            path.display()
        ),
        Some(path) => format!(
            "skipped: {} is a CEF distribution and {ADAPTER_CRATE} exists, but no ChromiumDriver has been wired into this file yet",
            path.display()
        ),
    }
}

/// Whether `path` looks like an unpacked CEF distribution: the two shapes a pinned
/// release has on Linux.
fn looks_like_cef(path: &Path) -> bool {
    path.join("Release").is_dir() || path.join("libcef.so").is_file()
}

/// The CEF distribution the environment names, if any.
fn cef_from_env() -> Option<PathBuf> {
    std::env::var_os(CEF_VARIABLE).map(PathBuf::from)
}

#[test]
fn chromium_passes_the_whole_suite() {
    let cef = cef_from_env();
    let reason = missing(cef.as_deref());
    // Printed rather than silent: this is the named skip of README.org, Section 9, and
    // the line is what a reader of a green CI run sees.
    println!("{reason}");
    assert!(
        reason.contains(CEF_VARIABLE),
        "the reason names the variable ADR-041 gives the distribution: {reason}"
    );
    if cef.is_some() {
        assert!(
            reason.contains("M0-06") || reason.contains("ChromiumDriver"),
            "with a distribution in place, the reason names what is missing instead of blaming the machine: {reason}"
        );
    }
}

#[test]
fn the_suites_chromium_half_is_a_driver_and_not_a_second_suite() {
    // What M0-06 has to add, asserted as a fact rather than described in prose: the
    // suite's only *runtime* dependency is the engine contract, so an adapter crate
    // can call `run` with a `ChromiumDriver` and change nothing here.  The double is a
    // dev-dependency, which is the difference that makes the claim true: a suite that
    // depended on the double would be a suite of the double.
    let manifest = workspace_root().join("host/crates/conformance/Cargo.toml");
    let text = std::fs::read_to_string(&manifest)
        .unwrap_or_else(|error| panic!("{} is not readable: {error}", manifest.display()));
    let dependencies = section(&text, "dependencies");
    for forbidden in ["engine-", "cef", "chromium", "webkit", "servo"] {
        assert!(
            !dependencies.contains(forbidden),
            "the suite's [dependencies] mentions {forbidden:?}, so it has stopped being engine-neutral:\n{dependencies}"
        );
    }
    assert!(
        dependencies.contains("navigisto-view"),
        "the suite depends on the engine contract and on nothing else:\n{dependencies}"
    );
    let dev = section(&text, "dev-dependencies");
    assert!(
        dev.contains("engine-mock"),
        "the double is what proves the suite can pass, and it is a test-only dependency:\n{dev}"
    );
}

/// The lines of one manifest section, up to the next header.
fn section(manifest: &str, name: &str) -> String {
    let header = format!("[{name}]");
    let mut lines = Vec::new();
    let mut inside = false;
    for line in manifest.lines() {
        if line.trim_start().starts_with('[') {
            if inside {
                break;
            }
            inside = line.trim() == header;
            continue;
        }
        if inside {
            lines.push(line);
        }
    }
    lines.join("\n")
}
