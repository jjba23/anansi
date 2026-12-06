// Tests that the embedded schema and this crate's constants are one contract.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The drift gate: `protocol/schema.json` and the constants in `navigisto_ipc`
//! must say exactly the same thing.
//!
//! The schema is what both processes are built against and what the fixtures are
//! validated with; the constants are what the Rust side can name without
//! spelling a string in a call site.  Neither is authoritative if they disagree,
//! so each test here compares one derived from the schema with one declared in
//! the crate, in both directions: a method added to either side alone fails.

use serde_json::Value;

/// The names of an object's properties, sorted, so that two objects compare as
/// sets and the report of a failure does not depend on insertion order.
fn keys(object: &Value) -> Vec<String> {
    let mut names: Vec<String> = object
        .as_object()
        .unwrap_or_else(|| panic!("expected an object, got {object}"))
        .keys()
        .cloned()
        .collect();
    names.sort();
    names
}

/// The keys of a table in `$defs` (such as `$defs.methods`), minus its own
/// `description`: the table's prose is not an entry in the table.
fn table_names(table: &Value) -> Vec<String> {
    let mut names: Vec<String> = keys(table);
    names.retain(|name| name != "description");
    names
}

/// The `enum` of a name schema such as `$defs.methodName`, sorted.
fn enum_names(schema: &Value) -> Vec<String> {
    let mut names: Vec<String> = schema["enum"]
        .as_array()
        .unwrap_or_else(|| panic!("expected an enum, got {schema}"))
        .iter()
        .map(|name| name.as_str().expect("an enum entry is a string").to_owned())
        .collect();
    names.sort();
    names
}

/// A sorted `&[&str]` constant as the same shape the schema yields.
fn sorted(names: &[&str]) -> Vec<String> {
    let mut names: Vec<String> = names.iter().map(|name| (*name).to_owned()).collect();
    names.sort();
    names
}

/// Collect every JSON pointer at which an object closes itself to unknown
/// fields.
///
/// `additionalProperties: false` and `unevaluatedProperties: false` both mean
/// "reject a field I did not name", and both would break forward compatibility:
/// a newer peer would be unloadable here.  There is no legitimate use of either
/// in this protocol, so the walk exists to keep one from appearing.
fn closed_objects(value: &Value, path: &str, found: &mut Vec<String>) {
    match value {
        Value::Object(object) => {
            for closing in ["additionalProperties", "unevaluatedProperties"] {
                if object.get(closing).and_then(Value::as_bool) == Some(false) {
                    found.push(format!("{path}/{closing}"));
                }
            }
            for (key, child) in object {
                closed_objects(child, &format!("{path}/{key}"), found);
            }
        }
        Value::Array(items) => {
            for (index, child) in items.iter().enumerate() {
                closed_objects(child, &format!("{path}/{index}"), found);
            }
        }
        _ => {}
    }
}

#[test]
fn the_embedded_schema_is_a_2020_12_json_schema() {
    let schema = navigisto_ipc::schema();

    assert_eq!(
        schema["$schema"], "https://json-schema.org/draft/2020-12/schema",
        "the schema must declare draft 2020-12"
    );
    assert!(
        schema["$defs"].is_object(),
        "the schema must share its types through $defs"
    );
    assert!(
        schema["description"]
            .as_str()
            .is_some_and(|text| text.contains("newline-delimited") && text.contains("UTF-8")),
        "the schema's description must say what the wire is: UTF-8, newline-delimited JSON, one message per line"
    );

    // Every shared definition is documented, because a schema is read by whoever
    // has to implement the other side.
    for name in keys(&schema["$defs"]) {
        let description = schema["$defs"][&name]["description"].as_str();
        assert!(
            description.is_some_and(|text| !text.trim().is_empty()),
            "$defs.{name} has no description"
        );
    }

    // And it is a schema, not merely JSON that looks like one.
    jsonschema::meta::validate(&schema)
        .expect("the schema is not valid against its own metaschema");
}

#[test]
fn no_object_rejects_unknown_fields() {
    let schema = navigisto_ipc::schema();
    let mut found = Vec::new();
    closed_objects(&schema, "#", &mut found);
    assert!(
        found.is_empty(),
        "these subschemas reject fields they do not name, so a newer peer could not load them: {found:?}"
    );
}

#[test]
fn the_schema_compiles_into_a_validator() {
    // Validation of the fixtures would silently pass everything if a `$ref`
    // failed to resolve and the validator were built with the reference missing,
    // so the schema is compiled once here, on its own, where a broken reference
    // is the only thing that can fail.
    jsonschema::validator_for(&navigisto_ipc::schema())
        .expect("the embedded schema does not compile");
}

#[test]
fn the_protocol_version_agrees() {
    let schema = navigisto_ipc::schema();
    let declared = schema["$defs"]["protocolVersion"]["const"]
        .as_u64()
        .expect("$defs.protocolVersion.const must be the declared version as an integer");

    assert_eq!(
        declared,
        u64::from(navigisto_ipc::PROTOCOL_VERSION),
        "protocol/schema.json and navigisto_ipc::PROTOCOL_VERSION disagree"
    );
}

#[test]
fn the_method_names_agree() {
    let schema = navigisto_ipc::schema();
    let expected = sorted(navigisto_ipc::METHODS);

    assert_eq!(
        table_names(&schema["$defs"]["methods"]),
        expected,
        "the keys of $defs.methods are not navigisto_ipc::METHODS"
    );
    assert_eq!(
        enum_names(&schema["$defs"]["methodName"]),
        expected,
        "the enum of $defs.methodName is not navigisto_ipc::METHODS"
    );

    // Every method in the table has a params schema and a result schema, so that
    // a request naming it is checked by more than its name.
    for method in &expected {
        let entry = &schema["$defs"]["methods"][method];
        assert!(
            entry["params"].is_object(),
            "$defs.methods.{method} has no params schema"
        );
        assert!(
            entry["result"].is_object(),
            "$defs.methods.{method} has no result schema"
        );
    }

    // The request envelope must dispatch on every declared method, or a method
    // would be declared and never validated.
    let dispatch = schema["$defs"]["request"]["allOf"]
        .as_array()
        .expect("$defs.request.allOf must dispatch params on the method name");
    let mut dispatched: Vec<String> = dispatch
        .iter()
        .map(|branch| {
            branch["if"]["properties"]["method"]["const"]
                .as_str()
                .expect("each params dispatch branch names one method")
                .to_owned()
        })
        .collect();
    dispatched.sort();
    assert_eq!(
        dispatched, expected,
        "the params dispatch in $defs.request does not cover exactly the declared methods"
    );
}

#[test]
fn the_event_names_agree() {
    let schema = navigisto_ipc::schema();
    let expected = sorted(navigisto_ipc::EVENTS);

    assert_eq!(
        table_names(&schema["$defs"]["events"]),
        expected,
        "the keys of $defs.events are not navigisto_ipc::EVENTS"
    );
    assert_eq!(
        enum_names(&schema["$defs"]["eventName"]),
        expected,
        "the enum of $defs.eventName is not navigisto_ipc::EVENTS"
    );

    for event in &expected {
        let entry = &schema["$defs"]["events"][event];
        assert_eq!(
            entry["properties"]["event"]["const"], *event,
            "$defs.events.{event} does not pin its own name, so it could validate another event"
        );
        assert!(
            entry["coalescible"].is_boolean(),
            "$defs.events.{event} does not say whether it is coalescible"
        );
        let name = navigisto_ipc::EventName::from_name(event)
            .unwrap_or_else(|| panic!("{event} is in EVENTS but the codec does not know it"));
        assert_eq!(
            entry["direction"].as_str(),
            Some(name.direction().as_str()),
            "$defs.events.{event} disagrees with EventName::direction"
        );
        assert!(
            entry["description"]
                .as_str()
                .is_some_and(|text| text.to_lowercase().contains("coalescible")),
            "$defs.events.{event} does not tell a reader whether it is coalescible"
        );
        if event.starts_with("view.") {
            assert!(
                entry["properties"]["view"].is_object(),
                "$defs.events.{event} is not reported against a view"
            );
        }
    }

    // The event envelope dispatches on every declared event.
    let dispatch = schema["$defs"]["event"]["oneOf"]
        .as_array()
        .expect("$defs.event.oneOf must dispatch on the event name");
    let mut dispatched: Vec<String> = dispatch
        .iter()
        .map(|branch| {
            let reference = branch["$ref"]
                .as_str()
                .expect("each event dispatch branch references one event schema");
            reference
                .rsplit('/')
                .next()
                .expect("a JSON pointer has a last token")
                .to_owned()
        })
        .collect();
    dispatched.sort();
    assert_eq!(
        dispatched, expected,
        "the dispatch in $defs.event does not cover exactly the declared events"
    );
}

#[test]
fn the_error_kinds_agree() {
    let schema = navigisto_ipc::schema();
    assert_eq!(
        enum_names(&schema["$defs"]["errorKind"]),
        sorted(navigisto_ipc::ERROR_KINDS),
        "the enum of $defs.errorKind is not navigisto_ipc::ERROR_KINDS"
    );
}

#[test]
fn the_helpers_answer_for_the_declared_names() {
    for method in navigisto_ipc::METHODS {
        assert!(navigisto_ipc::is_method(method), "{method} is not known");
    }
    for event in navigisto_ipc::EVENTS {
        assert!(navigisto_ipc::is_event(event), "{event} is not known");
    }
    assert!(!navigisto_ipc::is_method("view.show"));
    assert!(!navigisto_ipc::is_event("view.zoom-changed"));
}
