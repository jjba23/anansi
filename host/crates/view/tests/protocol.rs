// anansi-view -- the contract's names are the protocol's names.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The event names and load states this crate declares are the ones
//! `protocol/schema.json` declares (README.org, Section 5.3).
//!
//! It matters because the host's only job with a [`ViewEvent`] is to put it in a `view.*`
//! message: a name that drifted by one character would be an unknown event name to the
//! core, which the protocol answers with an error rather than skipping.  The schema is the
//! truth and this crate is a mirror of four of its entries, so the mirror is checked --
//! through `anansi_ipc`, which embeds the schema and already mirrors its method and
//! event tables, so there is still one schema and two checks rather than two schemas.
//!
//! The dependency is a dev-dependency on purpose: a view backend must not carry the IPC
//! crate's runtime to know what it calls an event, and these names are strings on the wire
//! either way.

use anansi_view::{EVENT_NAMES, LoadState, TabDisposition, ViewEvent, ViewId};

/// Every event this crate can produce, one of each, which is what makes the loop below a
/// check of every name rather than of the ones a test remembered.
fn events() -> Vec<ViewEvent> {
    let view = ViewId::new(1);
    vec![
        ViewEvent::UrlChanged {
            view,
            url: "https://example.org/".to_owned(),
        },
        ViewEvent::TitleChanged {
            view,
            title: "Example Domain".to_owned(),
        },
        ViewEvent::LoadChanged {
            view,
            state: LoadState::Failed,
            url: "https://example.org/".to_owned(),
            error: Some("the engine's own reason".to_owned()),
        },
        ViewEvent::Crashed {
            view,
            reason: Some("the renderer process crashed".to_owned()),
        },
        ViewEvent::NewTabRequest {
            view,
            url: "https://example.org/child".to_owned(),
            disposition: TabDisposition::Foreground,
        },
        ViewEvent::PermissionRequest {
            view,
            origin: "https://example.org".to_owned(),
            kind: "notifications".to_owned(),
        },
    ]
}

/// The strings in one of the schema's `enum` lists.
fn schema_enum(pointer: &str) -> Vec<String> {
    let schema = anansi_ipc::schema();
    let mut value = &schema;
    for step in pointer.split('.') {
        value = &value[step];
    }
    value
        .as_array()
        .unwrap_or_else(|| panic!("{pointer} is not an enum in protocol/schema.json"))
        .iter()
        .map(|entry| entry.as_str().expect("an enum of strings").to_owned())
        .collect()
}

#[test]
fn the_event_name_constants_are_the_protocols_host_to_core_events() {
    // The protocol also carries core-to-host events (view.show, view.focus,
    // keymap.changed), a host-to-core `command` that is a routed key rather than
    // an engine report, and `view.context-menu`, which the host's input produces
    // rather than an engine.  This crate produces the engine's `view.*` reports,
    // so its mirror is that half of the host-to-core table, not all of it.
    let host_to_core: Vec<&str> =
        anansi_ipc::EventName::in_direction(anansi_ipc::EventDirection::HostToCore)
            .map(anansi_ipc::EventName::as_str)
            .filter(|name| name.starts_with("view.") && *name != "view.context-menu")
            .collect();
    assert_eq!(
        EVENT_NAMES.as_slice(),
        host_to_core.as_slice(),
        "the names this crate produces must be the protocol's host-to-core events"
    );
}

#[test]
fn every_event_this_crate_can_produce_is_an_event_the_schema_names() {
    let allowed = schema_enum("$defs.eventName.enum");
    for event in events() {
        assert!(
            allowed.iter().any(|name| name == event.name()),
            "{} is not an event in protocol/schema.json (which has {allowed:?})",
            event.name()
        );
        assert!(
            EVENT_NAMES.contains(&event.name()),
            "{} must be one of the declared EVENT_NAMES",
            event.name()
        );
    }
}

#[test]
fn every_load_state_is_a_state_the_schema_names() {
    let allowed = schema_enum("$defs.loadState.enum");
    for state in LoadState::ALL {
        assert!(
            allowed.iter().any(|name| name == state.name()),
            "{} is not a load state in protocol/schema.json (which has {allowed:?})",
            state.name()
        );
    }
}

#[test]
fn a_view_event_names_the_view_it_is_about() {
    let view = ViewId::new(1);
    for event in events() {
        assert_eq!(event.view(), view, "{} lost its view", event.name());
        assert!(
            event.name().starts_with("view."),
            "a view event's name is in the view.* namespace"
        );
    }
}
