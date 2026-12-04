// navigisto-host -- the platform side of navigisto: window, views, input, IPC.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `navigisto-host` program.
//!
//! A skeleton: it says what it is and exits successfully.  It reads no
//! arguments, opens no window and speaks to nobody.  The real CLI -- `--version`,
//! `--engines`, `--doctor` -- is M0-09, and the window, the view backends, the
//! engine supervisor and the IPC server arrive with their own tasks (README.org,
//! Section 11).  Each of them is added to this program rather than replacing it,
//! which is why the one line below prints [`navigisto_host::NAME`] and
//! [`navigisto_host::version()`] instead of a string of its own: a test runs this
//! binary and compares, so the two cannot drift apart.

fn main() {
    println!("{} {}", navigisto_host::NAME, navigisto_host::version());
}
