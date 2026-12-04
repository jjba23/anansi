// navigisto-host -- the platform side of navigisto: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! What M0-01 promises: the crate builds, it says who it is, and the binary is
//! wired to the library rather than to a second copy of the same string.
//!
//! There is one thing worth testing this early and it is not `version()`: it is
//! that the name and version a launcher, a protocol handshake and `--version`
//! (M0-09) will report come from one place.  The shape of the number is
//! asserted rather than its value, because the value lives in the root
//! `Cargo.toml` and a test that repeated "0.6.0" would be a second copy to keep
//! in step by hand.

use std::process::Command;

/// Splits `MAJOR.MINOR.PATCH` into its three numbers, or `None` if the string is
/// not exactly that.
///
/// Written by hand on purpose: a version string is two lines of a test's
/// business, and a semver dependency would be a dependency the host has to
/// justify to `maak ci` for the rest of its life.  Leading `+` and `-` are
/// rejected here even though `u64`'s parser would take them, because
/// `^[0-9]+\.[0-9]+\.[0-9]+$` is the shape we promise.
fn numbers_of(version: &str) -> Option<[u64; 3]> {
    let mut fields = version.split('.');
    let major = fields.next()?;
    let minor = fields.next()?;
    let patch = fields.next()?;
    if fields.next().is_some() {
        return None;
    }

    let number = |field: &str| -> Option<u64> {
        if field.is_empty() || !field.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        field.parse::<u64>().ok()
    };

    Some([number(major)?, number(minor)?, number(patch)?])
}

#[test]
fn version_is_three_numeric_components() {
    let version = navigisto_host::version();
    let numbers = numbers_of(version)
        .unwrap_or_else(|| panic!("version() is not MAJOR.MINOR.PATCH: {version:?}"));

    // Comparing the re-rendered number to the string also proves the fields have
    // no leading zeroes, which is what makes a version string round-trip
    // through a parser and back on both sides of the protocol.
    assert_eq!(
        format!("{}.{}.{}", numbers[0], numbers[1], numbers[2]),
        version
    );
}

#[test]
fn version_is_the_version_the_package_declares() {
    let version = navigisto_host::version();

    // Both this test and the library expand `CARGO_PKG_VERSION` from the same
    // package manifest, and the manifest inherits `0.6.0` from the root
    // workspace `Cargo.toml` (`version.workspace = true`).  So the assertion
    // below fails the moment the library stops reporting what it was built as,
    // and it fails without this file ever naming the number.
    assert_eq!(version, env!("CARGO_PKG_VERSION"));

    assert!(!version.is_empty(), "a version must not be empty");
    assert!(
        numbers_of(version).is_some(),
        "a workspace version must be numeric MAJOR.MINOR.PATCH, got {version:?}"
    );
}

#[test]
fn name_names_a_process() {
    let name = navigisto_host::NAME;

    assert_eq!(name, "navigisto-host");

    // It is a process name, and later a peer identity on a socket, so it is
    // checked as one token: printable ASCII, no whitespace to split a log line
    // on, and no separator that a path or a URL would have to escape.
    assert!(!name.is_empty(), "a name must not be empty");
    assert!(name.is_ascii(), "a process name stays ASCII, got {name:?}");
    assert!(
        !name.chars().any(char::is_whitespace),
        "a process name has no whitespace, got {name:?}"
    );
    assert!(
        !name.contains(['/', '\\']),
        "a process name has no path separator, got {name:?}"
    );
}

#[test]
fn the_binary_prints_the_name_and_version_of_the_library() {
    let output = Command::new(env!("CARGO_BIN_EXE_navigisto-host"))
        // The two IPC variables decide which mode the host runs in, so they are
        // cleared rather than inherited: a developer whose shell happens to be a
        // launcher's environment would otherwise make this test try to serve, and
        // a test whose meaning depends on someone else's environment is not a
        // test of anything.
        .env_remove(navigisto_ipc::transport::SOCKET_VARIABLE)
        .env_remove(navigisto_ipc::transport::TOKEN_VARIABLE)
        .output()
        .expect("cargo builds the binary before it runs its tests");

    assert!(
        output.status.success(),
        "the skeleton exits 0, got {:?} with stderr {:?}",
        output.status,
        String::from_utf8_lossy(&output.stderr)
    );

    // Compared against the library, not against a literal: this is the test
    // that fails if `main` grows its own copy of either string.
    let expected = format!("{} {}\n", navigisto_host::NAME, navigisto_host::version());
    assert_eq!(
        String::from_utf8(output.stdout).expect("stdout is UTF-8"),
        expected
    );
}
