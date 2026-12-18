// anansi-platform-linux -- the process capability, proved against a real process.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `exec` half of README.md, the failure model, proved where it can be proved: in a
//! child process that is *replaced* (task M8-02).
//!
//! # Why this binary has its own `main` (`harness = false`)
//!
//! `exec` does not return.  A libtest case is a thread inside the test harness,
//! so a case that called `exec` would replace the *harness* -- and the verdict it
//! would have printed (`test ... ok`) would be the exec'd program's output
//! instead.  The check therefore has two halves in two processes: this binary, run
//! again as a child with a marker variable set, calls `exec` on a shell that exits
//! 7; the parent reads the child's exit status.
//!
//! The evidence is what the exit status says.  A wrapper that *waited* for the
//! shell would also exit 7, so the child prints nothing on the way out: the parent
//! asserts both that the status is the shell's 7 and that the child never reached
//! the sentence it would print had `exec` returned.  A replacement is silent
//! because the process is no longer this program.

use anansi_platform::Platform;
use anansi_platform_linux::LinuxPlatform;

/// The variable that tells the child it is the child.
const CHILD_MARKER: &str = "ANANSI_PLATFORM_PROCESS_TEST_CHILD";

/// The status the shell the child becomes exits with.
const BECOME_STATUS: i32 = 7;

fn main() {
    if std::env::var_os(CHILD_MARKER).is_some() {
        child();
        return;
    }

    let checks: [(&str, Check); 1] = [(
        "exec replaces the process, so the supervisor's pid is the core",
        the_child_becomes_the_program_it_execs,
    )];

    let mut failures = 0;
    for (name, check) in checks {
        match check() {
            Ok(()) => println!("ok   {name}"),
            Err(sentence) => {
                failures += 1;
                println!("FAIL {name}\n     {sentence}");
            }
        }
    }
    if failures > 0 {
        std::process::exit(1);
    }
    println!("all {} process checks held", checks.len());
}

/// One named scenario: a function that returns a sentence saying what went wrong,
/// or `Ok` when the scenario held.
type Check = fn() -> Result<(), String>;

/// The child's half: replace this process with a shell that exits
/// [`BECOME_STATUS`].  Reaching the line after `exec` is the failure.
fn child() {
    let command = std::process::Command::new("sh");
    let mut command = command;
    command.arg("-c").arg(format!("exit {BECOME_STATUS}"));
    let error = LinuxPlatform::new().exec(command);
    // Only reached when the replacement failed: say so, and say it on stdout so
    // the parent can tell a wrapper from a silence.
    println!("exec returned: {error}");
}

/// The parent's half: run the child and read what happened.
fn the_child_becomes_the_program_it_execs() -> Result<(), String> {
    let exe = std::env::current_exe()
        .map_err(|error| format!("this binary cannot name itself: {error}"))?;
    let output = std::process::Command::new(&exe)
        .env(CHILD_MARKER, "1")
        .output()
        .map_err(|error| format!("the child could not be started: {error}"))?;

    let stdout = String::from_utf8_lossy(&output.stdout);
    if stdout.contains("exec returned") {
        return Err(format!(
            "the child came back from exec, so the process was not replaced: {}",
            stdout.trim()
        ));
    }
    match output.status.code() {
        Some(code) if code == BECOME_STATUS => Ok(()),
        Some(code) => Err(format!(
            "the child exited {code} where the exec'd shell exits {BECOME_STATUS}"
        )),
        None => Err("the child was killed by a signal instead of exiting".to_owned()),
    }
}
