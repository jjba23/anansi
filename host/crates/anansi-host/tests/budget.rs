// anansi-host -- the budget gate M7-01 asks for, proved at its door.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M7-01's gate, without a benchmark: synthetic artifacts exercise every
//! comparison `scripts/budget-gate.scm` makes, so the rule is proved on every
//! `maak ci` instead of only on a machine that ran `maak bench`.
//!
//! Four claims, one per case:
//!
//! - an artifact at its baseline passes;
//! - a 5% slower artifact still passes (the tolerance is 10%);
//! - an 11% slower artifact fails, and the sentence names the scenario that
//!   moved, not a summary;
//! - an artifact that skipped a scenario fails as `UNMEASURED`: a skip is not a
//!   pass.
//!
//! The seeded mode is the fifth: `--seed 1.11 --expect-failure` must exit zero
//! (the gate caught the regression) and `--seed 1.05 --expect-failure` must exit
//! one (the gate refused to pretend a pass).  That is the "seeded 10% slowdown
//! fails the gate" bullet proved without waiting for a release benchmark.
//!
//! M9-09's WebKit suite is put through the same door with `--webkit`: its own
//! baseline (`webkit-scenarios`) and its own artifact
//! (`reports/bench/webkit.json`), so the WebKit ceilings are proved to catch a
//! seeded regression, name the row that moved and refuse a missing row, on every
//! `maak ci` and without WebKitGTK on the machine.
//!
//! Issue #48's windowed WebKit suite gets the same door with `--webkit-native`:
//! its baseline (`webkit-native-scenarios`) and its artifact
//! (`reports/bench/webkit-native.json`), so the windowed session's ceilings are
//! proved the same way and on the same browserless gate.
//!
//! A machine whose interpreter cannot load `(json)` prints a named skip and
//! passes, the same rule as every other test that needs Guile (README.md,
//! The testing and CI chapter).  The skip says what is missing, so a green run that says
//! "skipped" is not mistaken for a measured one.

use std::ffi::OsString;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

/// The core directory of this checkout, derived from the crate's own manifest.
fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

/// The repository root, which is the core directory's parent.
fn repository_root() -> PathBuf {
    core_dir()
        .parent()
        .expect("the core directory has a parent")
        .to_path_buf()
}

/// The interpreter the launcher would use: the environment's, or its default.
fn interpreter() -> OsString {
    std::env::var_os("ANANSI_GUILE").unwrap_or_else(|| OsString::from("guile"))
}

/// Whether this machine's interpreter can run the gate: it needs `(json)`.
fn can_gate() -> Result<(), String> {
    let output = Command::new(interpreter())
        .arg("-c")
        .arg("(use-modules (json))")
        .output()
        .map_err(|error| format!("the interpreter could not be run: {error}"))?;
    if output.status.success() {
        return Ok(());
    }
    let last = String::from_utf8_lossy(&output.stderr)
        .lines()
        .rfind(|line| !line.trim().is_empty())
        .unwrap_or("it printed nothing")
        .trim()
        .to_owned();
    Err(format!("the interpreter cannot load (json): {last}"))
}

/// A directory removed when the test ends, however it ends.
struct TemporaryDirectory(PathBuf);

impl TemporaryDirectory {
    fn new(name: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "anansi-budget-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .expect("the clock is after 1970")
                .subsec_nanos()
        ));
        fs::create_dir_all(&path).expect("a temporary directory");
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TemporaryDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The scenarios the baseline below names, one per extractor in the gate.
const SCENARIOS: [(&str, f64); 7] = [
    ("startup.host_listening_ms", 100.0),
    ("startup.launcher_to_core_ms", 100.0),
    ("ipc_round_trip.p95_ms", 100.0),
    ("prompt_rank.p95_ms", 100.0),
    ("prompt_rank_handler.p95_ms", 100.0),
    ("present.native.p95_ms", 100.0),
    ("present.texture.p95_ms", 100.0),
];

/// The baseline the gate reads: every scenario at 100 ms, 10% tolerance.
fn baseline() -> String {
    let mut text = String::from(";; the test's baseline\n((tolerance . 0.10)\n (scenarios\n");
    for (name, budget) in SCENARIOS {
        text.push_str(&format!("   (\"{name}\" . {budget})\n"));
    }
    text.push_str("  ))\n");
    text
}

/// The WebKit suite's scenarios (M9-09), one per row of `config/budgets.scm`'s
/// `webkit-scenarios`.
const WEBKIT_SCENARIOS: [(&str, f64); 5] = [
    ("webkit.first-frame.p95_ms", 100.0),
    ("webkit.snapshot.p95_ms", 100.0),
    ("webkit.input-to-frame.p95_ms", 100.0),
    ("webkit.attach.p95_ms", 100.0),
    ("webkit.destroy.p95_ms", 100.0),
];

/// The WebKit baseline the gate reads with `--webkit`.
fn webkit_baseline() -> String {
    let mut text =
        String::from(";; the test's WebKit baseline\n((tolerance . 0.10)\n (webkit-scenarios\n");
    for (name, budget) in WEBKIT_SCENARIOS {
        text.push_str(&format!("   (\"{name}\" . {budget})\n"));
    }
    text.push_str("  ))\n");
    text
}

/// A synthetic WebKit artifact at `scale` times the baseline's 100 ms, shaped
/// like `reports/bench/webkit.json`'s path histograms.
fn webkit_artifact(scale: f64) -> String {
    let value = 100.0 * scale;
    format!(
        "{{\"first_frame\":{{\"p95_ms\":{value}}},\
          \"snapshot\":{{\"p95_ms\":{value}}},\
          \"input_to_frame\":{{\"p95_ms\":{value}}},\
          \"attach\":{{\"p95_ms\":{value}}},\
          \"destroy\":{{\"p95_ms\":{value}}},\
          \"gaps\":{{\"unmeasured\":[]}}}}"
    )
}

/// The windowed WebKit suite's scenarios (#48), one per row of
/// `config/budgets.scm`'s `webkit-native-scenarios`.
const WEBKIT_NATIVE_SCENARIOS: [(&str, f64); 3] = [
    ("webkit-native.first-frame.p95_ms", 100.0),
    ("webkit-native.input-to-paint.p95_ms", 100.0),
    ("webkit-native.call-round-trip.p95_ms", 100.0),
];

/// The windowed WebKit baseline the gate reads with `--webkit-native`.
fn webkit_native_baseline() -> String {
    let mut text = String::from(
        ";; the test's windowed WebKit baseline\n((tolerance . 0.10)\n (webkit-native-scenarios\n",
    );
    for (name, budget) in WEBKIT_NATIVE_SCENARIOS {
        text.push_str(&format!("   (\"{name}\" . {budget})\n"));
    }
    text.push_str("  ))\n");
    text
}

/// A synthetic windowed WebKit artifact at `scale` times the baseline's 100 ms,
/// shaped like `reports/bench/webkit-native.json`'s histograms.
fn webkit_native_artifact(scale: f64) -> String {
    let value = 100.0 * scale;
    format!(
        "{{\"first_frame\":{{\"p95_ms\":{value}}},\n          \"input_to_paint\":{{\"p95_ms\":{value}}},\n          \"call_round_trip\":{{\"p95_ms\":{value}}},\n          \"gaps\":{{\"unmeasured\":[]}}}}"
    )
}

/// A synthetic artifact at `scale` times the baseline's 100 ms.
fn artifact(scale: f64) -> String {
    let value = 100.0 * scale;
    format!(
        "{{\"startup\":{{\"host_listening_ms\":{value},\"launcher_to_core_ms\":{value}}},\
          \"ipc_round_trip\":{{\"p95_ms\":{value}}},\
          \"prompt_rank\":{{\"histogram\":{{\"p95_ms\":{value}}}}},\
          \"prompt_rank_handler\":{{\"histogram\":{{\"p95_ms\":{value}}}}},\
          \"present\":[{{\"backend\":\"native\",\"histogram\":{{\"p95_ms\":{value}}}}},\
                       {{\"backend\":\"texture\",\"histogram\":{{\"p95_ms\":{value}}}}}],\
          \"gaps\":{{\"unmeasured\":[]}}}}"
    )
}

/// Run the gate over an artifact and the baseline, with extra arguments.
fn gate(directory: &Path, artifact: &str, extra: &[&str]) -> Output {
    gate_with(directory, artifact, &baseline(), extra)
}

/// Run the gate over an artifact and a named baseline, with extra arguments.
fn gate_with(directory: &Path, artifact: &str, baseline: &str, extra: &[&str]) -> Output {
    let artifact_path = directory.join("artifact.json");
    let baseline_path = directory.join("budgets.scm");
    fs::write(&artifact_path, artifact).expect("the artifact is writable");
    fs::write(&baseline_path, baseline).expect("the baseline is writable");
    Command::new(interpreter())
        .arg(repository_root().join("scripts/budget-gate.scm"))
        .args(["--artifact", artifact_path.to_str().expect("a UTF-8 path")])
        .args(["--baseline", baseline_path.to_str().expect("a UTF-8 path")])
        .args(extra)
        .env("LC_ALL", "C.UTF-8")
        .output()
        .expect("the interpreter runs the gate")
}

fn describe(output: &Output) -> String {
    format!(
        "status {:?}, stdout {:?}, stderr {:?}",
        output.status.code(),
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

#[test]
fn an_artifact_at_its_baseline_passes_and_a_seeded_regression_fails() {
    if let Err(reason) = can_gate() {
        eprintln!("m7-01 budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("gate");

    let at_baseline = gate(directory.path(), &artifact(1.0), &["--quiet"]);
    assert!(
        at_baseline.status.success(),
        "an artifact at its baseline passes: {}",
        describe(&at_baseline)
    );

    let five_percent = gate(directory.path(), &artifact(1.05), &["--quiet"]);
    assert!(
        five_percent.status.success(),
        "a 5% slower artifact is inside the 10% tolerance: {}",
        describe(&five_percent)
    );

    let eleven_percent = gate(directory.path(), &artifact(1.11), &[]);
    assert!(
        !eleven_percent.status.success(),
        "an 11% slower artifact fails: {}",
        describe(&eleven_percent)
    );
    let stderr = String::from_utf8_lossy(&eleven_percent.stderr);
    assert!(
        stderr.contains("OVER present.native.p95_ms"),
        "the gate names the scenario that moved, not a summary: {stderr:?}"
    );
}

#[test]
fn a_scenario_the_artifact_skipped_is_a_failure_named_unmeasured() {
    if let Err(reason) = can_gate() {
        eprintln!("m7-01 budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("unmeasured");
    // The prompt ranking scenario is what a run without the ranker would skip.
    let mut skipped = artifact(1.0);
    skipped = skipped.replace(
        "\"prompt_rank\":{\"histogram\":{\"p95_ms\":100}},",
        "\"prompt_rank\":null,",
    );
    let output = gate(directory.path(), &skipped, &[]);
    assert!(
        !output.status.success(),
        "a skipped scenario fails the gate: {}",
        describe(&output)
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("UNMEASURED prompt_rank.p95_ms"),
        "the skip is named, not mistaken for a pass: {stderr:?}"
    );
}

#[test]
fn the_seeded_mode_catches_a_regression_and_refuses_to_invent_one() {
    if let Err(reason) = can_gate() {
        eprintln!("m7-01 budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("seed");

    // 1.11 is the first value over a 10% tolerance; the gate must catch it.
    let caught = gate(
        directory.path(),
        "",
        &["--seed", "1.11", "--expect-failure"],
    );
    assert!(
        caught.status.success(),
        "the gate catches a seeded 11% regression: {}",
        describe(&caught)
    );

    // A seeded value inside the tolerance is not a regression, so "expect a
    // failure" must fail -- otherwise the seeded task would pass on anything.
    let invented = gate(
        directory.path(),
        "",
        &["--seed", "1.05", "--expect-failure"],
    );
    assert!(
        !invented.status.success(),
        "the gate does not pretend a 5% artifact is a regression: {}",
        describe(&invented)
    );
}

#[test]
fn a_webkit_artifact_at_its_baseline_passes_and_a_regression_names_the_scenario() {
    if let Err(reason) = can_gate() {
        eprintln!("m9-09 webkit budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("webkit-gate");

    let at_baseline = gate_with(
        directory.path(),
        &webkit_artifact(1.0),
        &webkit_baseline(),
        &["--webkit", "--quiet"],
    );
    assert!(
        at_baseline.status.success(),
        "a WebKit artifact at its baseline passes: {}",
        describe(&at_baseline)
    );

    let five_percent = gate_with(
        directory.path(),
        &webkit_artifact(1.05),
        &webkit_baseline(),
        &["--webkit", "--quiet"],
    );
    assert!(
        five_percent.status.success(),
        "a 5% slower WebKit artifact is inside the 10% tolerance: {}",
        describe(&five_percent)
    );

    let eleven_percent = gate_with(
        directory.path(),
        &webkit_artifact(1.11),
        &webkit_baseline(),
        &["--webkit"],
    );
    assert!(
        !eleven_percent.status.success(),
        "an 11% slower WebKit artifact fails: {}",
        describe(&eleven_percent)
    );
    let stderr = String::from_utf8_lossy(&eleven_percent.stderr);
    assert!(
        stderr.contains("OVER webkit.first-frame.p95_ms"),
        "the gate names the WebKit row that moved: {stderr:?}"
    );
    assert!(
        stderr.contains("OVER webkit.input-to-frame.p95_ms"),
        "the hyphenated row is read from its underscored field: {stderr:?}"
    );
}

#[test]
fn a_webkit_scenario_the_artifact_skipped_is_a_failure_named_unmeasured() {
    if let Err(reason) = can_gate() {
        eprintln!("m9-09 webkit budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("webkit-unmeasured");
    // A run whose snapshot measurement did not happen carries null there.
    let skipped =
        webkit_artifact(1.0).replace("\"snapshot\":{\"p95_ms\":100},", "\"snapshot\":null,");
    let output = gate_with(
        directory.path(),
        &skipped,
        &webkit_baseline(),
        &["--webkit"],
    );
    assert!(
        !output.status.success(),
        "a WebKit row the artifact skipped fails the gate: {}",
        describe(&output)
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("UNMEASURED webkit.snapshot.p95_ms"),
        "the WebKit skip is named, not mistaken for a pass: {stderr:?}"
    );
}

#[test]
fn a_webkit_native_artifact_at_its_baseline_passes_and_a_regression_names_the_scenario() {
    if let Err(reason) = can_gate() {
        eprintln!("m9-48 webkit native budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("webkit-native-gate");

    let at_baseline = gate_with(
        directory.path(),
        &webkit_native_artifact(1.0),
        &webkit_native_baseline(),
        &["--webkit-native", "--quiet"],
    );
    assert!(
        at_baseline.status.success(),
        "a windowed WebKit artifact at its baseline passes: {}",
        describe(&at_baseline)
    );

    let five_percent = gate_with(
        directory.path(),
        &webkit_native_artifact(1.05),
        &webkit_native_baseline(),
        &["--webkit-native", "--quiet"],
    );
    assert!(
        five_percent.status.success(),
        "a 5% slower windowed WebKit artifact is inside the 10% tolerance: {}",
        describe(&five_percent)
    );

    let eleven_percent = gate_with(
        directory.path(),
        &webkit_native_artifact(1.11),
        &webkit_native_baseline(),
        &["--webkit-native"],
    );
    assert!(
        !eleven_percent.status.success(),
        "an 11% slower windowed WebKit artifact fails: {}",
        describe(&eleven_percent)
    );
    let stderr = String::from_utf8_lossy(&eleven_percent.stderr);
    assert!(
        stderr.contains("OVER webkit-native.first-frame.p95_ms"),
        "the gate names the windowed WebKit row that moved: {stderr:?}"
    );
    assert!(
        stderr.contains("OVER webkit-native.input-to-paint.p95_ms"),
        "the hyphenated row is read from its underscored field: {stderr:?}"
    );
    assert!(
        stderr.contains("OVER webkit-native.call-round-trip.p95_ms"),
        "the third windowed WebKit row is named too: {stderr:?}"
    );
}

#[test]
fn a_webkit_native_scenario_the_artifact_skipped_is_a_failure_named_unmeasured() {
    if let Err(reason) = can_gate() {
        eprintln!("m9-48 webkit native budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("webkit-native-unmeasured");
    let skipped = webkit_native_artifact(1.0).replace(
        "\"input_to_paint\":{\"p95_ms\":100},",
        "\"input_to_paint\":null,",
    );
    let output = gate_with(
        directory.path(),
        &skipped,
        &webkit_native_baseline(),
        &["--webkit-native"],
    );
    assert!(
        !output.status.success(),
        "a windowed WebKit row the artifact skipped fails the gate: {}",
        describe(&output)
    );
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("UNMEASURED webkit-native.input-to-paint.p95_ms"),
        "the windowed WebKit skip is named, not mistaken for a pass: {stderr:?}"
    );
}

#[test]
fn the_seeded_mode_covers_the_webkit_native_suite() {
    if let Err(reason) = can_gate() {
        eprintln!("m9-48 webkit native budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("webkit-native-seed");

    let caught = gate_with(
        directory.path(),
        "",
        &webkit_native_baseline(),
        &["--webkit-native", "--seed", "1.11", "--expect-failure"],
    );
    assert!(
        caught.status.success(),
        "the gate catches a seeded 11% windowed WebKit regression: {}",
        describe(&caught)
    );

    let invented = gate_with(
        directory.path(),
        "",
        &webkit_native_baseline(),
        &["--webkit-native", "--seed", "1.05", "--expect-failure"],
    );
    assert!(
        !invented.status.success(),
        "the gate does not pretend a 5% windowed WebKit artifact is a regression: {}",
        describe(&invented)
    );
}

#[test]
fn the_seeded_mode_covers_the_webkit_suite() {
    if let Err(reason) = can_gate() {
        eprintln!("m9-09 webkit budget gate: skip -- {reason}");
        return;
    }
    let directory = TemporaryDirectory::new("webkit-seed");

    let caught = gate_with(
        directory.path(),
        "",
        &webkit_baseline(),
        &["--webkit", "--seed", "1.11", "--expect-failure"],
    );
    assert!(
        caught.status.success(),
        "the gate catches a seeded 11% WebKit regression: {}",
        describe(&caught)
    );

    let invented = gate_with(
        directory.path(),
        "",
        &webkit_baseline(),
        &["--webkit", "--seed", "1.05", "--expect-failure"],
    );
    assert!(
        !invented.status.success(),
        "the gate does not pretend a 5% WebKit artifact is a regression: {}",
        describe(&invented)
    );
}
