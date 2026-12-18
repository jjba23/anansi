// anansi-view-texture -- the composited backend's capability profile.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The composited capability profile, pinned (README.md, the testing and CI chapter: *"every adapter has a
//! capability-profile test"*, and the display backends for the set itself).
//!
//! The harness in `view-native/tests/harness.rs` asserts how the two backends differ; this
//! file asserts what *this* backend says on its own.  It is the file that would fail first
//! if someone made the composited path claim an accessibility tree it cannot export.

use anansi_view::{Capability, RecordingSurface, ViewBackend};
use anansi_view_texture::{TextureBackend, capabilities, capability};

/// What a composited view claims, as README.md, the display backends document it.
const DOCUMENTED: [(Capability, &str); 8] = [
    (Capability::GpuImport, "yes"),
    (Capability::Overlays, "negotiated"),
    (Capability::Video, "yes"),
    (Capability::Hdr, "negotiated"),
    (Capability::Accessibility, "no"),
    (Capability::DamageRects, "yes"),
    (Capability::PerViewScale, "yes"),
    (Capability::InputProtocol, "no"),
];

/// The shortest reason that could name a missing piece and the task that brings it.
const SHORTEST_USEFUL_REASON: usize = 40;

#[test]
fn the_composited_capability_set_is_the_documented_one() {
    let set = capabilities();
    for (capability, answer) in DOCUMENTED {
        assert_eq!(
            set.support(capability).state(),
            answer,
            "the composited backend's answer for {} must be {answer}",
            capability.name()
        );
    }
}

#[test]
fn the_backend_reports_the_table_this_crate_declares() {
    let backend = TextureBackend::new(RecordingSurface::new());
    assert_eq!(backend.name(), "texture");
    let reported = backend.capabilities();
    for each in Capability::ALL {
        assert_eq!(
            reported.support(each),
            capability(each),
            "the backend's report and the crate's table must be one table"
        );
    }
}

#[test]
fn every_capability_the_composited_view_lacks_comes_with_a_sentence() {
    let set = capabilities();
    let absent: Vec<(Capability, &'static str)> = set.absent().collect();
    assert_eq!(
        absent.len(),
        4,
        "two answers are no and two are negotiated, so four are not yes: {absent:?}"
    );
    for (capability, reason) in absent {
        assert!(
            reason.len() > SHORTEST_USEFUL_REASON,
            "{} must say what is missing, got {reason:?}",
            capability.name()
        );
    }
    assert!(
        set.missing(Capability::Accessibility)
            .is_some_and(|reason| reason.contains("export")),
        "the reason the composited path cannot offer accessibility must name the export"
    );
    assert!(
        set.missing(Capability::Hdr)
            .is_some_and(|reason| reason.contains("colour space")),
        "a negotiated HDR capability must say what it waits for"
    );
    assert_eq!(
        set.missing(Capability::DamageRects),
        None,
        "the composited backend repaints the rectangles it is given, so that is a yes"
    );
}
