// Tests that the contract's conformance corpus still means what it says.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The fixture gate: every line of `protocol/fixtures/valid-*.jsonl` must
//! validate, and every line of `protocol/fixtures/invalid-*.jsonl` must not.
//!
//! The two halves fail in opposite directions on purpose.  A change that makes
//! the schema stricter breaks the valid corpus, which is how a legitimate
//! message is kept loadable; a change that makes it looser breaks the invalid
//! corpus, which is how a rejection that quietly stopped rejecting is caught
//! instead of being skipped.

use std::fs;
use std::path::{Path, PathBuf};

use serde_json::Value;

/// The field name the valid corpus uses to carry something the schema does not
/// name.  It is a placeholder on purpose: a field a newer peer could send.
const UNKNOWN_FIELD: &str = "x-unknown-field";

/// `protocol/fixtures`, found from this crate's directory rather than from the
/// current working directory, because a test must not depend on where it was
/// started from.
fn fixtures_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../protocol/fixtures")
}

/// The fixture files whose names start with `prefix`, sorted, so that a failure
/// is reported the same way twice.
fn fixture_files(prefix: &str) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(fixtures_dir())
        .unwrap_or_else(|error| {
            panic!(
                "cannot read the fixture directory {}: {error}",
                fixtures_dir().display()
            )
        })
        .map(|entry| entry.expect("a fixture directory entry").path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with(prefix) && name.ends_with(".jsonl"))
        })
        .collect();
    files.sort();
    files
}

/// The non-empty lines of a fixture file, with their 1-based line numbers.
fn fixture_lines(path: &Path) -> Vec<(usize, String)> {
    let text = fs::read_to_string(path)
        .unwrap_or_else(|error| panic!("cannot read {}: {error}", path.display()));
    text.lines()
        .enumerate()
        .map(|(index, line)| (index + 1, line.trim().to_owned()))
        .filter(|(_, line)| !line.is_empty())
        .collect()
}

/// The schema, compiled once per test that needs it.
fn validator() -> jsonschema::Validator {
    jsonschema::validator_for(&navigisto_ipc::schema())
        .expect("the embedded schema does not compile")
}

#[test]
fn the_valid_corpus_validates() {
    let files = fixture_files("valid-");
    assert!(
        !files.is_empty(),
        "no valid-*.jsonl fixture found in {}",
        fixtures_dir().display()
    );

    let validator = validator();
    let mut lines = 0;
    for file in &files {
        for (line_number, line) in fixture_lines(file) {
            let message: Value = serde_json::from_str(&line).unwrap_or_else(|error| {
                panic!(
                    "{}:{line_number}: a line of the valid corpus is not JSON: {error}",
                    file.display()
                )
            });
            validator.validate(&message).unwrap_or_else(|error| {
                panic!(
                    "{}:{line_number}: the schema rejects a message the corpus calls valid: {error}\n  {line}",
                    file.display()
                )
            });
            lines += 1;
        }
    }
    assert!(lines > 0, "the valid corpus is empty");
}

#[test]
fn the_invalid_corpus_is_rejected() {
    let files = fixture_files("invalid-");
    assert!(
        !files.is_empty(),
        "no invalid-*.jsonl fixture found in {}",
        fixtures_dir().display()
    );

    let validator = validator();
    let mut lines = 0;
    for file in &files {
        for (line_number, line) in fixture_lines(file) {
            // A line that is not JSON is rejected by the decoder before the
            // schema is ever reached; a line that is JSON must fail the schema.
            // Anything that does neither has silently become acceptable, which is
            // exactly what this test exists to refuse.
            if let Ok(message) = serde_json::from_str::<Value>(&line) {
                assert!(
                    !validator.is_valid(&message),
                    "{}:{line_number}: a line of the invalid corpus validates, so the contract has quietly widened: {line}",
                    file.display()
                );
            }
            lines += 1;
        }
    }
    assert!(lines > 0, "the invalid corpus is empty");
}

#[test]
fn the_invalid_corpus_covers_every_rejection_kind() {
    // One line per kind of rejection the protocol promises, named here so that a
    // kind losing its fixture is noticed even though the line count would not
    // change.
    let file = fixtures_dir().join("invalid-m0.jsonl");
    let lines = fixture_lines(&file);
    assert_eq!(
        lines.len(),
        6,
        "invalid-m0.jsonl should carry exactly one line per rejection kind: not JSON, no id, \
         an unknown method, an unknown error kind, an unknown event name, and an ok that is \
         neither true nor false"
    );
    let joined = lines
        .iter()
        .map(|(_, line)| line.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    for needle in [
        "view.show",
        "engine-exploded",
        "view.zoom-changed",
        "\"ok\":\"yes\"",
    ] {
        assert!(
            joined.contains(needle),
            "invalid-m0.jsonl no longer rejects anything containing {needle}"
        );
    }
}

#[test]
fn unknown_fields_are_ignored() {
    // The corpus proves that a peer sending a field this schema does not name is
    // still loadable.  The proof only holds while the schema does not name it.
    assert!(
        !navigisto_ipc::SCHEMA_JSON.contains(UNKNOWN_FIELD),
        "the schema now names {UNKNOWN_FIELD}, so the corpus no longer proves that an unknown field is ignored"
    );

    let validator = validator();
    let mut carrying = 0;
    for file in fixture_files("valid-") {
        for (line_number, line) in fixture_lines(&file) {
            if !line.contains(UNKNOWN_FIELD) {
                continue;
            }
            carrying += 1;
            let message: Value = serde_json::from_str(&line).unwrap_or_else(|error| {
                panic!("{}:{line_number}: not JSON: {error}", file.display())
            });
            validator.validate(&message).unwrap_or_else(|error| {
                panic!(
                    "{}:{line_number}: an unknown field was not ignored: {error}\n  {line}",
                    file.display()
                )
            });
        }
    }
    assert!(
        carrying >= 1,
        "no valid fixture carries {UNKNOWN_FIELD}, so forward compatibility is unproven"
    );
}
