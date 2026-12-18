// anansi-view-native -- the child-view backend's capability profile.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The child-view capability profile, pinned (README.md, the testing and CI chapter: *"every adapter has a
//! capability-profile test"*, and the display backends for the set itself).
//!
//! The harness in `tests/harness.rs` asserts how the two backends differ; this file asserts
//! what *this* backend says on its own, so a change to the child view's table fails here
//! with the capability's name in the message rather than as a surprising difference
//! somewhere else.

use anansi_view::{Capability, RecordingSurface, ViewBackend};
use anansi_view_native::{NativeBackend, capabilities, capability};

/// What a child view claims, as README.md, the display backends document it.
const DOCUMENTED: [(Capability, &str); 8] = [
    (Capability::GpuImport, "no"),
    (Capability::Overlays, "no"),
    (Capability::Video, "yes"),
    (Capability::Hdr, "no"),
    (Capability::Accessibility, "negotiated"),
    (Capability::DamageRects, "no"),
    (Capability::PerViewScale, "negotiated"),
    (Capability::InputProtocol, "no"),
];

/// The shortest reason that could name a missing piece and the task that brings it.
const SHORTEST_USEFUL_REASON: usize = 40;

#[test]
fn the_child_view_capability_set_is_the_documented_one() {
    let set = capabilities();
    for (capability, answer) in DOCUMENTED {
        assert_eq!(
            set.support(capability).state(),
            answer,
            "the child-view backend's answer for {} must be {answer}",
            capability.name()
        );
    }
}

#[test]
fn the_backend_reports_the_table_this_crate_declares() {
    let backend = NativeBackend::new(RecordingSurface::new());
    assert_eq!(backend.name(), "native");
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
fn every_capability_the_child_view_lacks_comes_with_a_sentence() {
    let set = capabilities();
    let absent: Vec<(Capability, &'static str)> = set.absent().collect();
    assert_eq!(
        absent.len(),
        7,
        "a child view is a yes for video only, so seven answers are not yes: {absent:?}"
    );
    for (capability, reason) in absent {
        assert!(
            reason.len() > SHORTEST_USEFUL_REASON,
            "{} must say what is missing, got {reason:?}",
            capability.name()
        );
        assert!(
            !reason.contains("unsupported"),
            "{} must name what is missing instead of saying `unsupported`, got {reason:?}",
            capability.name()
        );
    }
    assert!(
        set.missing(Capability::DamageRects)
            .is_some_and(|reason| reason.contains("damage")),
        "the reason a child view has no damage rectangles must say so"
    );
    assert!(
        set.missing(Capability::GpuImport)
            .is_some_and(|reason| reason.contains("surface")),
        "the reason there is no GPU import must name the surface the host never sees"
    );
    assert_eq!(set.missing(Capability::Video), None, "video is a yes");
}
