// Tests that the codec accepts what the contract accepts and refuses the rest.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The codec gate: every envelope round-trips, and every refusal the protocol
//! promises actually refuses.
//!
//! Each test here is written so that it fails when the property it claims is
//! broken.  That is why a refusal is checked by *variant* rather than by "an
//! error happened": a decoder that rejected everything would pass the weak
//! version of these tests and be useless.

use serde_json::{Value, json};

use anansi_ipc::codec::candidate_id;
use anansi_ipc::{
    DecodeError, ErrorBody, ErrorKind, EventDirection, EventName, MAX_LINE_BYTES, Message, Method,
    PROTOCOL_VERSION, decode_line, encode,
};

/// Every rejection the codec can express, named so a test can say which one it
/// expects without spelling out the payload.
#[derive(Clone, Copy, Debug)]
enum Refusal {
    NotJson,
    Malformed,
}

/// The schema, compiled once, so that an encoded line can be checked against the
/// same contract the fixtures are checked against.
fn validator() -> jsonschema::Validator {
    jsonschema::validator_for(&anansi_ipc::schema()).expect("the embedded schema does not compile")
}

#[test]
fn every_envelope_round_trips_and_is_schema_valid() {
    let validator = validator();
    let cases = vec![
        Message::Hello {
            protocol: PROTOCOL_VERSION,
            name: "anansi-core".to_owned(),
            version: "0.2.1".to_owned(),
            token: "9f2a7c4e1b5d8a03f6e2c9b7d4a1e8f0b6c3d9e5f7a1b2c4d6e8f0a1b3c5d7e9".to_owned(),
        },
        Message::HelloAck {
            protocol: PROTOCOL_VERSION,
            engine: Some("mock".to_owned()),
        },
        Message::Request {
            id: 41,
            method: Method::ViewCreate,
            params: json!({"buffer": "b7", "engine": "chromium"}),
        },
        Message::Request {
            id: 46,
            method: Method::PromptRank,
            params: json!({
                "query": "code",
                "limit": 2,
                "rows": [
                    {"id": "bookmark-1", "title": "Codeberg", "detail": "a forge"},
                    {"id": "history-1", "title": "Codeberg Docs"}
                ]
            }),
        },
        Message::Request {
            id: 47,
            method: Method::Quit,
            params: json!({}),
        },
        Message::Response {
            id: 41,
            result: Ok(json!({"view": "v7"})),
        },
        // A success with nothing to say: `value` is null, not absent.
        Message::Response {
            id: 42,
            result: Ok(Value::Null),
        },
        // An error with no reason, and one with, because the reason is optional
        // and both shapes are legitimate.
        Message::Response {
            id: 43,
            result: Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                "the engine cannot do that",
            )),
        },
        Message::Response {
            id: 44,
            result: Err(
                ErrorBody::new(ErrorKind::Malformed, "the line is not a message")
                    .with_reason("at byte 12: expected a comma"),
            ),
        },
        Message::Event {
            name: EventName::ViewLoadChanged,
            payload: json!({"view": "v7", "state": "finished", "url": "https://example.org/"}),
        },
        Message::Event {
            name: EventName::ViewUrlChanged,
            payload: json!({"view": "v7", "url": "https://example.org/x"}),
        },
        // A field with a newline inside it: the line must stay one line, and the
        // value must survive the round trip unchanged.
        Message::Event {
            name: EventName::ViewTitleChanged,
            payload: json!({"view": "v7", "title": "two\nlines\r\tand a tab"}),
        },
    ];

    for message in cases {
        let line = encode(&message);
        assert!(
            !line.contains('\n') && !line.contains('\r'),
            "an encoded message carries a line break, so the framing is broken: {line}"
        );
        assert_eq!(
            decode_line(&line).expect("an encoded message must decode"),
            message,
            "the round trip changed the message: {line}"
        );
        validator
            .validate(&json_from(&line))
            .unwrap_or_else(|error| {
                panic!("the schema rejects a line this codec produced: {error}\n  {line}")
            });
    }
}

/// A line as a JSON value, for the schema validator.
fn json_from(line: &str) -> Value {
    serde_json::from_str(line).expect("an encoded line is JSON")
}

#[test]
fn the_envelope_keys_are_written_in_schema_order() {
    // A transcript that reads in the schema's order is one a reader can compare
    // with the schema, so the order is asserted rather than left to serde.
    assert_eq!(
        encode(&Message::HelloAck {
            protocol: 1,
            engine: None
        }),
        r#"{"hello-ack":{"protocol":1}}"#
    );
    assert_eq!(
        encode(&Message::HelloAck {
            protocol: 1,
            engine: Some("mock".to_owned())
        }),
        r#"{"hello-ack":{"protocol":1,"engine":"mock"}}"#
    );
    assert_eq!(
        encode(&Message::Request {
            id: 41,
            method: Method::ViewCreate,
            params: json!({"buffer": "b7", "engine": "chromium"}),
        }),
        r#"{"id":41,"method":"view.create","params":{"buffer":"b7","engine":"chromium"}}"#
    );
    assert_eq!(
        encode(&Message::Response {
            id: 48,
            result: Err(
                ErrorBody::new(ErrorKind::UnknownMethod, "no such method").with_reason("view.show")
            ),
        }),
        r#"{"id":48,"ok":false,"error":{"kind":"unknown-method","message":"no such method","reason":"view.show"}}"#
    );
    assert_eq!(
        encode(&Message::Response {
            id: 42,
            result: Ok(Value::Null),
        }),
        r#"{"id":42,"ok":true,"value":null}"#
    );
}

#[test]
fn the_codec_names_are_the_crates_constants() {
    let mut methods: Vec<&str> = Method::ALL.iter().map(|method| method.as_str()).collect();
    let mut events: Vec<&str> = EventName::ALL.iter().map(|event| event.as_str()).collect();
    let mut kinds: Vec<&str> = ErrorKind::ALL.iter().map(|kind| kind.as_str()).collect();
    methods.sort_unstable();
    events.sort_unstable();
    kinds.sort_unstable();

    let mut expected_methods = anansi_ipc::METHODS.to_vec();
    let mut expected_events = anansi_ipc::EVENTS.to_vec();
    let mut expected_kinds = anansi_ipc::ERROR_KINDS.to_vec();
    expected_methods.sort_unstable();
    expected_events.sort_unstable();
    expected_kinds.sort_unstable();

    assert_eq!(methods, expected_methods, "Method and METHODS disagree");
    assert_eq!(events, expected_events, "EventName and EVENTS disagree");
    assert_eq!(kinds, expected_kinds, "ErrorKind and ERROR_KINDS disagree");

    for method in Method::ALL {
        assert_eq!(Method::from_name(method.as_str()), Some(method));
    }
    for event in EventName::ALL {
        assert_eq!(EventName::from_name(event.as_str()), Some(event));
    }
    for kind in ErrorKind::ALL {
        assert_eq!(ErrorKind::from_name(kind.as_str()), Some(kind));
    }
    for direction in [EventDirection::HostToCore, EventDirection::CoreToHost] {
        assert_eq!(
            EventDirection::from_name(direction.as_str()),
            Some(direction)
        );
    }
    // The direction split is the contract M1-01 turns on: the engine reports and a
    // routed key travel one way, the layout, focus and keymap the other.
    assert_eq!(
        EventName::in_direction(EventDirection::HostToCore).collect::<Vec<_>>(),
        vec![
            EventName::ViewLoadChanged,
            EventName::ViewTitleChanged,
            EventName::ViewUrlChanged,
            EventName::ViewCrashed,
            EventName::ViewFindChanged,
            EventName::Command,
            EventName::PromptInput,
            EventName::ViewNewTabRequest,
            EventName::ViewPermissionRequest,
            EventName::ViewContextMenu,
            EventName::TabClick,
            EventName::JobProgress,
            EventName::JobFinished,
            EventName::DownloadProgress,
            EventName::DownloadFinished
        ]
    );
    assert_eq!(
        EventName::in_direction(EventDirection::CoreToHost).collect::<Vec<_>>(),
        vec![
            EventName::ViewShow,
            EventName::ViewFocus,
            EventName::KeymapChanged,
            EventName::FacesChanged,
            EventName::ChromeLayout,
            EventName::ChromeModeLine,
            EventName::ChromeRows,
            EventName::ViewPermissionDecision,
            EventName::ViewHide,
            EventName::ViewSuspend,
            EventName::ViewResume,
            EventName::TabStrip,
            EventName::Prompt,
            EventName::PromptClose,
            EventName::TreeAppend
        ]
    );
    assert_eq!(Method::from_name("view.show"), None);
    assert_eq!(EventName::from_name("view.zoom-changed"), None);
    assert_eq!(EventDirection::from_name("sideways"), None);
    assert_eq!(ErrorKind::from_name("engine-exploded"), None);
}

#[test]
fn an_unknown_field_is_ignored_and_the_params_survive() {
    // README.org, Section 5.3: an unknown field is ignored so a newer peer stays
    // loadable, and it is *not* a reason to lose the rest of the message.
    let line = r#"{"id":44,"method":"view.command","params":{"view":"v7","x-unknown-field":"a newer core sent this"},"x-unknown-field":"and this"}"#;
    let message = decode_line(line).expect("an unknown field must be ignored");
    match message {
        Message::Request { id, method, params } => {
            assert_eq!(id, 44);
            assert_eq!(method, Method::ViewCommand);
            assert_eq!(params["view"], json!("v7"));
            assert_eq!(params["x-unknown-field"], json!("a newer core sent this"));
        }
        other => panic!("expected a request, got a {}", other.envelope()),
    }
}

#[test]
fn an_unknown_method_is_named_not_guessed() {
    let error = decode_line(r#"{"id":47,"method":"view.show","params":{"view":"v7"}}"#)
        .expect_err("an unknown method must be refused");
    assert_eq!(
        error,
        DecodeError::UnknownMethod {
            name: "view.show".to_owned()
        },
        "an unknown method must be reported by name"
    );
    assert_eq!(error.kind(), ErrorKind::UnknownMethod);
}

#[test]
fn malformed_lines_are_refused() {
    // One line per rule.  `Refusal::Malformed` is asserted by variant, so a
    // decoder that started accepting any of these fails here.
    let cases: &[(&str, Refusal, &str)] = &[
        (
            "{\"id\":41,\"method\":\"view.create\",\"params\":",
            Refusal::NotJson,
            "a truncated line",
        ),
        (
            "not json at all",
            Refusal::NotJson,
            "a line that is not JSON",
        ),
        (
            r#"{"method":"view.create","params":{}}"#,
            Refusal::Malformed,
            "a request with no id",
        ),
        (
            r#"{"id":0,"method":"view.create","params":{}}"#,
            Refusal::Malformed,
            "a zero id",
        ),
        (
            r#"{"id":"41","method":"view.create","params":{}}"#,
            Refusal::Malformed,
            "a string id",
        ),
        (
            r#"{"id":41,"method":"view.create"}"#,
            Refusal::Malformed,
            "a request with no params",
        ),
        (
            r#"{"id":41,"method":"view.create","params":[]}"#,
            Refusal::Malformed,
            "params that are not an object",
        ),
        (
            r#"{"id":41,"ok":true}"#,
            Refusal::Malformed,
            "a success with no value",
        ),
        (
            r#"{"id":41,"ok":true,"value":7}"#,
            Refusal::Malformed,
            "a scalar value",
        ),
        (
            r#"{"id":41,"ok":"yes","value":{}}"#,
            Refusal::Malformed,
            "an ok that is neither true nor false",
        ),
        (
            r#"{"id":41,"ok":true,"value":{},"event":"view.title-changed","title":"t"}"#,
            Refusal::Malformed,
            "two envelopes in one line",
        ),
        (
            r#"{"id":41,"method":"quit","params":{},"event":"view.title-changed","title":"t"}"#,
            Refusal::Malformed,
            "a request and an event",
        ),
        (
            r#"{"id":42,"ok":false,"error":{"kind":"engine-exploded","message":"it died"}}"#,
            Refusal::Malformed,
            "an unknown error kind",
        ),
        (
            r#"{"id":42,"ok":false,"error":{"kind":"malformed"}}"#,
            Refusal::Malformed,
            "an error with no message",
        ),
        (
            r#"{"id":42,"ok":false,"error":{"kind":"malformed","message":""}}"#,
            Refusal::Malformed,
            "an empty message",
        ),
        (
            r#"{"id":42,"ok":false}"#,
            Refusal::Malformed,
            "a failed answer with no error body",
        ),
        (
            r#"{"event":"view.zoom-changed","view":"v7","zoom":1.25}"#,
            Refusal::Malformed,
            "an unknown event name",
        ),
        (
            r#"{"event":42,"view":"v7"}"#,
            Refusal::Malformed,
            "an event whose name is not a string",
        ),
        (
            r#"{"hello":{"protocol":1,"name":"anansi-core","version":"0.2.1"}}"#,
            Refusal::Malformed,
            "a hello with no token",
        ),
        (
            r#"{"hello":{"protocol":1,"name":"anansi-core","version":"0.2.1","token":"short"}}"#,
            Refusal::Malformed,
            "a token that is not 64 lowercase hex characters",
        ),
        (
            r#"{"hello-ack":{}}"#,
            Refusal::Malformed,
            "a hello-ack with no protocol",
        ),
        (
            r#"[]"#,
            Refusal::Malformed,
            "a line that is not a JSON object",
        ),
        (r#"42"#, Refusal::Malformed, "a JSON scalar"),
        (
            r#"{"x-unknown-field":"only an unknown field"}"#,
            Refusal::Malformed,
            "a line with no envelope at all",
        ),
    ];

    for (line, expected, what) in cases {
        let error = match decode_line(line) {
            Ok(message) => panic!("{what} was accepted as a {}: {line}", message.envelope()),
            Err(error) => error,
        };
        match expected {
            Refusal::NotJson => assert!(
                matches!(error, DecodeError::NotJson { .. }),
                "{what} should be NotJson, got {error:?}"
            ),
            Refusal::Malformed => assert!(
                matches!(error, DecodeError::Malformed { .. }),
                "{what} should be Malformed, got {error:?}"
            ),
        }
        // Whatever the variant, a malformed line is never accepted and never
        // reported as a success.
        assert!(
            matches!(
                error.kind(),
                ErrorKind::Malformed | ErrorKind::UnknownMethod
            ),
            "{what} was reported as {kind}",
            kind = error.kind()
        );
    }
}

#[test]
fn a_line_over_the_bound_is_too_large_and_the_bound_itself_is_not() {
    let oversize = "x".repeat(MAX_LINE_BYTES + 1);
    assert_eq!(
        decode_line(&oversize).expect_err("an oversize line must be refused"),
        DecodeError::TooLarge {
            len: MAX_LINE_BYTES + 1
        }
    );

    // The bound is inclusive: a legitimate message padded with JSON whitespace to
    // exactly the bound still decodes, so the constant is a limit and not an
    // off-by-one.
    let message = r#"{"id":1,"method":"quit","params":{}}"#;
    let mut padded = String::from(message);
    padded.push_str(&" ".repeat(MAX_LINE_BYTES - message.len()));
    assert_eq!(padded.len(), MAX_LINE_BYTES);
    assert_eq!(
        decode_line(&padded).expect("a line at the bound must decode"),
        Message::Request {
            id: 1,
            method: Method::Quit,
            params: json!({}),
        }
    );
}

#[test]
fn a_handshake_for_another_protocol_is_unsupported() {
    let hello = r#"{"hello":{"protocol":2,"name":"anansi-core","version":"0.2.1","token":"9f2a7c4e1b5d8a03f6e2c9b7d4a1e8f0b6c3d9e5f7a1b2c4d6e8f0a1b3c5d7e9"}}"#;
    assert_eq!(
        decode_line(hello).expect_err("protocol 2 must be refused"),
        DecodeError::UnsupportedVersion {
            got: 2,
            expected: PROTOCOL_VERSION
        }
    );

    let ack = r#"{"hello-ack":{"protocol":2}}"#;
    assert_eq!(
        decode_line(ack).expect_err("an ack for protocol 2 must be refused"),
        DecodeError::UnsupportedVersion {
            got: 2,
            expected: PROTOCOL_VERSION
        }
    );
}

#[test]
fn a_broken_line_can_still_name_the_request_it_answers() {
    // The receiver's last resort: a line it cannot read may still say which
    // request it belongs to, which is the difference between answering
    // `malformed` and leaving the peer to time out.
    assert_eq!(candidate_id(r#"{"id":48,"ok":"yes","value":{}}"#), Some(48));
    assert_eq!(
        candidate_id(r#"{"id":47,"method":"view.show","params":{}}"#),
        Some(47)
    );
    assert_eq!(
        candidate_id(r#"{"id":0,"method":"view.show","params":{}}"#),
        None
    );
    assert_eq!(
        candidate_id(r#"{"method":"view.create","params":{}}"#),
        None
    );
    assert_eq!(candidate_id("not json"), None);
}

#[test]
fn the_decoders_reading_of_every_valid_fixture_line_matches_the_schema() {
    // The fixtures are the corpus both processes are built against, so the codec
    // must read every valid line: a decoder stricter than the schema would reject
    // a message the contract calls legitimate, and the schema test alone would not
    // notice.
    let directory =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../protocol/fixtures");
    let mut files: Vec<std::path::PathBuf> = std::fs::read_dir(&directory)
        .expect("the fixture directory is part of the tree")
        .map(|entry| entry.expect("a fixture directory entry").path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with("valid-") && name.ends_with(".jsonl"))
        })
        .collect();
    files.sort();
    assert!(!files.is_empty(), "no valid-*.jsonl corpus was found");

    let mut lines = 0;
    for file in &files {
        let text = std::fs::read_to_string(file)
            .unwrap_or_else(|error| panic!("cannot read {}: {error}", file.display()));
        for (index, line) in text.lines().enumerate() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            decode_line(line).unwrap_or_else(|error| {
                panic!(
                    "{}:{}: the codec rejects a line the schema accepts: {error}",
                    file.display(),
                    index + 1
                )
            });
            lines += 1;
        }
    }
    assert!(lines > 0, "the valid corpus is empty");
}
