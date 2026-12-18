// anansi-platform-linux -- the services, and the degradation they assert.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The service half of M0-04: every service refuses, with a reason that names
//! what it still needs.
//!
//! README.md, the testing and CI chapter makes this a rule rather than a nicety: "every capability
//! has a *missing capability* test asserting a clear error", and invariant 6 in
//! The invariants says the UI degrades explicitly and "tests assert the degradation".
//! The assertions here are therefore about the *sentence*, not about the fact that
//! a `Result` is an `Err`: an error whose reason is empty, or is the word
//! "unsupported", tells a user nothing and would pass a test that only asked
//! whether the call failed.
//!
//! No environment is touched, so these run under libtest's ordinary harness in
//! parallel with each other.  The path rules, which are about a process's
//! environment, live in `tests/paths.rs` with a `main` of their own.

use anansi_platform::Platform as _;
use anansi_platform_linux::{
    Clipboard, LinuxClipboard, LinuxNotifications, LinuxServices, Notifications, Service,
    ServiceError,
};

/// The shortest reason that could plausibly name a missing thing.
///
/// It is a floor, not a style rule: "unsupported" is eleven characters and says
/// nothing, while a sentence that names a backend and a task is comfortably longer
/// than this.  A reason that shrinks below it has lost its content.
const SHORTEST_USEFUL_REASON: usize = 40;

#[test]
fn the_clipboard_refuses_with_the_reason_its_service_declares() {
    let clipboard = LinuxClipboard::new();
    let refusal = clipboard
        .text()
        .expect_err("this build has no clipboard, so reading must fail");
    assert_eq!(
        refusal,
        Service::Clipboard.refusal(),
        "the clipboard must refuse with the reason the service declares, or the doctor report and the caller's error would differ"
    );
    assert!(
        refusal.reason.contains("clipboard"),
        "the reason must name what is missing, got {:?}",
        refusal.reason
    );
    assert!(
        refusal.reason.contains("backend"),
        "the reason must name the thing this build lacks, got {:?}",
        refusal.reason
    );

    let writing = clipboard
        .set_text("the clipboard is not a place this build can write")
        .expect_err("writing must fail for the same reason reading does");
    assert_eq!(
        writing, refusal,
        "reading and writing the clipboard must give the same answer"
    );
}

#[test]
fn notifications_refuse_with_the_reason_their_service_declares() {
    let refusal = LinuxNotifications::new()
        .notify("anansi", "a download finished")
        .expect_err("this build has no notification client, so notifying must fail");
    assert_eq!(refusal, Service::Notifications.refusal());
    assert!(
        refusal.reason.contains("notification"),
        "the reason must name the service's own subject, got {:?}",
        refusal.reason
    );
    assert!(
        refusal.reason.contains("session bus"),
        "the reason must name what a notification would need, got {:?}",
        refusal.reason
    );
}

#[test]
fn every_service_refuses_with_a_reason_that_names_something_missing() {
    let mut reasons: Vec<&'static str> = Vec::new();
    for service in Service::ALL {
        // M7-06's R-2: the peer-credential gate is the one service this build
        // answers (the listener reads SO_PEERCRED on every accepted socket), so it
        // is the one service that is not in the refusal loop.
        if service == Service::PeerCredentials {
            assert!(
                service.availability().is_ok(),
                "peer credentials are read on Linux, so this service is available"
            );
            continue;
        }
        let refusal = service
            .availability()
            .expect_err("every other service refuses in this build");
        assert_eq!(
            refusal.service, service,
            "a refusal must carry the service that produced it"
        );
        assert_eq!(
            refusal,
            ServiceError::new(service, service.reason()),
            "the two ways to ask for a refusal must agree"
        );
        assert!(
            !refusal.reason.trim().is_empty(),
            "the reason for {service} is empty, which is a silent no-op with a wrapper"
        );
        assert!(
            refusal.reason.len() >= SHORTEST_USEFUL_REASON,
            "the reason for {service} is too short to name anything: {:?}",
            refusal.reason
        );
        assert!(
            !refusal.reason.ends_with('.'),
            "the reason for {service} is a clause the report completes, so it does not end a sentence: {:?}",
            refusal.reason
        );
        assert!(
            !reasons.contains(&refusal.reason),
            "two services share one reason ({service}), so one of them is wrong: {:?}",
            refusal.reason
        );
        reasons.push(refusal.reason);

        // The error's sentence names the service, which is what a user reads in
        // `*Messages*` and what makes two absences distinguishable there.
        let sentence = refusal.to_string();
        assert!(
            sentence.contains(service.name()),
            "the error sentence must name {service}, got {sentence:?}"
        );
    }
    assert_eq!(
        reasons.len(),
        Service::ALL.len() - 1,
        "every service of the inventory must be checked, but the one this build answers"
    );
}

#[test]
fn peer_credentials_are_the_one_service_linux_answers() {
    let status = anansi_platform_linux::LinuxPlatform::new()
        .services()
        .into_iter()
        .find(|status| status.name == "peer-credentials")
        .expect("the inventory names the peer-credential gate");
    assert!(
        status.is_available(),
        "the listener reads SO_PEERCRED, so the doctor report must say the service is there: {status:?}"
    );
    // Every other service still refuses, and the report says why.
    let available: Vec<&str> = anansi_platform_linux::LinuxPlatform::new()
        .services()
        .into_iter()
        .filter(|status| status.is_available())
        .map(|status| status.name)
        .collect();
    assert_eq!(available, vec!["peer-credentials"]);
}

#[test]
fn the_service_names_are_the_tokens_a_report_can_carry() {
    let mut names: Vec<&'static str> = Service::ALL.iter().map(|service| service.name()).collect();
    for service in Service::ALL {
        let name = service.name();
        assert!(
            !name.is_empty()
                && name
                    .chars()
                    .all(|character| character.is_ascii_lowercase() || character == '-'),
            "{name:?} is not a lowercase kebab-case token"
        );
        assert_eq!(
            service.to_string(),
            name,
            "the Display form must be the name a report writes"
        );
    }
    names.sort_unstable();
    names.dedup();
    assert_eq!(
        names.len(),
        Service::ALL.len(),
        "two services have one name, so a report could not tell them apart"
    );
}
