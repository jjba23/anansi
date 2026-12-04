// navigisto-window -- the browser window, in a process of its own.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The browser window, in a process of its own (ADR-043).
//!
//! It reads one [`WindowState`](navigisto_chrome::WindowState) per line from stdin and
//! draws it: the frame's panes and the chrome bar, GTK's window on GTK's main thread.  The
//! host starts it; a person never does.  `cargo build` puts it beside the host, which is
//! where the host looks for it.
//!
//! Everything it knows how to do is [`run_window_process`], which lives in the library so
//! that the *body* of the window can be read, documented and tested in one place; this
//! file is the `main` GTK requires to be the process's first thread.

fn main() -> std::process::ExitCode {
    navigisto_chrome::run_window_process()
}
