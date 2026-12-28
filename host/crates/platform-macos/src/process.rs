// anansi-platform-macos -- the macOS implementation of the platform services.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Two process capabilities the launcher reaches an OS for: making this process
//! *become* the core, and hearing the session ask it to stop (README.md, the
//! platform model and tiers and the failure model; task M10-01).
//!
//! # `exec`: one process, not a wrapper
//!
//! The launcher's one-shot actions -- a crawl, a bookmark check, a history import
//! -- are started as *jobs*: the host's supervisor spawns them and cancels them by
//! signalling the process it started.  If the launcher merely waited beside the
//! core, that signal would reach a wrapper and the core would be left running, so
//! the launcher replaces itself instead ([`exec_command`]).  macOS has `execvp`
//! through the same `std::os::unix::process::CommandExt` Linux uses.
//!
//! # `stop_request`: the session asking, not this crate deciding
//!
//! A session ends when either child leaves or when the person asks (the failure
//! model): `SIGINT` and `SIGTERM` are the two ways a terminal and a service manager
//! ask on macOS too.  [`stop_request`] hands the caller a future that completes on
//! either, and the launcher awaits it beside the two children it is waiting for,
//! so one `select` decides what happened.
//!
//! The signals are registered with tokio's signal driver, which is why this crate
//! carries `tokio` at all: it is the only dependency that can install a signal
//! handler without `unsafe` code, and this crate forbids `unsafe`.  The driver
//! belongs to the runtime the caller is already running, so [`stop_request`] is
//! called from inside it, and this crate still starts no thread and owns no clock.

use std::io;

use anansi_platform::StopFuture;

/// Replace this process with `command`, returning the error that prevented it.
///
/// On success this function does not return: `exec` replaces the program image,
/// the process id is unchanged, and the exit status is the new program's.  The
/// error is the operating system's own, and a caller prints it -- it is a failure
/// of the replacement, never a normal outcome.
pub(crate) fn exec_command(mut command: std::process::Command) -> io::Error {
    // The one import in this module that names how the tier replaces a program
    // image; it is a method on `std::process::Command`, so it is brought into
    // scope here rather than at the top of a file that would then look as if the
    // rest of it depended on it.
    use std::os::unix::process::CommandExt as _;

    command.exec()
}

/// A future that completes when `SIGINT` or `SIGTERM` reaches this process.
///
/// The two listeners are created here, before the future is returned, so a caller
/// that cannot listen learns it from this call's `Err` and not from a future that
/// never resolves.  Registering takes effect immediately: a signal that arrives
/// after this call is delivered to the future, and one that arrived before it is
/// the shell's business.
///
/// # Errors
///
/// The operating system's error when a signal handler cannot be installed.
pub(crate) fn stop_request() -> io::Result<StopFuture> {
    use tokio::signal::unix::{SignalKind, signal};

    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    Ok(Box::pin(async move {
        tokio::select! {
            _ = terminate.recv() => {}
            _ = interrupt.recv() => {}
        }
    }))
}

#[cfg(test)]
mod tests {
    //! The stop request's own test: a real `SIGTERM`, sent to this process by a
    //! shell, completing the future the trait hands out.

    use std::time::Duration;

    use anansi_platform::Platform;

    use crate::MacOsPlatform;

    #[test]
    fn a_sigterm_completes_the_stop_request() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("a runtime with a signal driver");
        runtime.block_on(async {
            let stop = MacOsPlatform::new()
                .stop_request()
                .expect("a listener can be installed");
            // The shell's parent is this process, so `$PPID` is the pid to signal.
            // A shell and not a `kill` binary: `kill` is a builtin on some images
            // and a program on others, and `sh` is the one program every tier of
            // this build has.
            let sent = std::process::Command::new("sh")
                .arg("-c")
                .arg("kill -TERM \"$PPID\"")
                .status()
                .expect("a shell to send the signal with");
            assert!(sent.success(), "the signal was sent: {sent:?}");
            tokio::time::timeout(Duration::from_secs(10), stop)
                .await
                .expect("the stop request resolves when SIGTERM arrives");
        });
    }
}
