// navigisto-host -- the launcher that starts the host and the core together.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `navigisto` program: the only process a user starts (README.org, Section
//! 3.2, and task M0-02 in Section 11).
//!
//! It is four lines of `main` on purpose.  Everything it does -- the runtime
//! directory, the token, the two children, the supervision loop, the socket it
//! removes on the way out, and the configuration flags -- is
//! [`navigisto_host::launcher`], where it can be read as one story and tested by
//! starting this binary for real; a binary that held the logic would be logic no
//! test could call.
//!
//! The command line begins with the configuration flags M3-04 documents:
//! `--config`, `--check-config`, `--print-config` and `--dump-default-config`.
//! `--version`, `--engines` and `--doctor` remain the host program's report,
//! because they describe the platform the host is attached to.

use std::process::ExitCode;

#[tokio::main]
async fn main() -> ExitCode {
    navigisto_host::launcher::run().await
}
