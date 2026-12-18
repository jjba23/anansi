// anansi-platform-linux -- the shape of the `--doctor` report.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The report M0-09's `--doctor` prints, asserted as the JSON the CLI will print.
//!
//! Three things are being proved, and they are different claims.  First, that the
//! report *serialises*: M0-09's exit criterion is "a JSON report is asserted by a
//! test", so the test serialises it and reads it back as a value, not as a struct
//! the test itself built.  Second, that it *contains* what the design says the
//! doctor reports (README.md, the platform model and tiers): the tier, the resolved paths, and
//! every service with its reason.  Third, that the reasons in the report are the
//! reasons the services themselves return -- a report assembled from a second table
//! could claim anything, and the interesting failure is the one where the two
//! drift.
//!
//! Nothing here touches the environment: the paths are resolved from a table, so
//! the test is about the report's shape and not about this machine.  The real
//! environment path is `Paths::from_env`, and it is proved in `tests/paths.rs`.

use std::path::PathBuf;

use anansi_platform_linux::{
    Clipboard, DirKind, Doctor, LinuxClipboard, LinuxPlatform, LinuxServices, Notifications,
    PathError, Paths, PathsExt, Platform, Service, TIER, paths,
};
use serde_json::{Value, json};

/// A per-test directory under the temporary directory.
///
/// It is never created: the report is about paths, and a doctor that had to create
/// four directories before it could report them would be a doctor that changes what
/// it measures.
fn scratch(name: &str) -> PathBuf {
    std::env::temp_dir().join(format!(
        "anansi-platform-linux-report-{}-{name}",
        std::process::id()
    ))
}

/// Four directories that resolve, from a table and not from the environment.
fn resolved_paths(name: &str) -> Paths {
    let root = scratch(name);
    let table = [
        (paths::CONFIG_DIR_VARIABLE, root.join("config")),
        (paths::DATA_DIR_VARIABLE, root.join("data")),
        (paths::CACHE_DIR_VARIABLE, root.join("cache")),
        (paths::RUNTIME_DIR_VARIABLE, root.join("runtime")),
    ];
    Paths::resolve(|variable| {
        table
            .iter()
            .find(|(name, _)| *name == variable)
            .map(|(_, path)| path.clone().into_os_string())
    })
    .expect("four overrides must resolve")
}

/// The report as the JSON a CLI would print.
fn report_json(doctor: &Doctor) -> Value {
    serde_json::to_value(doctor).expect("the doctor report must serialise to JSON")
}

#[test]
fn the_report_serialises_with_the_tier_the_paths_and_every_reason() {
    let paths = resolved_paths("shape");
    let doctor = Doctor::with_paths(&LinuxPlatform::new(), &paths);
    let json = report_json(&doctor);

    // A JSON object with four sections and no more: a report that grew a field
    // silently would be a report a consumer's reader has to guess about.
    let object = json
        .as_object()
        .expect("the report is a JSON object, not an array or a scalar");
    let mut keys: Vec<&str> = object.keys().map(String::as_str).collect();
    keys.sort_unstable();
    assert_eq!(keys, ["paths", "platform", "services", "versions"]);

    assert_eq!(json["platform"]["tier"], json!(TIER));
    assert_eq!(json["platform"]["tier"], json!(1));
    assert_eq!(json["platform"]["name"], json!("linux"));

    assert_eq!(json["paths"]["state"], json!("resolved"));
    assert_eq!(
        json["paths"]["config"],
        json!(paths.config().display().to_string())
    );
    assert_eq!(
        json["paths"]["data"],
        json!(paths.data().display().to_string())
    );
    assert_eq!(
        json["paths"]["cache"],
        json!(paths.cache().display().to_string())
    );
    assert_eq!(
        json["paths"]["runtime"],
        json!(paths.runtime().display().to_string())
    );
    assert_eq!(
        json["paths"]["socket"],
        json!(paths.socket().display().to_string())
    );

    let services = json["services"]
        .as_array()
        .expect("the services section is a list");
    assert_eq!(
        services.len(),
        Service::ALL.len(),
        "every service of the inventory must be reported, or the doctor is a partial answer"
    );
    for (entry, service) in services.iter().zip(Service::ALL) {
        assert_eq!(entry["service"], json!(service.name()));
        if service == Service::PeerCredentials {
            // M7-06's R-2: the one service this build answers, so the report says
            // it is available and still prints what it is.
            assert_eq!(
                entry["available"],
                json!(true),
                "peer credentials are read on Linux, so the doctor must say the service is there"
            );
            assert!(
                entry["reason"].is_null(),
                "an available service carries no reason, got {:?}",
                entry["reason"]
            );
            continue;
        }
        assert_eq!(
            entry["available"],
            json!(false),
            "{service} must be reported unavailable in this build"
        );
        assert_eq!(
            entry["reason"],
            json!(service.reason()),
            "the report must print the reason the service itself gives for {service}"
        );
    }

    let versions = json["versions"]
        .as_array()
        .expect("the versions section is a list");
    assert!(
        versions.iter().any(|entry| {
            entry["name"] == json!(anansi_platform_linux::NAME)
                && entry["version"] == json!(anansi_platform_linux::version())
        }),
        "the report must carry this crate's own version, got {versions:?}"
    );

    // The report is also readable by a person; printing it here is what
    // `cargo test -- --nocapture` shows, and what the CLI's human output will look
    // like.
    println!(
        "{}",
        serde_json::to_string_pretty(&doctor).expect("the report must serialise")
    );
}

#[test]
fn the_reasons_in_the_report_are_the_ones_the_services_return() {
    let paths = resolved_paths("reasons");
    let doctor = Doctor::with_paths(&LinuxPlatform::new(), &paths);

    let clipboard = doctor
        .service(Service::Clipboard)
        .expect("the clipboard is in the inventory");
    let refusal = LinuxClipboard::new()
        .text()
        .expect_err("this build has no clipboard");
    assert!(!clipboard.available);
    assert_eq!(
        clipboard.reason,
        Some(refusal.reason),
        "the report and the clipboard's own error must say the same thing"
    );

    let notifications = doctor
        .service(Service::Notifications)
        .expect("notifications are in the inventory");
    let refusal = anansi_platform_linux::LinuxNotifications::new()
        .notify("anansi", "a download finished")
        .expect_err("this build has no notification client");
    assert!(!notifications.available);
    assert_eq!(notifications.reason, Some(refusal.reason));

    // A service that is not in the inventory is not in the report either, rather
    // than being invented on the way out.
    assert_eq!(
        doctor.service(Service::Menus).map(|entry| entry.available),
        Some(false)
    );
}

#[test]
fn a_report_without_paths_still_reports_everything_else() {
    // The error a process with no HOME gets, produced rather than described: the
    // same refusal check 4 of `tests/paths.rs` asserts a sentence for.
    let failure = Paths::resolve(|_: &str| None).expect_err("no variables resolve no directory");
    assert!(
        matches!(
            failure,
            PathError::Missing {
                kind: DirKind::Config,
                variable: "HOME",
                ..
            }
        ),
        "the failure should name HOME as the missing config variable, got {failure:?}"
    );
    let reason = failure.to_string();

    let doctor = Doctor::from_resolution(&LinuxPlatform::new(), Err(failure));
    let json = report_json(&doctor);
    assert_eq!(json["paths"]["state"], json!("unresolved"));
    assert_eq!(json["paths"]["reason"], json!(reason));
    assert!(
        json["paths"]["reason"]
            .as_str()
            .is_some_and(|reason| reason.contains("HOME")),
        "the report must name the variable that was missing, got {}",
        json["paths"]["reason"]
    );
    assert_eq!(
        json["services"].as_array().map(Vec::len),
        Some(Service::ALL.len()),
        "a path failure must not hide the services section"
    );

    // And the human form says so in one line instead of refusing to print.
    let human = doctor.to_string();
    assert!(
        human.contains("unresolved"),
        "the human form must say so: {human}"
    );
    assert!(
        human.contains("HOME"),
        "the human form must name the variable: {human}"
    );
    assert!(
        human.contains("clipboard"),
        "the human form must list the services: {human}"
    );
}

#[test]
fn the_human_report_names_the_tier_the_directories_and_the_services() {
    let paths = resolved_paths("human");
    let doctor = Doctor::with_paths(&LinuxPlatform::new(), &paths);
    let human = doctor.to_string();
    assert_eq!(doctor.platform, Platform::of(&LinuxPlatform::new()));
    assert!(
        human.contains("linux (tier 1)"),
        "the human form must name the platform and its tier: {human}"
    );
    for directory in [paths.config(), paths.data(), paths.cache(), paths.runtime()] {
        assert!(
            human.contains(&directory.display().to_string()),
            "the human form must print {}: {human}",
            directory.display()
        );
    }
    for service in Service::ALL {
        assert!(
            human.contains(service.name()),
            "the human form must list {service}: {human}"
        );
    }
    assert!(
        human.contains(anansi_platform_linux::version()),
        "the human form must print the version: {human}"
    );
    // The human half of the report is the half a user pastes into a bug report, so
    // `cargo test -- --nocapture` prints it rather than only asserting on it.
    println!("{human}");
}
