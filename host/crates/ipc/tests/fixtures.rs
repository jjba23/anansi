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
    jsonschema::validator_for(&anansi_ipc::schema()).expect("the embedded schema does not compile")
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
        !anansi_ipc::SCHEMA_JSON.contains(UNKNOWN_FIELD),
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

/// What a line of the invalid corpus must be rejected *for*.
///
/// The point of naming the reason is that "rejected" is not enough: a line that
/// started failing for a different reason -- a decoder that stopped parsing JSON
/// at all, say -- would still fail the schema test while proving nothing about the
/// rule it is in the corpus for.  A `Named` reason is checked for the offending
/// name, so the fixture cannot drift to a different rejection silently.
#[derive(Clone, Copy, Debug)]
enum Reason {
    /// The line is not JSON, and the decoder says so.
    NotJson,
    /// The line is JSON but not a message, and the decoder's sentence mentions
    /// what was wrong.
    Malformed(&'static str),
    /// The line names a method this version does not know.
    UnknownMethod(&'static str),
}

#[test]
fn the_m2_invalid_corpus_keeps_its_documented_reasons() {
    let file = fixtures_dir().join("invalid-m2.jsonl");
    let lines = fixture_lines(&file);
    assert_eq!(
        lines.len(),
        9,
        "{} must keep the prompt-selection, zero-limit, non-string-title, key-spelling, \
         find-without-query, negative-find-count, find-without-final, anchorless-menu \
         and ordinary-prompt-with-anchor rejections",
        file.display()
    );

    let prompt: Value = serde_json::from_str(&lines[0].1).expect("the prompt line is JSON");
    assert_eq!(
        prompt["selected"], -1,
        "the first M2 rejection is still a negative prompt selection"
    );

    let zero_limit: Value = serde_json::from_str(&lines[1].1).expect("the zero-limit line is JSON");
    assert_eq!(zero_limit["method"], "prompt.rank");
    assert_eq!(
        zero_limit["params"]["limit"], 0,
        "the second M2 rejection is still a zero prompt.rank limit"
    );

    let bad_title: Value = serde_json::from_str(&lines[2].1).expect("the bad-title line is JSON");
    assert_eq!(bad_title["method"], "prompt.rank");
    assert!(
        !bad_title["params"]["rows"][0]["title"].is_string(),
        "the third M2 rejection is still a row title that is not text"
    );

    let bad_key: Value = serde_json::from_str(&lines[3].1).expect("the bad-key line is JSON");
    assert_eq!(bad_key["event"], "prompt.input");
    assert_eq!(bad_key["kind"], "key");
    assert_eq!(
        bad_key["value"], "Backspace",
        "the fourth M2 rejection is still a key spelling the core does not define"
    );

    let no_query: Value =
        serde_json::from_str(&lines[4].1).expect("the find-without-query line is JSON");
    assert_eq!(no_query["method"], "view.command");
    assert_eq!(no_query["params"]["command"], "find");
    assert!(
        no_query["params"]["arguments"]["query"].is_null(),
        "the fifth M2 rejection is still a find whose arguments name no query"
    );

    let negative_count: Value =
        serde_json::from_str(&lines[5].1).expect("the negative-count line is JSON");
    assert_eq!(negative_count["event"], "view.find-changed");
    assert_eq!(
        negative_count["matches"], -1,
        "the sixth M2 rejection is still a negative match count"
    );

    let no_final: Value =
        serde_json::from_str(&lines[6].1).expect("the find-without-final line is JSON");
    assert_eq!(no_final["event"], "view.find-changed");
    assert!(
        no_final["final"].is_null(),
        "the seventh M2 rejection is still a find report with no final flag"
    );

    let anchorless_menu: Value =
        serde_json::from_str(&lines[7].1).expect("the anchorless-menu line is JSON");
    assert_eq!(anchorless_menu["style"], "menu");
    assert!(
        anchorless_menu["anchor"].is_null(),
        "the eighth M2 rejection is still a menu prompt without an anchor"
    );

    let ordinary_anchor: Value =
        serde_json::from_str(&lines[8].1).expect("the ordinary-prompt-with-anchor line is JSON");
    assert_eq!(ordinary_anchor["event"], "prompt");
    assert!(ordinary_anchor["style"].is_null());
    assert_eq!(
        ordinary_anchor["anchor"]["x"], 1,
        "the ninth M2 rejection is still an ordinary prompt that carries an anchor"
    );
}

#[test]
fn the_m4_invalid_corpus_keeps_its_documented_reasons() {
    let file = fixtures_dir().join("invalid-m4.jsonl");
    let lines = fixture_lines(&file);
    assert_eq!(
        lines.len(),
        16,
        "{} must keep the sixteen M4 rejections: an unknown tree, a short node tuple, a \
         parent that is text, tags that are not a list, nodes that are not an array, a \
         subtree with no id, a depth past the index's guard, a zero search limit, a \
         query that is not text, a rebuild with no path, a sibling id that is text, a \
         download status outside $defs.downloadStatus, a progress report with no byte \
         count, a negative byte count, a cancel that names no download, and a root's \
         parent written as the boolean false instead of null",
        file.display()
    );

    let unknown_tree: Value =
        serde_json::from_str(&lines[0].1).expect("the unknown-tree line is JSON");
    assert_eq!(unknown_tree["event"], "tree.append");
    assert_eq!(
        unknown_tree["tree"], "download",
        "the first M4 rejection is still a tree outside $defs.tree"
    );

    let short_tuple: Value =
        serde_json::from_str(&lines[1].1).expect("the short-tuple line is JSON");
    assert_eq!(
        short_tuple["nodes"][0].as_array().map(Vec::len),
        Some(7),
        "the second M4 rejection is still a visit tuple with no visits column"
    );

    let text_tags: Value = serde_json::from_str(&lines[3].1).expect("the text-tags line is JSON");
    assert!(
        text_tags["nodes"][0][4].is_string(),
        "the fourth M4 rejection is still a tag list written as one string"
    );

    let nodes_object: Value =
        serde_json::from_str(&lines[4].1).expect("the nodes-object line is JSON");
    assert!(
        nodes_object["nodes"].is_object(),
        "the fifth M4 rejection is still a nodes field that is not an array"
    );

    let deep: Value = serde_json::from_str(&lines[6].1).expect("the deep line is JSON");
    assert_eq!(deep["method"], "tree.subtree");
    assert_eq!(
        deep["params"]["depth"], 100_000,
        "the seventh M4 rejection is still a depth past the index's own guard"
    );

    let zero_limit: Value = serde_json::from_str(&lines[7].1).expect("the zero-limit line is JSON");
    assert_eq!(zero_limit["method"], "tree.search");
    assert_eq!(
        zero_limit["params"]["limit"], 0,
        "the eighth M4 rejection is still a zero search limit"
    );

    let no_path: Value = serde_json::from_str(&lines[9].1).expect("the no-path line is JSON");
    assert_eq!(no_path["method"], "tree.rebuild");
    assert!(
        no_path["params"]["path"].is_null(),
        "the tenth M4 rejection is still a rebuild that names no file"
    );
}

#[test]
fn every_invalid_line_is_rejected_for_its_documented_reason() {
    // The list is in file order and is deliberately explicit: `protocol/fixtures/
    // README.org` documents one rejection per line, so the two are read side by
    // side, and a line added to the file without a reason here fails the length
    // check instead of being skipped.
    let expected = [
        ("the truncated request", Reason::NotJson),
        ("the request with no id", Reason::Malformed("id")),
        ("the unknown method", Reason::UnknownMethod("view.show")),
        (
            "the unknown error kind",
            Reason::Malformed("engine-exploded"),
        ),
        (
            "the unknown event name",
            Reason::Malformed("view.zoom-changed"),
        ),
        (
            "the answer whose ok is neither true nor false",
            Reason::Malformed("ok"),
        ),
    ];

    let file = fixtures_dir().join("invalid-m0.jsonl");
    let lines = fixture_lines(&file);
    assert_eq!(
        lines.len(),
        expected.len(),
        "{} and its documented reasons disagree: {} lines, {} reasons",
        file.display(),
        lines.len(),
        expected.len()
    );

    for ((line_number, line), (what, reason)) in lines.iter().zip(expected) {
        let error = match anansi_ipc::decode_line(line) {
            Ok(message) => panic!(
                "{}:{line_number}: {what} was accepted as a {}: {line}",
                file.display(),
                message.envelope()
            ),
            Err(error) => error,
        };
        let sentence = error.to_string();
        match reason {
            Reason::NotJson => assert!(
                matches!(error, anansi_ipc::DecodeError::NotJson { .. }),
                "{}:{line_number}: {what} should be rejected as not JSON, got {sentence}",
                file.display()
            ),
            Reason::Malformed(needle) => {
                assert!(
                    matches!(error, anansi_ipc::DecodeError::Malformed { .. }),
                    "{}:{line_number}: {what} should be rejected as malformed, got {sentence}",
                    file.display()
                );
                assert!(
                    sentence.contains(needle),
                    "{}:{line_number}: {what} was rejected for a different reason than the one the corpus documents ({needle}): {sentence}",
                    file.display()
                );
            }
            Reason::UnknownMethod(name) => {
                assert_eq!(
                    error,
                    anansi_ipc::DecodeError::UnknownMethod {
                        name: name.to_owned()
                    },
                    "{}:{line_number}: {what} should be refused by name",
                    file.display()
                );
            }
        }
    }
}
