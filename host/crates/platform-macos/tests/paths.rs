// anansi-platform-macos -- the path rules, proved against a real environment.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The macOS path rules of README.md, the platform model and tiers and the
//! configuration, proved one scenario at a time: the overrides, Apple's Library
//! layout, the refusal a process with no home gets, the modes `create` promises,
//! and the file paths that must stay paths.
//!
//! # Why this binary has its own `main` (`harness = false`)
//!
//! An environment is per *process*, and these checks are about what a process with
//! a given environment resolves.  This tree's edition is 2024, where mutating the
//! environment is `unsafe`, and this crate forbids unsafe code: the checks set a
//! child process's environment instead (`Command::env` and `Command::env_clear`),
//! re-run this same binary with a marker variable set, and read what it resolved.
//! A sequence in one `main` has no parallel schedule to race and reads as a
//! transcript of named scenarios.

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::path::{Path, PathBuf};

use anansi_platform_macos::paths::{
    APP_DIR, APPLICATION_SUPPORT_DIR, BOOKMARKS_FILE, CACHE_DIR_VARIABLE, CACHES_DIR,
    CONFIG_DIR_NAME, CONFIG_DIR_VARIABLE, DATA_DIR_NAME, DATA_DIR_VARIABLE, DirKind, HISTORY_FILE,
    HOME_VARIABLE, LIBRARY_DIR, PRIVATE_DIR_MODE, PathError, Paths, PathsExt, RUNTIME_DIR_VARIABLE,
    SESSION_FILE, SOCKET_FILE,
};

// A directory mode is read with the one POSIX extension `std` offers, and a test
// is allowed to name it: the rule the library keeps is that no *caller* of the
// library has to.
use std::os::unix::fs::PermissionsExt as _;

/// The variable that tells the child process it is the child.
const CHILD_MARKER: &str = "ANANSI_PLATFORM_MACOS_PATHS_TEST_CHILD";

/// One named scenario: a function that returns a sentence saying what went wrong,
/// or `Ok` when the scenario held.
type Check = fn() -> Result<(), String>;

fn main() {
    if std::env::var_os(CHILD_MARKER).is_some() {
        child();
        return;
    }
    let checks: [(&str, Check); 6] = [
        (
            "the four overrides name the directories themselves",
            overrides_are_used_as_given,
        ),
        (
            "the Library layout names config, data and cache under HOME",
            the_library_layout_names_the_three_directories,
        ),
        (
            "a process with no home is refused with a sentence that names HOME",
            a_process_with_no_home_is_refused_by_name,
        ),
        (
            "a relative or empty value is refused with the variable's name",
            a_relative_value_is_refused_by_name,
        ),
        (
            "create() makes the four directories with the promised modes",
            create_makes_the_directories_with_the_promised_modes,
        ),
        (
            "the socket and data file paths are paths and nothing is created",
            the_file_paths_are_paths_and_nothing_is_created,
        ),
    ];
    let mut failed = 0;
    let total = checks.len();
    for (index, (name, check)) in checks.iter().enumerate() {
        match check() {
            Ok(()) => println!("ok {} - {name}", index + 1),
            Err(message) => {
                eprintln!("not ok {} - {name}\n  {message}", index + 1);
                failed += 1;
            }
        }
    }
    if failed > 0 {
        eprintln!("{failed} of {total} checks failed");
        std::process::exit(1);
    }
    println!("{total} checks passed");
}

/// What the child process does: resolve paths from its own environment and print
/// them, one `key=value` line per fact.
fn child() {
    println!("pid={}", std::process::id());
    match Paths::from_env() {
        Ok(paths) => {
            println!("config={}", paths.config().display());
            println!("data={}", paths.data().display());
            println!("cache={}", paths.cache().display());
            println!("runtime={}", paths.runtime().display());
            println!("socket={}", paths.socket().display());
            println!("owned={}", paths.runtime_owned());
        }
        Err(error) => println!("error={error}"),
    }
}

/// Run this binary again with exactly `environment` and return what it printed.
fn child_report(
    environment: &[(&'static str, OsString)],
) -> Result<BTreeMap<String, String>, String> {
    let executable = std::env::current_exe()
        .map_err(|error| format!("this test cannot find its own executable: {error}"))?;
    let mut command = std::process::Command::new(executable);
    command.env_clear();
    command.env(CHILD_MARKER, "1");
    for (name, value) in environment {
        command.env(name, value);
    }
    let output = command
        .output()
        .map_err(|error| format!("this test could not start its child process: {error}"))?;
    if !output.status.success() {
        return Err(format!(
            "the child process exited {}: {}",
            output.status,
            String::from_utf8_lossy(&output.stderr).trim()
        ));
    }
    let stdout = String::from_utf8(output.stdout)
        .map_err(|error| format!("the child process wrote something that is not UTF-8: {error}"))?;
    let mut report = BTreeMap::new();
    for line in stdout.lines() {
        match line.split_once('=') {
            Some((key, value)) => {
                report.insert(key.to_owned(), value.to_owned());
            }
            None => return Err(format!("the child wrote a line without a key: {line:?}")),
        }
    }
    Ok(report)
}

/// Assert one fact the child reported.
fn expect(report: &BTreeMap<String, String>, key: &str, expected: &str) -> Result<(), String> {
    match report.get(key) {
        Some(value) if value == expected => Ok(()),
        Some(value) => Err(format!("{key} should be {expected:?}, got {value:?}")),
        None => Err(format!(
            "the child did not report {key}; it said {report:?}"
        )),
    }
}

/// Assert that a fact the child reported contains a substring.
fn expect_contains(
    report: &BTreeMap<String, String>,
    key: &str,
    needle: &str,
) -> Result<(), String> {
    match report.get(key) {
        Some(value) if value.contains(needle) => Ok(()),
        Some(value) => Err(format!("{key} should mention {needle:?}, got {value:?}")),
        None => Err(format!(
            "the child did not report {key}; it said {report:?}"
        )),
    }
}

/// A per-check directory under the temporary directory, removed by the caller.
fn scratch(name: &str) -> PathBuf {
    std::env::temp_dir().join(format!(
        "anansi-platform-macos-{}-{name}",
        std::process::id()
    ))
}

/// A `Paths::resolve` lookup over a table, which is how the checks that need no
/// child process are written: no environment is touched at all.
fn lookup(table: Vec<(String, String)>) -> impl Fn(&str) -> Option<OsString> {
    move |variable| {
        table
            .iter()
            .find(|(name, _)| name == variable)
            .map(|(_, value)| OsString::from(value))
    }
}

/// The path of a scratch directory, as a value a `lookup` table can hold.
fn as_value(path: &Path) -> String {
    path.display().to_string()
}

/// A path, as an `OsString` for a child process's environment.
fn as_environment(path: &Path) -> OsString {
    path.as_os_str().to_owned()
}

fn overrides_are_used_as_given() -> Result<(), String> {
    let root = scratch("overrides");
    let report = child_report(&[
        (CONFIG_DIR_VARIABLE, as_environment(&root.join("config"))),
        (DATA_DIR_VARIABLE, as_environment(&root.join("data"))),
        (CACHE_DIR_VARIABLE, as_environment(&root.join("cache"))),
        (RUNTIME_DIR_VARIABLE, as_environment(&root.join("runtime"))),
        // HOME is set somewhere else, so a rule that let the Library layout win
        // over an override would be visible here.
        (HOME_VARIABLE, as_environment(&root.join("home"))),
    ])?;
    expect(&report, "config", &as_value(&root.join("config")))?;
    expect(&report, "data", &as_value(&root.join("data")))?;
    expect(&report, "cache", &as_value(&root.join("cache")))?;
    expect(&report, "runtime", &as_value(&root.join("runtime")))?;
    expect(
        &report,
        "socket",
        &as_value(&root.join("runtime").join(SOCKET_FILE)),
    )?;
    expect(&report, "owned", "false")?;
    Ok(())
}

fn the_library_layout_names_the_three_directories() -> Result<(), String> {
    let home = scratch("home");
    let report = child_report(&[(HOME_VARIABLE, as_environment(&home))])?;
    let support = home.join(LIBRARY_DIR).join(APPLICATION_SUPPORT_DIR);
    expect(
        &report,
        "config",
        &as_value(&support.join(APP_DIR).join(CONFIG_DIR_NAME)),
    )?;
    expect(
        &report,
        "data",
        &as_value(&support.join(APP_DIR).join(DATA_DIR_NAME)),
    )?;
    expect(
        &report,
        "cache",
        &as_value(&home.join(LIBRARY_DIR).join(CACHES_DIR).join(APP_DIR)),
    )?;
    // macOS has no XDG_RUNTIME_DIR: the runtime directory is this run's own under
    // the temporary directory, named after the process, and the process is the
    // child's, so the child is the one that says which id it is.
    let pid = report
        .get("pid")
        .ok_or_else(|| format!("the child did not report its pid; it said {report:?}"))?;
    let temp = std::env::temp_dir();
    expect(
        &report,
        "runtime",
        &as_value(&temp.join(format!("{APP_DIR}-{pid}"))),
    )?;
    expect(&report, "owned", "true")?;
    // Nothing is created by resolving paths.
    if home.exists() {
        return Err(format!(
            "resolving paths created {}, and it must create nothing",
            home.display()
        ));
    }
    Ok(())
}

fn a_process_with_no_home_is_refused_by_name() -> Result<(), String> {
    // No environment at all: no HOME and no overrides.
    let report = child_report(&[])?;
    expect_contains(&report, "error", "the config directory cannot be resolved")?;
    expect_contains(
        &report,
        "error",
        &format!("the environment variable {HOME_VARIABLE} is not set"),
    )?;
    // The sentence also says where macOS would have put it, so a reader does not
    // have to guess what HOME was needed for.
    expect_contains(&report, "error", "Library/Application Support")?;
    if report.contains_key("config") {
        return Err(format!(
            "a process with no HOME must not resolve a config directory, got {report:?}"
        ));
    }
    Ok(())
}

fn a_relative_value_is_refused_by_name() -> Result<(), String> {
    let relative = Paths::resolve(lookup(vec![
        (HOME_VARIABLE.to_owned(), "/Users/someone".to_owned()),
        (DATA_DIR_VARIABLE.to_owned(), "data".to_owned()),
    ]));
    let refusal = match relative {
        Ok(paths) => {
            return Err(format!(
                "a relative {DATA_DIR_VARIABLE} must be refused, and it resolved to {}",
                paths.data().display()
            ));
        }
        Err(error) => error,
    };
    match &refusal {
        PathError::NotAbsolute {
            kind,
            variable,
            value,
        } => {
            if *kind != DirKind::Data
                || *variable != DATA_DIR_VARIABLE
                || value.as_path() != Path::new("data")
            {
                return Err(format!(
                    "the refusal should name the data directory and {DATA_DIR_VARIABLE}, got {kind}, {variable}, {}",
                    value.display()
                ));
            }
        }
        other => {
            return Err(format!(
                "a relative {DATA_DIR_VARIABLE} must be refused as not absolute, got {other:?}"
            ));
        }
    }
    let sentence = refusal.to_string();
    if !sentence.contains(DATA_DIR_VARIABLE) || !sentence.contains("not an absolute path") {
        return Err(format!(
            "the sentence should name {DATA_DIR_VARIABLE} and say it is not absolute, got {sentence:?}"
        ));
    }

    // An empty value is the same mistake spelled differently.
    let empty = Paths::resolve(lookup(vec![
        (HOME_VARIABLE.to_owned(), "/Users/someone".to_owned()),
        (CONFIG_DIR_VARIABLE.to_owned(), String::new()),
    ]));
    match empty {
        Err(PathError::NotAbsolute { variable, .. }) if variable == CONFIG_DIR_VARIABLE => Ok(()),
        other => Err(format!(
            "an empty {CONFIG_DIR_VARIABLE} must be refused by name, got {other:?}"
        )),
    }
}

fn create_makes_the_directories_with_the_promised_modes() -> Result<(), String> {
    let root = scratch("create");
    let paths = Paths::resolve(lookup(vec![
        (
            CONFIG_DIR_VARIABLE.to_owned(),
            as_value(&root.join("config")),
        ),
        (DATA_DIR_VARIABLE.to_owned(), as_value(&root.join("data"))),
        (CACHE_DIR_VARIABLE.to_owned(), as_value(&root.join("cache"))),
        (
            RUNTIME_DIR_VARIABLE.to_owned(),
            as_value(&root.join("runtime")),
        ),
    ]))
    .map_err(|error| format!("the four overrides should resolve: {error}"))?;

    for directory in [paths.config(), paths.data(), paths.cache(), paths.runtime()] {
        if directory.exists() {
            return Err(format!(
                "{} exists before create() was called",
                directory.display()
            ));
        }
    }

    paths
        .create()
        .map_err(|error| format!("create() should make the four directories: {error}"))?;

    for (kind, directory) in [
        (DirKind::Config, paths.config()),
        (DirKind::Data, paths.data()),
        (DirKind::Cache, paths.cache()),
        (DirKind::Runtime, paths.runtime()),
    ] {
        let metadata = std::fs::metadata(directory)
            .map_err(|error| format!("create() did not make the {kind} directory: {error}"))?;
        if !metadata.is_dir() {
            return Err(format!(
                "create() made {} and it is not a directory",
                directory.display()
            ));
        }
        if matches!(kind, DirKind::Config | DirKind::Runtime) {
            let mode = metadata.permissions().mode() & 0o777;
            if mode != PRIVATE_DIR_MODE {
                return Err(format!(
                    "the {kind} directory should be mode {PRIVATE_DIR_MODE:04o}, it is {mode:04o}"
                ));
            }
        }
    }

    // Idempotent, because a start-up call that fails the second time is a
    // start-up call that fails after a crash.
    paths
        .create()
        .map_err(|error| format!("create() must be idempotent: {error}"))?;

    for file in [
        paths.socket(),
        paths.bookmarks(),
        paths.history(),
        paths.session(),
    ] {
        if file.exists() {
            return Err(format!(
                "create() must not create the file {}",
                file.display()
            ));
        }
    }

    std::fs::remove_dir_all(&root).map_err(|error| {
        format!(
            "the scratch directory {} cannot be removed: {error}",
            root.display()
        )
    })?;
    Ok(())
}

fn the_file_paths_are_paths_and_nothing_is_created() -> Result<(), String> {
    let root = scratch("files");
    let paths = Paths::resolve(lookup(vec![
        (
            CONFIG_DIR_VARIABLE.to_owned(),
            as_value(&root.join("config")),
        ),
        (DATA_DIR_VARIABLE.to_owned(), as_value(&root.join("data"))),
        (CACHE_DIR_VARIABLE.to_owned(), as_value(&root.join("cache"))),
        (
            RUNTIME_DIR_VARIABLE.to_owned(),
            as_value(&root.join("runtime")),
        ),
    ]))
    .map_err(|error| format!("the four overrides should resolve: {error}"))?;

    for (path, name, derived_from) in [
        (paths.socket(), SOCKET_FILE, paths.runtime()),
        (paths.bookmarks(), BOOKMARKS_FILE, paths.data()),
        (paths.history(), HISTORY_FILE, paths.data()),
        (paths.session(), SESSION_FILE, paths.data()),
    ] {
        let expected = derived_from.join(name);
        if path != expected {
            return Err(format!(
                "{name} should be {}, it is {}",
                expected.display(),
                path.display()
            ));
        }
        if path.exists() {
            return Err(format!(
                "{} exists, and only its path was asked for",
                path.display()
            ));
        }
    }
    if root.exists() {
        return Err(format!(
            "resolving paths created {}, and it must create nothing",
            root.display()
        ));
    }
    Ok(())
}
