// navigisto-host -- the CLI's own tests: every flag, its exit code, its JSON.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The CLI's contract, asserted against the real binary.
//!
//! Each test runs `navigisto-host` as a process, because that is what a user
//! runs: a test that called [`navigisto_host::cli::report`] directly would prove
//! the function and not the program, and the program is what a bug report quotes.
//! The environment is per-process too, so an engine probe can be exercised by
//! pointing `NAVIGISTO_CEF` at a directory without touching this process's.

use std::process::{Command, Output};

use serde_json::Value;

/// The binary under test.
fn host() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_navigisto-host"));
    // A launcher's environment must not turn a report into a session.
    command.env_remove("NAVIGISTO_IPC_SOCKET");
    command.env_remove("NAVIGISTO_IPC_TOKEN");
    command
}

/// Run the binary with `arguments` and return its output.
fn run(arguments: &[&str]) -> Output {
    host()
        .args(arguments)
        .output()
        .expect("the binary is built beside this test")
}

/// The stdout of a run that must have succeeded, as a string.
fn printed(arguments: &[&str]) -> String {
    let output = run(arguments);
    assert!(
        output.status.success(),
        "{} {arguments:?} failed: {}",
        "navigisto-host",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).expect("the report is UTF-8")
}

/// The stdout of a run that must have succeeded, parsed as JSON.
fn printed_json(arguments: &[&str]) -> Value {
    serde_json::from_str(&printed(arguments)).expect("the report is JSON")
}

#[test]
fn version_prints_the_name_and_the_version_of_the_library() {
    assert_eq!(
        printed(&["--version"]),
        format!("{} {}\n", navigisto_host::NAME, navigisto_host::version())
    );
}

#[test]
fn help_lists_every_option_the_parser_accepts() {
    let text = printed(&["--help"]);
    for (option, explanation) in navigisto_host::cli::OPTIONS {
        assert!(
            text.contains(option),
            "--help does not mention {option}:\n{text}"
        );
        assert!(
            text.contains(explanation),
            "--help does not explain {option}:\n{text}"
        );
    }
}

#[test]
fn an_unknown_option_is_an_error_that_names_it() {
    let output = run(&["--doctr"]);
    assert!(!output.status.success(), "a typo must not be ignored");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("--doctr"),
        "the error must name the argument: {stderr}"
    );
}

#[test]
fn engines_reports_every_engine_the_build_knows_with_its_reason() {
    let engines = printed_json(&["--engines"]);
    let entries = engines.as_array().expect("a list of engines");
    assert_eq!(
        entries.len(),
        navigisto_host::cli::ENGINES.len(),
        "one entry per engine of the table"
    );
    for (entry, (name, _, reason)) in entries.iter().zip(navigisto_host::cli::ENGINES) {
        assert_eq!(entry["name"], *name);
        // This environment has no CEF, no WebKit and no Servo, so every one of
        // them is absent -- and an absent engine must say what is missing.
        assert_eq!(entry["available"], false, "{name} cannot be available here");
        let reported = entry["reason"].as_str().unwrap_or_default();
        if *name == "chromium" {
            // Two absences wear one name: no adapter compiled in, or an adapter with
            // no distribution to drive.  Both name what is missing, and this build
            // is the first kind.
            assert!(
                reported.contains("cef-runtime") || reported == *reason,
                "{name} must say what is missing: {reported}"
            );
        } else {
            assert_eq!(reported, *reason, "{name} must carry its reason");
        }
    }
}

#[test]
fn a_distribution_without_the_adapter_is_still_reported_absent() {
    // A directory in the environment is not an adapter (invariant 6).  This build
    // compiles the adapter out -- `maak ci` is distribution-free -- so the report
    // must say so even when `NAVIGISTO_CEF` names a directory that exists, and the
    // reason must name what is missing.
    let present = std::env::temp_dir().join(format!("navigisto-cef-{}", std::process::id()));
    std::fs::create_dir_all(&present).expect("a temporary directory");
    let output = host()
        .arg("--engines")
        .env("NAVIGISTO_CEF", &present)
        .output()
        .expect("the binary runs");
    assert!(output.status.success());
    let engines: Value = serde_json::from_slice(&output.stdout).expect("the report is JSON");
    let chromium = engines
        .as_array()
        .expect("a list")
        .iter()
        .find(|entry| entry["name"] == "chromium")
        .expect("chromium is one of the engines");
    assert_eq!(
        chromium["available"], false,
        "a directory is not an engine: {chromium}"
    );
    let reason = chromium["reason"].as_str().unwrap_or_default();
    assert!(
        reason.contains("cef-runtime"),
        "the reason names the feature that is missing: {reason}"
    );
    std::fs::remove_dir_all(&present).ok();
}

#[test]
fn doctor_reports_the_tier_the_paths_the_services_the_backends_and_the_engines() {
    let report = printed_json(&["--doctor"]);

    // The host names itself.
    assert!(
        report["host"]["name"]
            .as_str()
            .is_some_and(|name| name.starts_with(navigisto_host::NAME)),
        "the report must name the host: {report}"
    );

    // The platform half is the platform crate's own report, flattened in.
    assert_eq!(report["platform"]["tier"], 1);
    assert_eq!(report["platform"]["name"], "linux");
    assert!(report["paths"].is_object(), "the paths must be reported");
    let services = report["services"].as_array().expect("a list of services");
    assert!(
        !services.is_empty(),
        "every platform service is reported, even when absent"
    );
    for service in services {
        if service["available"] == false {
            assert!(
                service["reason"]
                    .as_str()
                    .is_some_and(|reason| !reason.is_empty()),
                "an unavailable service must say why: {service}"
            );
        }
    }
    assert!(report["versions"].is_array(), "the versions are reported");

    // The view backends are asked, not listed: their capability sets come from
    // the backends themselves.
    let backends = report["view_backends"]
        .as_array()
        .expect("a list of backends");
    let names: Vec<&str> = backends
        .iter()
        .filter_map(|backend| backend["name"].as_str())
        .collect();
    assert_eq!(
        names,
        vec!["native", "texture"],
        "both backends are reported"
    );
    for backend in backends {
        let capabilities = backend["capabilities"].as_array().expect("capabilities");
        assert_eq!(
            capabilities.len(),
            navigisto_view::Capability::ALL.len(),
            "{} answers every capability",
            backend["name"]
        );
    }

    // And the difference the display architecture is built on is in the report.
    let damage = |backend: &Value| {
        backend["capabilities"]
            .as_array()
            .expect("capabilities")
            .iter()
            .find(|entry| entry["capability"] == "damage-rects")
            .expect("damage-rects is a capability")["support"]
            .as_str()
            .expect("a word")
            .to_owned()
    };
    let native = backends
        .iter()
        .find(|b| b["name"] == "native")
        .expect("native");
    let texture = backends
        .iter()
        .find(|b| b["name"] == "texture")
        .expect("texture");
    assert_eq!(damage(native), "no", "a child view has no damage contract");
    assert_eq!(damage(texture), "yes", "a composited view does");

    // The engines are the same answer `--engines` gives.
    assert_eq!(report["engines"].as_array().map(Vec::len), Some(3));
}

#[test]
fn a_report_is_json_a_script_can_read_and_every_flag_exits_zero() {
    for arguments in [
        &["--version"][..],
        &["--engines"][..],
        &["--doctor"][..],
        &["--help"][..],
    ] {
        let output = run(arguments);
        assert!(
            output.status.success(),
            "{arguments:?} must exit 0: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            !output.stdout.is_empty(),
            "{arguments:?} must print something"
        );
    }
}
