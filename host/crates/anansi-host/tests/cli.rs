// anansi-host -- the CLI's own tests: every flag, its exit code, its JSON.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The CLI's contract, asserted against the real binary.
//!
//! Each test runs `anansi-host` as a process, because that is what a user
//! runs: a test that called [`anansi_host::cli::report`] directly would prove
//! the function and not the program, and the program is what a bug report quotes.
//! The environment is per-process too, so an engine probe can be exercised by
//! pointing `ANANSI_CEF` at a directory without touching this process's.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU32, Ordering};

use anansi_engine_chromium_cef::distribution::{
    MINIMUM_VERSION, PINNED_CHROMIUM_VERSION, PINNED_VERSION,
};
use serde_json::Value;

/// A counter so two tests never share a fake distribution.
static NEXT: AtomicU32 = AtomicU32::new(0);

/// The binary under test.
fn host() -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_anansi-host"));
    // A launcher's environment must not turn a report into a session.
    command.env_remove("ANANSI_IPC_SOCKET");
    command.env_remove("ANANSI_IPC_TOKEN");
    // The machine running the test may have a distribution of its own; a report
    // is asserted against the one the test names and nothing else.
    command.env_remove("ANANSI_CEF");
    command.env_remove("CEF_PATH");
    command
}

/// A fake distribution, laid out as `cef-dll-sys` unpacks one.
///
/// `palette` is the version its header states; `chromium` is the version after
/// `+chromium-`, when the test states one.  `None` writes the CEF number alone.
fn distribution(palette: &str, chromium: Option<&str>) -> PathBuf {
    let root = std::env::temp_dir().join(format!(
        "anansi-cli-cef-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    write_header(&root, palette, chromium);
    root
}

/// Write a version header under `root` in the layout a distribution has.
fn write_header(root: &Path, palette: &str, chromium: Option<&str>) {
    let include = root.join(palette).join("linux").join("include");
    std::fs::create_dir_all(&include).expect("a temporary distribution");
    let chromium = chromium
        .map(|version| format!("+chromium-{version}"))
        .unwrap_or_default();
    std::fs::write(
        include.join("cef_version.h"),
        format!("#define CEF_VERSION \"{palette}{chromium}\"\n"),
    )
    .expect("a header");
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
        "anansi-host",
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
        format!("{} {}\n", anansi_host::NAME, anansi_host::version())
    );
}

#[test]
fn help_lists_every_option_the_parser_accepts() {
    let text = printed(&["--help"]);
    for (option, explanation) in anansi_host::cli::OPTIONS {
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
        anansi_host::cli::ENGINES.len(),
        "one entry per engine of the table"
    );
    for (entry, (name, reason)) in entries.iter().zip(anansi_host::cli::ENGINES) {
        assert_eq!(entry["name"], *name);
        if *name == "webkit" && cfg!(feature = "webkit-runtime") {
            // A build that carries the adapter can drive WebKitGTK; the row says so
            // and needs no absence sentence.
            assert_eq!(entry["available"], true, "this build carries WebKitGTK");
            assert!(
                entry.get("reason").is_none(),
                "an available engine has no reason"
            );
            continue;
        }
        if *name == "servo" && cfg!(feature = "servo-runtime") {
            // The experimental adapter is compiled in; the row is available, marked
            // experimental and needs no absence sentence.
            assert_eq!(
                entry["available"], true,
                "this build carries the experimental Servo adapter"
            );
            assert!(
                entry.get("reason").is_none(),
                "an available engine has no reason"
            );
            assert_eq!(entry["experimental"], true);
            continue;
        }
        // This environment has no CEF, no WebKit adapter and no Servo, so every
        // one of them is absent -- and an absent engine must say what is missing.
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
        } else if *name == "webkit" {
            // The WebKit adapter's own absence sentence names the feature, just as
            // Chromium's does; the table's reason is the fallback when the adapter is
            // built and answers from its own probe.
            assert!(
                reported.contains("webkit-runtime") || reported == *reason,
                "{name} must say what is missing: {reported}"
            );
        } else if *name == "servo" {
            // Servo's own absence sentence names the feature and the pin.
            assert!(
                reported.contains("servo-runtime") || reported == *reason,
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
    // must say so even when `ANANSI_CEF` names a supported distribution, and the
    // reason must name what is missing.
    let present = std::env::temp_dir().join(format!("anansi-cef-{}", std::process::id()));
    write_header(&present, PINNED_VERSION, Some(PINNED_CHROMIUM_VERSION));
    let output = host()
        .arg("--engines")
        .env("ANANSI_CEF", &present)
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
fn capabilities_answers_every_section_3_6_row_for_the_engine_that_has_an_adapter() {
    let report = printed_json(&["--capabilities"]);
    assert_eq!(report["source"], "docs/architecture.md#3.6");
    assert!(
        report["note"]
            .as_str()
            .is_some_and(|note| note.contains("declarations")),
        "the report separates a declaration from a running engine"
    );
    let entries = report["engines"].as_array().expect("a list of engines");
    assert_eq!(
        entries.len(),
        anansi_host::cli::ENGINES.len(),
        "one entry per engine of the table"
    );
    for (entry, (name, _)) in entries.iter().zip(anansi_host::cli::ENGINES) {
        assert_eq!(entry["engine"], *name);
    }

    let chromium = entries
        .iter()
        .find(|entry| entry["engine"] == "chromium")
        .expect("chromium has an adapter, so it has rows");
    let rows = chromium["rows"].as_array().expect("chromium's rows");
    assert_eq!(
        rows.len(),
        anansi_view::Section36::ALL.len(),
        "every row of the engine capability matrix is answered"
    );
    for (entry, row) in rows.iter().zip(anansi_view::Section36::ALL) {
        assert_eq!(
            entry["capability"],
            row.name(),
            "{row:?} is named as the report names it"
        );
        assert_eq!(
            entry["row"],
            row.table(),
            "{row:?} keeps the table's wording"
        );
        if row == anansi_view::Section36::Downloads {
            // The row that the real M6-01 download check closed: the report must
            // carry that answer and the evidence, not a default from the table.
            assert_eq!(entry["support"], "yes");
            assert!(
                entry["evidence"]
                    .as_str()
                    .is_some_and(|evidence| evidence.contains("download")),
                "the download row names the real check: {entry}"
            );
        }
        if row == anansi_view::Section36::PrintPdfScreenshot {
            // The row that the real print check closed, for the same reason.
            assert_eq!(entry["support"], "yes");
            assert!(
                entry["evidence"]
                    .as_str()
                    .is_some_and(|evidence| evidence.contains("PDF")),
                "the print row names the real check: {entry}"
            );
        }
        if row == anansi_view::Section36::Permissions {
            // M6-01c: the stored-decision and real-browser checks close the row.
            assert_eq!(entry["support"], "yes");
            assert!(
                entry["evidence"]
                    .as_str()
                    .is_some_and(|evidence| evidence.contains("permission")),
                "the permissions row names the real check: {entry}"
            );
        }
        if row == anansi_view::Section36::AccessibilityTree {
            // M7-03: Chromium's own accessibility tree closes the row.
            assert_eq!(entry["support"], "yes");
            assert!(
                entry["evidence"]
                    .as_str()
                    .is_some_and(|evidence| evidence.contains("accessibility")),
                "the accessibility row names the real check: {entry}"
            );
        }
        let support = entry["support"].as_str().expect("one word");
        assert!(
            matches!(support, "yes" | "negotiated" | "no"),
            "{row:?} answers with a capability word: {support}"
        );
        assert!(
            entry["evidence"]
                .as_str()
                .is_some_and(|evidence| !evidence.is_empty()),
            "{row:?} must name the evidence behind its answer"
        );
        if support == "yes" {
            assert!(
                entry.get("reason").is_none(),
                "a yes needs no excuse: {entry}"
            );
        } else {
            assert!(
                entry["reason"]
                    .as_str()
                    .is_some_and(|reason| !reason.is_empty()),
                "{row:?} must say what is missing"
            );
        }
    }

    // WebKit now has an adapter too: its rows come from its own always-compiled
    // audit, so `--capabilities` prints them even in a build without the runtime
    // feature, exactly as Chromium's rows print without `cef-runtime`.
    let webkit = entries
        .iter()
        .find(|entry| entry["engine"] == "webkit")
        .expect("webkit has an adapter, so it has rows");
    if cfg!(feature = "webkit-runtime") {
        assert_eq!(webkit["available"], true, "this build carries the adapter");
        assert!(
            webkit.get("reason").is_none(),
            "no reason for an available engine"
        );
    } else {
        assert_eq!(webkit["available"], false, "webkit is not in this build");
        assert!(
            webkit["reason"]
                .as_str()
                .is_some_and(|reason| !reason.is_empty()),
            "webkit says what is missing"
        );
    }
    let webkit_rows = webkit["rows"].as_array().expect("webkit's rows");
    assert_eq!(
        webkit_rows.len(),
        anansi_view::Section36::ALL.len(),
        "every row of the engine capability matrix is answered for WebKit too"
    );
    for (entry, row) in webkit_rows.iter().zip(anansi_view::Section36::ALL) {
        assert_eq!(entry["capability"], row.name());
        assert_eq!(entry["row"], row.table());
        let support = entry["support"].as_str().expect("one word");
        assert!(
            matches!(support, "yes" | "negotiated" | "no"),
            "{row:?} answers with a capability word: {support}"
        );
        assert!(
            entry["evidence"]
                .as_str()
                .is_some_and(|evidence| !evidence.is_empty()),
            "{row:?} must name the evidence behind its answer"
        );
        if support == "yes" {
            assert!(entry.get("reason").is_none(), "a yes needs no excuse");
        } else {
            assert!(
                entry["reason"]
                    .as_str()
                    .is_some_and(|reason| !reason.is_empty()),
                "{row:?} must say what is missing"
            );
        }
        if row == anansi_view::Section36::PrintPdfScreenshot {
            // WebKit writes a BMP screenshot and prints a page to PDF headlessly.
            assert_eq!(support, "yes");
            assert!(
                entry["evidence"]
                    .as_str()
                    .is_some_and(|evidence| evidence.contains("BMP") && evidence.contains("PDF")),
                "the print row names the BMP screenshot and the PDF writer: {entry}"
            );
        }
        if row == anansi_view::Section36::RequestBlockingHeaderRewrite {
            assert_eq!(support, "negotiated");
        }
    }

    // The experimental Servo adapter answers its own column of the matrix too
    // (M12, ADR-082): every row, with evidence and a reason for a no or a
    // negotiated answer; and `--engines` marks it experimental.
    let servo = entries
        .iter()
        .find(|entry| entry["engine"] == "servo")
        .expect("servo is in the report");
    let servo_rows = servo["rows"]
        .as_array()
        .expect("servo answers every row of the matrix");
    assert_eq!(
        servo_rows.len(),
        anansi_view::Section36::ALL.len(),
        "every row of the engine capability matrix is answered for Servo"
    );
    for entry in servo_rows {
        let support = entry["support"].as_str().expect("one word");
        assert!(
            matches!(support, "yes" | "negotiated" | "no"),
            "a Servo row answers with a capability word: {entry}"
        );
        assert!(
            entry["evidence"]
                .as_str()
                .is_some_and(|evidence| !evidence.is_empty()),
            "a Servo row must name the evidence behind its answer: {entry}"
        );
        if support != "yes" {
            assert!(
                entry["reason"]
                    .as_str()
                    .is_some_and(|reason| !reason.is_empty()),
                "a Servo no or negotiated row must say what is missing: {entry}"
            );
        }
    }
    if cfg!(feature = "servo-runtime") {
        assert_eq!(
            servo["available"], true,
            "the compiled experimental Servo adapter is available: {servo}"
        );
        assert!(
            servo.get("reason").is_none(),
            "a yes needs no excuse: {servo}"
        );
    } else {
        assert_eq!(servo["available"], false, "servo is not in this build");
        assert!(
            servo["reason"]
                .as_str()
                .is_some_and(|reason| reason.contains("servo-runtime")),
            "servo names the feature it needs: {servo}"
        );
    }

    // `--engines` marks Servo experimental and neither Chromium nor WebKit.
    let listed = printed_json(&["--engines"]);
    let listed_entries = listed.as_array().expect("a list of engines");
    let servo_listed = listed_entries
        .iter()
        .find(|entry| entry["name"] == "servo")
        .expect("servo is listed");
    assert_eq!(
        servo_listed["experimental"], true,
        "the engines report marks Servo experimental: {servo_listed}"
    );
    for name in ["chromium", "webkit"] {
        let entry = listed_entries
            .iter()
            .find(|entry| entry["name"] == name)
            .expect("the engine is listed");
        assert!(
            entry.get("experimental").is_none(),
            "{name} is not experimental: {entry}"
        );
    }

    // The availability column is the same answer `--engines` gives, not a copy.
    let engines = printed_json(&["--engines"]);
    for entry in engines.as_array().expect("a list of engines") {
        let name = entry["name"].as_str().expect("an engine name");
        let capability = entries
            .iter()
            .find(|each| each["engine"] == name)
            .expect("the same engine table");
        assert_eq!(capability["available"], entry["available"]);
        assert_eq!(capability["reason"], entry["reason"]);
    }
}

#[test]
fn doctor_reports_the_webkit_adapter_and_its_library_version_when_built() {
    let report = printed_json(&["--doctor"]);
    let webkit = &report["webkit"];
    if cfg!(feature = "webkit-runtime") {
        assert_eq!(webkit["adapter"], true, "this build carries the adapter");
        let version = webkit["version"]
            .as_str()
            .expect("a built adapter names the WebKitGTK version it links");
        assert!(
            version.split('.').count() >= 2
                && version
                    .chars()
                    .all(|character| character.is_ascii_digit() || character == '.'),
            "the version is WebKitGTK's own number: {version}"
        );
        assert!(
            webkit.get("reason").is_none(),
            "a built adapter has no absence sentence"
        );
    } else {
        assert_eq!(webkit["adapter"], false, "this build has no adapter");
        assert!(webkit.get("version").is_none(), "no library is linked");
        assert!(
            webkit["reason"]
                .as_str()
                .is_some_and(|reason| reason.contains("webkit-runtime")),
            "the absence names the feature: {webkit}"
        );
    }
    let engines = report["engines"].as_array().expect("a list of engines");
    let entry = engines
        .iter()
        .find(|entry| entry["name"] == "webkit")
        .expect("webkit is in the engine table");
    assert_eq!(entry["available"], cfg!(feature = "webkit-runtime"));
    if cfg!(feature = "webkit-runtime") {
        assert_eq!(
            entry["version"], webkit["version"],
            "the engine row and the doctor report agree about the version"
        );
    }
}

#[test]
fn doctor_reports_the_experimental_servo_adapter_and_its_pin() {
    let report = printed_json(&["--doctor"]);
    let servo = &report["servo"];
    assert_eq!(
        servo["experimental"], true,
        "the doctor report marks Servo experimental: {servo}"
    );
    if cfg!(feature = "servo-runtime") {
        assert_eq!(
            servo["adapter"], true,
            "this build carries the experimental adapter"
        );
        assert_eq!(
            servo["version"],
            anansi_engine_servo::SERVO_VERSION,
            "the adapter reports the libservo pin it was built against"
        );
        assert!(
            servo.get("reason").is_none(),
            "a built adapter has no absence sentence: {servo}"
        );
    } else {
        assert_eq!(servo["adapter"], false, "this build has no Servo adapter");
        assert!(servo.get("version").is_none(), "no libservo is linked");
        assert!(
            servo["reason"]
                .as_str()
                .is_some_and(|reason| reason.contains("servo-runtime")),
            "the absence names the feature: {servo}"
        );
    }
    let engines = report["engines"].as_array().expect("a list of engines");
    let entry = engines
        .iter()
        .find(|entry| entry["name"] == "servo")
        .expect("servo is in the engine table");
    assert_eq!(
        entry["available"],
        cfg!(feature = "servo-runtime"),
        "the engines row agrees with the adapter: {entry}"
    );
    assert_eq!(entry["experimental"], true);
    if cfg!(feature = "servo-runtime") {
        assert_eq!(
            entry["version"], servo["version"],
            "the engine row and the doctor report agree about the pin"
        );
    }
}

#[test]
fn doctor_reports_the_tier_the_paths_the_services_the_backends_and_the_engines() {
    let report = printed_json(&["--doctor"]);

    // The host names itself.
    assert!(
        report["host"]["name"]
            .as_str()
            .is_some_and(|name| name.starts_with(anansi_host::NAME)),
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
        vec!["native", "texture", "frame"],
        "every backend the build carries is reported"
    );
    for backend in backends {
        let capabilities = backend["capabilities"].as_array().expect("capabilities");
        assert_eq!(
            capabilities.len(),
            anansi_view::Capability::ALL.len(),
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

    // The serialised-screen backend (issue #4) is reported beside them, with the answer
    // that is its whole reason to exist: it is the backend that speaks the input protocol.
    let frame = backends
        .iter()
        .find(|b| b["name"] == "frame")
        .expect("frame");
    assert_eq!(
        damage(frame),
        "yes",
        "a serialised screen records the rectangles it was given"
    );
    let input_protocol = |backend: &Value| {
        backend["capabilities"]
            .as_array()
            .expect("capabilities")
            .iter()
            .find(|entry| entry["capability"] == "input-protocol")
            .expect("input-protocol is a capability")["support"]
            .as_str()
            .expect("a word")
            .to_owned()
    };
    assert_eq!(
        input_protocol(frame),
        "yes",
        "the frame backend is the one that speaks the serialised input protocol"
    );
    assert_eq!(input_protocol(native), "no");
    assert_eq!(input_protocol(texture), "no");

    // The engines are the same answer `--engines` gives.
    assert_eq!(report["engines"].as_array().map(Vec::len), Some(3));
}

/// The stdout of a successful run, parsed as JSON.
fn json_of(output: Output) -> Value {
    assert!(
        output.status.success(),
        "the report must succeed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("the report is JSON")
}

/// One engine's entry in a report, by name.
fn engine<'a>(report: &'a Value, name: &str) -> &'a Value {
    report["engines"]
        .as_array()
        .expect("a list of engines")
        .iter()
        .find(|entry| entry["name"] == name)
        .unwrap_or_else(|| panic!("{name} is one of the engines: {report}"))
}

#[test]
fn doctor_names_the_pinned_cef_the_minimum_and_the_discovered_version() {
    let root = distribution(PINNED_VERSION, Some(PINNED_CHROMIUM_VERSION));
    let report = json_of(
        host()
            .arg("--doctor")
            .env("ANANSI_CEF", &root)
            .output()
            .expect("the binary runs"),
    );
    assert_eq!(
        report["cef"]["pinned"], PINNED_VERSION,
        "the pin is this build's"
    );
    assert_eq!(report["cef"]["chromium"], PINNED_CHROMIUM_VERSION);
    assert_eq!(report["cef"]["minimum"], MINIMUM_VERSION);
    let found = &report["cef"]["distribution"];
    assert_eq!(
        found["version"], PINNED_VERSION,
        "the version is the one on disk"
    );
    assert_eq!(found["chromium"], PINNED_CHROMIUM_VERSION);
    assert_eq!(found["supported"], true);
    assert!(
        found["reason"].is_null(),
        "a supported distribution needs no reason: {found}"
    );
    assert_eq!(
        engine(&report, "chromium")["version"],
        PINNED_VERSION,
        "the engine entry repeats the discovered version"
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn an_old_cef_is_reported_with_its_version_and_refused_by_name() {
    let root = distribution("157.0.2", None);
    let report = json_of(
        host()
            .arg("--doctor")
            .env("ANANSI_CEF", &root)
            .output()
            .expect("the binary runs"),
    );
    let found = &report["cef"]["distribution"];
    assert_eq!(found["version"], "157.0.2");
    assert_eq!(found["supported"], false);
    let reason = found["reason"]
        .as_str()
        .expect("a refused distribution says why");
    assert!(
        reason.contains("157.0.2") && reason.contains(MINIMUM_VERSION),
        "the sentence names the version and the floor: {reason}"
    );
    let chromium = engine(&report, "chromium");
    assert_eq!(chromium["available"], false, "an old engine is not usable");
    assert_eq!(chromium["version"], "157.0.2");
    assert_eq!(
        chromium["reason"], reason,
        "the engine entry carries the doctor's own sentence"
    );
    // The gate `main` asks before `bootstrap`: the same sentence, before a
    // library is loaded.  The lookup is a parameter so this test mutates no
    // environment and can run beside every other test.
    let named = root.clone();
    let refusal = anansi_host::cli::engine_refusal(|name| {
        (name == "ANANSI_CEF").then(|| named.clone().into_os_string())
    })
    .expect("an old distribution is refused");
    assert_eq!(refusal, reason);
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_library_without_a_header_is_present_with_an_unknown_version() {
    let root = std::env::temp_dir().join(format!(
        "anansi-cli-runtime-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let platform = root.join(PINNED_VERSION).join("linux");
    std::fs::create_dir_all(&platform).expect("a temporary distribution");
    std::fs::write(platform.join("libcef.so"), b"not a real library").expect("a file");
    let report = json_of(
        host()
            .arg("--doctor")
            .env("ANANSI_CEF", &root)
            .output()
            .expect("the binary runs"),
    );
    let found = &report["cef"]["distribution"];
    assert_eq!(
        found["supported"], true,
        "a missing header is not evidence of an old engine"
    );
    assert!(found["version"].is_null(), "there is no version to report");
    assert!(
        found["reason"]
            .as_str()
            .is_some_and(|reason| reason.contains("cef_version.h")),
        "the report says what was missing: {found}"
    );
    let named = root.clone();
    assert_eq!(
        anansi_host::cli::engine_refusal(|name| {
            (name == "ANANSI_CEF").then(|| named.clone().into_os_string())
        }),
        None,
        "an unversioned library is not refused"
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_machine_with_no_distribution_is_named_and_not_guessed() {
    let home = std::env::temp_dir().join(format!(
        "anansi-cli-home-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&home).expect("an empty home");
    let report = json_of(
        host()
            .arg("--doctor")
            .env("HOME", &home)
            .output()
            .expect("the binary runs"),
    );
    assert!(
        report["cef"]["distribution"].is_null(),
        "an empty home holds no distribution: {report}"
    );
    let reason = report["cef"]["reason"]
        .as_str()
        .expect("the report says what is missing");
    assert!(
        reason.contains("no CEF distribution"),
        "the sentence names the absence: {reason}"
    );
    for entry in report["engines"].as_array().expect("a list") {
        if entry["name"] == "webkit" && cfg!(feature = "webkit-runtime") {
            // WebKitGTK is a system library, not a fetched distribution, so the
            // adapter this build carries is available whatever HOME holds.
            assert_eq!(
                entry["available"], true,
                "the compiled adapter is available: {entry}"
            );
            continue;
        }
        assert_eq!(
            entry["available"], false,
            "no engine is available without its library: {entry}"
        );
    }
    std::fs::remove_dir_all(&home).ok();
}

#[test]
fn a_stale_standard_cache_does_not_refuse_a_bundled_runtime() {
    // `~/.cache/anansi/cef` is where `maak cef-fetch` puts a distribution, and a
    // report may name it.  It is not proof that the library being loaded comes
    // from there: a packager ships one beside the binary and names no root.
    let home = std::env::temp_dir().join(format!(
        "anansi-cli-stale-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let cache = home.join(".cache/anansi/cef");
    write_header(&cache, "157.0.2", None);
    let lookup = |name: &str| (name == "HOME").then(|| home.clone().into_os_string());
    assert_eq!(
        anansi_host::cli::cef_root(lookup),
        Some(cache),
        "a report can find the standard cache"
    );
    assert_eq!(
        anansi_host::cli::engine_refusal(lookup),
        None,
        "a cache the environment did not name is not the runtime being refused"
    );
    let report = json_of(
        host()
            .arg("--doctor")
            .env("HOME", &home)
            .output()
            .expect("the binary runs"),
    );
    assert_eq!(report["cef"]["named"], false, "HOME named no engine");
    assert_eq!(
        report["cef"]["distribution"]["supported"], false,
        "the report still shows the stale cache"
    );
    let reason = engine(&report, "chromium")["reason"]
        .as_str()
        .unwrap_or_default()
        .to_owned();
    assert!(
        !reason.contains("older than the minimum"),
        "an unnamed cache is not the loaded engine: {reason}"
    );
    std::fs::remove_dir_all(&home).ok();
}

#[test]
fn a_named_root_with_no_distribution_makes_chromium_absent() {
    let root = std::env::temp_dir().join(format!(
        "anansi-cli-empty-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&root).expect("an empty root");
    let report = json_of(
        host()
            .arg("--doctor")
            .env("ANANSI_CEF", &root)
            .output()
            .expect("the binary runs"),
    );
    assert_eq!(report["cef"]["named"], true);
    assert!(report["cef"]["distribution"].is_null());
    let chromium = engine(&report, "chromium");
    assert_eq!(
        chromium["available"], false,
        "a named root with no distribution cannot drive an engine: {report}"
    );
    let reason = chromium["reason"].as_str().unwrap_or_default();
    assert!(
        reason.contains("holds no CEF distribution"),
        "the engine entry carries the root's own sentence: {reason}"
    );
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_directory_is_not_a_webkit_or_a_servo() {
    let webkit = std::env::temp_dir().join(format!(
        "anansi-cli-webkit-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    let servo = std::env::temp_dir().join(format!(
        "anansi-cli-servo-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&webkit).expect("a directory is not an engine");
    std::fs::create_dir_all(&servo).expect("a directory is not an engine");
    let engines = json_of(
        host()
            .arg("--engines")
            .env("ANANSI_WEBKIT", &webkit)
            .env("ANANSI_SERVO", &servo)
            .output()
            .expect("the binary runs"),
    );
    for name in ["webkit", "servo"] {
        let entry = engines
            .as_array()
            .expect("a list")
            .iter()
            .find(|entry| entry["name"] == name)
            .expect("the engine is in the table");
        if name == "webkit" && cfg!(feature = "webkit-runtime") {
            // A build with the adapter drives the linked WebKitGTK; a directory in
            // the environment neither adds nor removes that.
            assert_eq!(
                entry["available"], true,
                "the compiled adapter is available: {entry}"
            );
            assert!(entry.get("reason").is_none());
            continue;
        }
        if name == "servo" && cfg!(feature = "servo-runtime") {
            // The experimental adapter is compiled in, and a directory in the
            // environment neither adds nor removes that either.
            assert_eq!(
                entry["available"], true,
                "the compiled experimental adapter is available: {entry}"
            );
            assert!(entry.get("reason").is_none());
            continue;
        }
        assert_eq!(
            entry["available"], false,
            "a directory with no adapter is not {name}: {entry}"
        );
        let reason = entry["reason"].as_str().unwrap_or_default();
        let named = if name == "webkit" {
            reason.contains("webkit-runtime") || reason.contains("not linked into this build")
        } else {
            reason.contains("servo-runtime") || reason.contains("not linked into this build")
        };
        assert!(named, "{name} carries the table's reason: {entry}");
    }
    std::fs::remove_dir_all(&webkit).ok();
    std::fs::remove_dir_all(&servo).ok();
}

#[test]
fn the_launcher_forwards_the_host_reports() {
    let home = std::env::temp_dir().join(format!(
        "anansi-cli-forward-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&home).expect("an empty home");
    for flag in ["--doctor", "--engines", "--capabilities"] {
        let output = Command::new(env!("CARGO_BIN_EXE_anansi"))
            .arg(flag)
            .env("ANANSI_HOST", env!("CARGO_BIN_EXE_anansi-host"))
            .env("HOME", &home)
            .env_remove("ANANSI_CEF")
            .env_remove("CEF_PATH")
            .output()
            .expect("the launcher runs");
        assert!(
            output.status.success(),
            "anansi {flag} must succeed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        let report: Value = serde_json::from_slice(&output.stdout)
            .unwrap_or_else(|_| panic!("anansi {flag} prints the host's JSON"));
        if flag == "--doctor" {
            assert!(report["host"].is_object(), "the host report is forwarded");
            assert!(
                report["cef"]["pinned"].as_str().is_some(),
                "the doctor names the pinned CEF release"
            );
        } else if flag == "--engines" {
            assert!(
                report.as_array().is_some(),
                "the engine report is forwarded"
            );
        } else {
            assert!(
                report["engines"].as_array().is_some(),
                "the capability report is forwarded"
            );
        }
    }
    std::fs::remove_dir_all(&home).ok();
}

#[test]
fn the_engines_report_and_the_doctor_agree_on_what_is_available() {
    let root = distribution("157.0.2", None);
    let doctor = json_of(
        host()
            .arg("--doctor")
            .env("ANANSI_CEF", &root)
            .output()
            .expect("the binary runs"),
    );
    let engines = json_of(
        host()
            .arg("--engines")
            .env("ANANSI_CEF", &root)
            .output()
            .expect("the binary runs"),
    );
    for entry in engines.as_array().expect("a list") {
        let name = entry["name"].as_str().expect("an engine name");
        assert_eq!(
            engine(&doctor, name)["available"],
            entry["available"],
            "the two reports agree about {name}"
        );
        assert_eq!(
            engine(&doctor, name)["version"],
            entry["version"],
            "the two reports name the same version of {name}"
        );
    }
    std::fs::remove_dir_all(&root).ok();
}

#[test]
fn a_report_is_json_a_script_can_read_and_every_flag_exits_zero() {
    for arguments in [
        &["--version"][..],
        &["--engines"][..],
        &["--doctor"][..],
        &["--capabilities"][..],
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
