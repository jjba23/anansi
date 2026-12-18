// anansi-view-frame -- a screencast that cannot be opened refuses by name.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The `frame` backend's one failure at the door: a screen it cannot write is a named
//! refusal, not a panic and not a silence (README.md, the testing and CI chapter: a clear error instead of
//! a silent degradation; invariant 6: capabilities, not assumptions).
//!
//! A headless run's surface is a file, so the first thing that can go wrong is the file.
//! [`Screencast::create`] answers a `std::io::Result` whose message names the path it could
//! not open, because "cannot write the screencast /nonexistent-directory/x.log: No such file
//! or directory" is a bug report a person can act on and "the frame backend failed" is not.
//! A caller that ignored the answer would get a surface that presents nothing; nothing here
//! panics, and no display, engine or toolkit is involved.

use std::io::ErrorKind;

use anansi_view_frame::Screencast;

#[test]
fn a_screencast_that_cannot_be_opened_names_the_path_instead_of_panicking() {
    let path = "/nonexistent-directory/x.log";
    let error =
        Screencast::create(path).expect_err("a directory that is not there cannot be written");

    assert_eq!(
        error.kind(),
        ErrorKind::NotFound,
        "the filesystem's own kind is preserved, so a caller can tell a missing directory \
         from a full disk: {error}"
    );
    assert!(
        error.to_string().contains(path),
        "the refusal must carry the path it could not open, got {error:?}"
    );
    assert!(
        error.to_string().to_lowercase().contains("screencast"),
        "the refusal must name what it was trying to do, got {error:?}"
    );
}
