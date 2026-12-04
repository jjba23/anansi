// navigisto-host -- the platform side of navigisto: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `navigisto-host` program.
//!
//! Two modes, decided by the environment and by nothing else, because the real
//! CLI (`--version`, `--engines`, `--doctor`) is M0-09 and a flag invented now
//! would be a flag to un-invent:
//!
//! - *Serve mode.*  When the launcher has set `NAVIGISTO_IPC_SOCKET` and
//!   `NAVIGISTO_IPC_TOKEN`, this program is the IPC server the core connects to
//!   ([`navigisto_host::serve`]).  It binds the socket, serves one core
//!   connection, and exits 0 once the core has asked to quit and been answered.
//! - *A plain run.*  With neither variable set it says what it is and exits
//!   successfully, which is what a bare `navigisto-host` does and what lets the
//!   workspace's first test keep working before anything is wired up.
//!
//! A *half*-set environment is neither of those: it is a launcher that got its
//! own contract wrong, so it is reported as such (one sentence, non-zero exit)
//! rather than papered over by picking a mode.
//!
//! `#[tokio::main]` is enough for both modes today.  Where the async runtime
//! lives once there is a GTK main loop beside it is M0-05's and M0-08's problem,
//! and guessing at the answer here would only constrain them.

use std::process::ExitCode;

use navigisto_host::cli;
use navigisto_host::serve::{self, HostError, Start};
use navigisto_ipc::Served;

#[tokio::main]
async fn main() -> ExitCode {
    // The flags come first: someone asking `--doctor` wants the report, not a
    // session, even when a launcher's environment happens to be in reach.
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    match cli::parse(&arguments) {
        Err(error) => {
            eprintln!("{}: {error}", navigisto_host::NAME);
            return ExitCode::FAILURE;
        }
        Ok(Some(mode)) => return cli::run(mode),
        Ok(None) => {}
    }
    match serve::start_from_env() {
        Start::Skeleton => {
            // The one line a plain run prints: the name and version of the
            // library, so that a test can compare the two instead of keeping a
            // copy of either.
            println!("{} {}", navigisto_host::NAME, navigisto_host::version());
            ExitCode::SUCCESS
        }
        Start::Misconfigured(error) => {
            eprintln!("{}: {error}", navigisto_host::NAME);
            ExitCode::FAILURE
        }
        Start::Serve(endpoint) => match serve::run(&endpoint).await {
            Ok(served) => ended(served),
            Err(error) => failed(&error),
        },
    }
}

/// The exit code a finished session gives the process.
///
/// `quit` is a clean end.  A core that closed the socket without quitting is one
/// that went away, and the host has nothing left to serve: the session is over
/// and this process did not fail, so it says so on stderr and exits 0 -- the
/// launcher's policy (README.org, Section 6.5) is what decides whether another
/// core follows.  A core that had to be disconnected for breaking the protocol
/// is a failure of *this* session and exits non-zero, with the reason named.
fn ended(served: Served) -> ExitCode {
    match served {
        Served::Quit => ExitCode::SUCCESS,
        Served::Disconnected => {
            eprintln!(
                "{}: the core closed the connection without quitting",
                navigisto_host::NAME
            );
            ExitCode::SUCCESS
        }
        Served::Rejected { reason } => {
            eprintln!("{}: disconnected the core: {reason}", navigisto_host::NAME);
            ExitCode::FAILURE
        }
    }
}

/// One sentence about why serving failed, and a non-zero code.
fn failed(error: &HostError) -> ExitCode {
    eprintln!("{}: {error}", navigisto_host::NAME);
    ExitCode::FAILURE
}
