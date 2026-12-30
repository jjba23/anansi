// anansi-host -- the policy bundle, through its decoder and its flag.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M3-06's remaining half: the bundle the core compiles is one the host can read.
//!
//! Two seams, and they are different claims.
//!
//! `host/crates/anansi-host/src/policy.rs` is the decoder, and its refusals are
//! asserted here as a *value*: a version this host does not speak, a missing
//! section, a rule with an action or a kind nobody implements, a redirect with no
//! destination, a sheet with a rule the schema does not name.  Each names the field
//! a person has to look at, which is what makes a refusal actionable.
//!
//! `anansi --dump-policy` is the flag, and it is asserted by starting the real
//! launcher with the real core: the bundle a person reads is the bundle the host
//! decoded, and a bundle the decoder would refuse never reaches standard output.
//!
//! `protocol/fixtures/policy.json` is the golden bundle: the default session's,
//! printed by `guile scripts/policy-bundle.scm`, which `(veritas unit policy)`
//! compares byte for byte.  Here it is *decoded*, so the two halves of the gate
//! read one file: the core cannot print a shape this side refuses without a red
//! test on one side or the other.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::{SystemTime, UNIX_EPOCH};

use anansi_host::policy::{Action, Bundle, ContentKind, POLICY_VERSION, SECTIONS, When};
use serde_json::{Value, json};

fn fixture_path() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../protocol/fixtures/policy.json")
}

fn fixture_text() -> String {
    std::fs::read_to_string(fixture_path()).expect("the golden bundle is readable")
}

fn fixture() -> Bundle {
    Bundle::decode(&fixture_text()).expect("the golden bundle decodes")
}

/// The fixture as a mutable value, so a test can change one section and decode it.
fn fixture_value() -> Value {
    serde_json::from_str(&fixture_text()).expect("the golden bundle is JSON")
}

fn decode_value(value: &Value) -> Result<Bundle, String> {
    Bundle::decode(&value.to_string()).map_err(|error| error.to_string())
}

fn refusal(value: &Value) -> (String, String) {
    let error = Bundle::decode(&value.to_string()).expect_err("the bundle should be refused");
    let (field, message) = error
        .to_string()
        .split_once(": ")
        .map(|(field, message)| (field.to_string(), message.to_string()))
        .expect("a refusal names a field and says why");
    (field, message)
}

#[test]
fn the_golden_bundle_is_decodable_and_carries_the_eight_sections() {
    let bundle = fixture();
    assert_eq!(bundle.version(), POLICY_VERSION);
    assert_eq!(bundle.value().as_object().expect("an object").len(), 9);
    for section in SECTIONS {
        assert!(
            bundle.value().get(section).is_some(),
            "{section} is in the golden bundle"
        );
    }
    assert_eq!(
        bundle.keys().command("C-x C-c"),
        Some("quit"),
        "the keys section is the router's own snapshot type"
    );
    assert!(bundle.forwards("view.load-changed"));
    assert!(bundle.prompt().is_none(), "a start-up bundle has no prompt");
    assert!(bundle.intercept().is_empty());
    assert!(bundle.content().is_empty());
    assert!(bundle.capabilities().is_empty());
    assert!(
        bundle
            .unsafe_extensions()
            .iter()
            .any(|extension| extension == "exe"),
        "the downloads section is the core's extension list (ADR-095)"
    );
}

#[test]
fn a_bundle_from_another_version_is_refused_by_name() {
    let mut value = fixture_value();
    value["version"] = json!(POLICY_VERSION + 1);
    let (field, message) = refusal(&value);
    assert_eq!(field, "version");
    assert!(message.contains("speaks"), "{message}");

    let mut value = fixture_value();
    value["version"] = json!(2);
    let (field, message) = refusal(&value);
    assert_eq!(field, "version");
    assert!(
        message.contains("version 2") && message.contains("speaks 3"),
        "{message}"
    );
}

#[test]
fn a_missing_section_is_refused_by_name() {
    for section in SECTIONS {
        let mut value = fixture_value();
        value.as_object_mut().expect("an object").remove(section);
        let (field, message) = refusal(&value);
        assert_eq!(field, section, "the refusal names {section}: {message}");
    }
}

#[test]
fn an_unknown_section_is_ignored_so_a_newer_core_still_loads() {
    // The IPC's rule for the envelope, applied to the bundle: an unknown
    // field is dropped, not refused.  A host that refused one could never be
    // upgraded after the core.
    let mut value = fixture_value();
    value["future"] = json!({ "what": "a section this host does not know" });
    let bundle = decode_value(&value).expect("an extra section is not a refusal");
    assert!(
        bundle.value().get("future").is_some(),
        "and it is kept for a dump"
    );
}

#[test]
fn the_chrome_section_is_the_value_the_window_installs() {
    let bundle = fixture();
    assert_eq!(bundle.theme(), anansi_chrome::Theme::System);
    assert!(
        !bundle.chrome().is_empty(),
        "the golden bundle carries both sheets"
    );
    assert_ne!(
        bundle.chrome().css(false),
        bundle.chrome().css(true),
        "light and dark are two sheets, not one twice"
    );
}

#[test]
fn an_intercept_rule_the_host_cannot_execute_is_refused_by_field() {
    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "probe",
        "action": "blockd",
        "pattern": "ads.example.com"
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].action");
    assert!(message.contains("blockd"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "probe",
        "action": "headers",
        "pattern": "example.com",
        "headers": { "X-Anansi": "on" }
    }]);
    // M6-01b: a header rewrite is a rule the host reads, not a sentence about a
    // missing one.  The pairs keep the values the mode wrote, and an empty value
    // is still a value.
    let bundle = decode_value(&value).expect("a headers rule decodes");
    let rule = &bundle.intercept()[0];
    assert_eq!(rule.action(), Action::Headers);
    assert_eq!(rule.action().as_str(), "headers");
    assert_eq!(rule.pattern(), "example.com");
    assert_eq!(rule.headers(), [("X-Anansi".to_owned(), "on".to_owned())]);

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "probe",
        "action": "headers",
        "pattern": "example.com"
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].headers");
    assert!(message.contains("at least one header"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "probe",
        "action": "block",
        "pattern": "example.com",
        "headers": { "X-Anansi": "on" }
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].headers");
    assert!(message.contains("only a headers rule"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "probe",
        "action": "headers",
        "pattern": "example.com",
        "headers": { "X-Anansi": 1 }
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].headers.X-Anansi");
    assert!(message.contains("string"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{ "mode": "probe", "action": "block" }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].pattern");
    assert!(message.contains("pattern"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "probe",
        "action": "redirect",
        "pattern": "example.com"
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].to");
    assert!(message.contains("sends the request to"), "{message}");
}

#[test]
fn the_intercept_rules_a_mode_compiles_decode_with_their_owner() {
    let mut value = fixture_value();
    value["intercept"] = json!([
        { "mode": "blocklist", "action": "block", "pattern": "ads.example.com" },
        { "mode": "force-https", "action": "upgrade", "pattern": "*" },
        {
            "mode": "probe",
            "action": "redirect",
            "pattern": "example.com",
            "to": "https://example.com"
        },
        {
            "mode": "nosniff",
            "action": "headers",
            "pattern": "example.com",
            "headers": { "X-Content-Type-Options": "nosniff", "X-Anansi": "" }
        }
    ]);
    let bundle = decode_value(&value).expect("all four actions decode");
    let rules = bundle.intercept();
    assert_eq!(rules.len(), 4);
    assert_eq!(rules[0].action(), Action::Block);
    assert_eq!(rules[0].pattern(), "ads.example.com");
    assert_eq!(rules[0].mode(), "blocklist");
    assert_eq!(rules[1].action(), Action::Upgrade);
    assert_eq!(rules[2].to(), Some("https://example.com"));
    assert_eq!(rules[3].action(), Action::Headers);
    assert_eq!(rules[3].headers().len(), 2);
    assert!(
        rules[3]
            .headers()
            .iter()
            .any(|(name, value)| name == "X-Content-Type-Options" && value == "nosniff")
    );
    assert!(
        rules[3]
            .headers()
            .iter()
            .any(|(name, value)| name == "X-Anansi" && value.is_empty())
    );
}

#[test]
fn allow_rules_and_matchers_decode_and_bad_matchers_are_refused() {
    let mut value = fixture_value();
    value["intercept"] = json!([
        {
            "mode": "adblock",
            "action": "block",
            "pattern": "example.com",
            "path": "/ads/",
            "domains": ["example.com", "news.example.com"],
            "exclude-domains": ["skip.example.com"],
            "party": "third-party",
            "types": ["script", "image"]
        },
        {
            "mode": "adblock",
            "action": "allow",
            "pattern": "example.com",
            "path": "/ok",
            "types": ["script"]
        }
    ]);
    let bundle = decode_value(&value).expect("an allow rule and all matchers decode");
    let block = &bundle.intercept()[0];
    assert_eq!(block.action(), Action::Block);
    assert_eq!(block.path(), Some("/ads/"));
    assert_eq!(
        block.domains(),
        ["example.com".to_owned(), "news.example.com".to_owned()]
    );
    assert_eq!(block.exclude_domains(), ["skip.example.com".to_owned()]);
    assert_eq!(block.party().map(|party| party.name()), Some("third-party"));
    assert_eq!(
        block
            .types()
            .iter()
            .map(|kind| kind.name())
            .collect::<Vec<_>>(),
        ["script", "image"]
    );
    let allow = &bundle.intercept()[1];
    assert_eq!(allow.action(), Action::Allow);
    assert_eq!(allow.action().as_str(), "allow");
    assert_eq!(allow.path(), Some("/ok"));
    assert_eq!(allow.to(), None);
    assert_eq!(
        allow
            .types()
            .iter()
            .map(|kind| kind.name())
            .collect::<Vec<_>>(),
        ["script"]
    );

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "adblock", "action": "block", "pattern": "example.com", "path": "ads/"
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].path");
    assert!(message.contains("starts with '/'"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "adblock", "action": "block", "pattern": "example.com", "party": "second-party"
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].party");
    assert!(message.contains("request party"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "adblock", "action": "block", "pattern": "example.com", "types": ["bogus"]
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].types");
    assert!(message.contains("resource type"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "adblock", "action": "block", "pattern": "example.com", "domains": "example.com"
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].domains");
    assert!(message.contains("non-empty array"), "{message}");

    let mut value = fixture_value();
    value["intercept"] = json!([{
        "mode": "adblock", "action": "block", "pattern": "example.com", "types": []
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "intercept[0].types");
    assert!(message.contains("non-empty array"), "{message}");
}

#[test]
fn content_rules_carry_site_scopes_and_bad_scopes_are_refused() {
    let mut value = fixture_value();
    value["content"] = json!([{
        "mode": "adblock",
        "kind": "css",
        "text": ".ad { display: none !important; }",
        "sites": ["example.com"],
        "exclude-sites": ["skip.example.com"]
    }]);
    let bundle = decode_value(&value).expect("a scoped sheet decodes");
    let rule = &bundle.content()[0];
    assert_eq!(rule.sites(), ["example.com".to_owned()]);
    assert_eq!(rule.exclude_sites(), ["skip.example.com".to_owned()]);

    let mut value = fixture_value();
    value["content"] = json!([{
        "mode": "adblock", "kind": "css", "text": ".ad {}", "sites": []
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "content[0].sites");
    assert!(message.contains("non-empty array"), "{message}");

    let mut value = fixture_value();
    value["content"] = json!([{
        "mode": "adblock", "kind": "css", "text": ".ad {}", "exclude-sites": [1]
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "content[0].exclude-sites");
    assert!(message.contains("non-empty array"), "{message}");
}

#[test]
fn a_content_rule_has_exactly_one_source_and_a_kind_the_host_knows() {
    let mut value = fixture_value();
    value["content"] = json!([{
        "mode": "user-css",
        "kind": "css",
        "url": "/home/u/style.css"
    }]);
    let bundle = decode_value(&value).expect("a file-backed sheet decodes");
    assert_eq!(bundle.content()[0].kind(), ContentKind::Css);
    assert_eq!(bundle.content()[0].url(), Some("/home/u/style.css"));
    assert_eq!(bundle.content()[0].text(), None);

    let mut value = fixture_value();
    value["content"] = json!([{
        "mode": "dark",
        "kind": "css",
        "text": "html { color-scheme: dark; }",
        "when": "document-start"
    }]);
    let bundle = decode_value(&value).expect("a text sheet decodes");
    assert_eq!(
        bundle.content()[0].when(),
        Some(When::DocumentStart),
        "the moment a script asked for survives the decode"
    );

    let mut value = fixture_value();
    value["content"] = json!([{
        "mode": "probe",
        "kind": "css",
        "text": "a {}",
        "url": "/tmp/a.css"
    }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "content[0]");
    assert!(message.contains("exactly one"), "{message}");

    let mut value = fixture_value();
    value["content"] = json!([{ "mode": "probe", "kind": "wat", "text": "a {}" }]);
    let (field, message) = refusal(&value);
    assert_eq!(field, "content[0].kind");
    assert!(message.contains("wat"), "{message}");
}

#[test]
fn a_prompt_descriptor_decodes_and_false_is_no_prompt() {
    let mut value = fixture_value();
    value["prompt"] = json!({ "title": "Open", "input": "codeb", "selected": 1 });
    let bundle = decode_value(&value).expect("an open prompt decodes");
    let prompt = bundle.prompt().expect("a prompt is open");
    assert_eq!(prompt.title(), "Open");
    assert_eq!(prompt.input(), "codeb");
    assert_eq!(prompt.selected(), 1);

    let mut value = fixture_value();
    value["prompt"] = json!(false);
    assert!(
        decode_value(&value)
            .expect("false is no prompt")
            .prompt()
            .is_none()
    );

    let mut value = fixture_value();
    value["prompt"] = json!({ "title": "Open" });
    let (field, message) = refusal(&value);
    assert_eq!(field, "prompt.input");
    assert!(message.contains("input"), "{message}");
}

#[test]
fn a_diff_names_the_sections_that_changed() {
    let before = fixture();
    let mut value = fixture_value();
    value["chrome"]["theme"] = json!("dark");
    value["intercept"] = json!([
        { "mode": "blocklist", "action": "block", "pattern": "ads.example.com" }
    ]);
    let after = decode_value(&value).expect("the changed bundle decodes");
    assert_eq!(
        before.diff(&after),
        vec!["intercept", "chrome"],
        "the sections come back in the spec's order"
    );
    assert!(before.changed(&after));

    let same = fixture();
    assert!(before.diff(&same).is_empty());
    assert!(
        !before.changed(&same),
        "a decode of the same text changes nothing"
    );
}

// ====== The flag, through the real launcher ======

fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

fn interpreter() -> std::ffi::OsString {
    std::env::var_os("ANANSI_GUILE").unwrap_or_else(|| "guile".into())
}

fn can_load_core(interpreter: &std::ffi::OsStr, core: &Path) -> bool {
    let root = core.parent().unwrap_or_else(|| Path::new("."));
    Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg("(use-modules (anansi core))")
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

fn run(arguments: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_anansi"))
        .args(arguments)
        .env("ANANSI_GUILE", interpreter())
        .env("ANANSI_CORE_DIR", core_dir())
        .env_remove("ANANSI_CONFIG")
        .output()
        .expect("the launcher should run")
}

fn temporary_config(contents: &str) -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("the clock should be after the epoch")
        .as_nanos();
    let directory = std::env::temp_dir().join(format!(
        "anansi-dump-policy-{}-{}",
        std::process::id(),
        nonce
    ));
    std::fs::create_dir_all(&directory).expect("the temporary directory should be made");
    let path = directory.join("config.scm");
    std::fs::write(&path, contents).expect("the configuration should be written");
    path
}

#[test]
fn dump_policy_prints_the_bundle_the_host_decodes() {
    if !can_load_core(&interpreter(), &core_dir()) {
        eprintln!("skip: the interpreter cannot load (anansi core)");
        return;
    }
    let output = run(&["--dump-policy"]);
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let printed = String::from_utf8_lossy(&output.stdout);
    assert_eq!(
        printed.trim_end(),
        fixture_text().trim_end(),
        "the default session's dump is the golden bundle, byte for byte"
    );
    Bundle::decode(printed.trim()).expect("and it is a bundle this host reads");
}

#[test]
fn dump_policy_reads_a_configuration_and_shows_what_it_changes() {
    if !can_load_core(&interpreter(), &core_dir()) {
        eprintln!("skip: the interpreter cannot load (anansi core)");
        return;
    }
    let path = temporary_config("(anansi! 'key-scheme 'vi 'theme 'dark)\n");
    let output = run(&["--dump-policy", path.to_str().expect("utf-8 path")]);
    let _ = std::fs::remove_dir_all(path.parent().expect("a directory"));
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let bundle = Bundle::decode(String::from_utf8_lossy(&output.stdout).trim())
        .expect("the configured bundle decodes");
    assert_eq!(bundle.theme(), anansi_chrome::Theme::Dark);
    assert_eq!(
        bundle.keys().engine_mode(),
        anansi_input::EngineMode::Normal,
        "the vi scheme's normal-mode map is the one a window routes"
    );
    assert_eq!(bundle.keys().command("j"), Some("tab-next"));
    assert!(
        bundle.diff(&fixture()).contains(&"keys"),
        "the diff against the default session names the keymap"
    );
}

#[test]
fn dump_policy_refuses_a_file_the_core_cannot_read() {
    if !can_load_core(&interpreter(), &core_dir()) {
        eprintln!("skip: the interpreter cannot load (anansi core)");
        return;
    }
    // An unclosed form is fatal for the configuration, and a bundle compiled
    // around a half-read file would be a policy the user never wrote.
    let path = temporary_config("(anansi! 'key-scheme\n");
    let output = run(&["--dump-policy", path.to_str().expect("utf-8 path")]);
    let _ = std::fs::remove_dir_all(path.parent().expect("a directory"));
    assert_eq!(output.status.code(), Some(1));
    assert!(
        output.stdout.is_empty(),
        "no bundle reaches standard output: {}",
        String::from_utf8_lossy(&output.stdout)
    );
    assert!(
        String::from_utf8_lossy(&output.stderr).contains("cannot read a form"),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn help_promises_the_policy_dump() {
    let output = run(&["--help"]);
    assert!(output.status.success());
    let help = String::from_utf8_lossy(&output.stdout);
    assert!(help.contains("--dump-policy"), "{help}");
}
