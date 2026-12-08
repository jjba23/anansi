// navigisto-host -- the configuration flags, tested by starting the launcher.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! M3-04's launcher half: the four configuration flags reach the real core.
//!
//! The file's reader is Scheme and its tests are in `(veritas unit config)`;
//! this test proves the other seam.  A user types `navigisto --check-config`
//! with no socket and no display, and the launcher chooses the interpreter, the
//! load path and the file, then returns the core's status.  The assertions are
//! the status a shell sees and the lines a user reads, not an internal call.
//!
//! As with the other process tests, a Guile that cannot load `(navigisto core)`
//! is a named skip: the flags are the point, not the machine's interpreter.

use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::time::{SystemTime, UNIX_EPOCH};

const USAGE: &str = "usage: navigisto";

fn core_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .expect("the crate is three directories under the repository root")
        .join("core")
}

fn interpreter() -> std::ffi::OsString {
    std::env::var_os("NAVIGISTO_GUILE").unwrap_or_else(|| "guile".into())
}

fn can_load_core(interpreter: &std::ffi::OsStr, core: &Path) -> bool {
    let root = core.parent().unwrap_or_else(|| Path::new("."));
    Command::new(interpreter)
        .arg("-L")
        .arg(core)
        .arg("-L")
        .arg(root)
        .arg("-c")
        .arg("(use-modules (navigisto core))")
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

fn run(arguments: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_navigisto"))
        .args(arguments)
        .env("NAVIGISTO_GUILE", interpreter())
        .env("NAVIGISTO_CORE_DIR", core_dir())
        .env_remove("NAVIGISTO_CONFIG")
        .output()
        .expect("the launcher should run")
}

fn temporary_config(contents: &str) -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("the clock should be after the epoch")
        .as_nanos();
    let directory = std::env::temp_dir().join(format!(
        "navigisto-config-cli-{}-{}",
        std::process::id(),
        nonce
    ));
    std::fs::create_dir_all(&directory).expect("the temporary directory should be made");
    let path = directory.join("config.scm");
    std::fs::write(&path, contents).expect("the configuration should be written");
    path
}

fn remove_config(path: &Path) {
    if let Some(directory) = path.parent() {
        let _ = std::fs::remove_dir_all(directory);
    }
}

fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

fn stdout(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}

#[test]
fn help_promises_the_configuration_flags() {
    let output = run(&["--help"]);
    assert!(output.status.success(), "{}", stderr(&output));
    let help = stdout(&output);
    assert!(help.starts_with(USAGE), "{help}");
    for flag in [
        "--config",
        "--check-config",
        "--print-config",
        "--dump-default-config",
    ] {
        assert!(help.contains(flag), "{flag} is missing from {help}");
    }
}

#[test]
fn dump_renders_the_starter_file_without_a_socket() {
    if !can_load_core(&interpreter(), &core_dir()) {
        eprintln!("skip: the interpreter cannot load (navigisto core)");
        return;
    }
    let output = run(&["--dump-default-config"]);
    assert!(output.status.success(), "{}", stderr(&output));
    let starter = stdout(&output);
    assert!(
        starter.contains("(navigisto! 'key-scheme 'emacs)"),
        "{starter}"
    );
    assert!(starter.contains("(navigisto! 'theme 'system)"), "{starter}");
    assert!(starter.contains("navigisto-include"), "{starter}");
}

#[test]
fn check_and_print_read_a_real_file() {
    if !can_load_core(&interpreter(), &core_dir()) {
        eprintln!("skip: the interpreter cannot load (navigisto core)");
        return;
    }
    let path = temporary_config("(navigisto! 'key-scheme \"vi\" 'theme 'dark)\n");
    let printed = run(&["--print-config", path.to_str().expect("utf-8 path")]);
    remove_config(&path);
    assert!(printed.status.success(), "{}", stderr(&printed));
    let settings = stdout(&printed);
    assert!(settings.contains("key-scheme = vi"), "{settings}");
    assert!(settings.contains("theme = dark"), "{settings}");
    assert!(settings.contains("tab-unload-idle = 1800"), "{settings}");

    let path = temporary_config("(navigisto! 'key-scheme 'vi)\n");
    let checked = run(&["--check-config", path.to_str().expect("utf-8 path")]);
    remove_config(&path);
    assert!(checked.status.success(), "{}", stderr(&checked));
    assert!(stdout(&checked).is_empty(), "{}", stdout(&checked));
}

#[test]
fn check_exits_non_zero_on_a_finding() {
    if !can_load_core(&interpreter(), &core_dir()) {
        eprintln!("skip: the interpreter cannot load (navigisto core)");
        return;
    }
    let path = temporary_config("(navigisto! 'nope 1)\n");
    let output = run(&["--check-config", path.to_str().expect("utf-8 path")]);
    remove_config(&path);
    assert_eq!(output.status.code(), Some(1), "{}", stderr(&output));
    let findings = stdout(&output);
    assert!(findings.contains("unknown setting nope"), "{findings}");
}

#[test]
fn an_explicit_missing_file_is_one_sentence() {
    let output = run(&["--config", "/nonexistent/navigisto/config.scm"]);
    assert_eq!(output.status.code(), Some(1), "{}", stderr(&output));
    assert!(
        stderr(&output).contains("does not exist"),
        "{}",
        stderr(&output)
    );
}
