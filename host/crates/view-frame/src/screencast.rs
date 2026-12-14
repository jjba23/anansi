// anansi-view-frame -- the serialised-screen display backend.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The serialised screen: one line per presented frame, in a file.
//!
//! A backend with no window still has to *present* something, and the honest something is
//! the presentation itself: which view, which frame serial, how large the frame is in
//! device pixels, where it was drawn in logical points, and at what scale.  That is
//! exactly [`Presented`], and [`Presented`] already has a [`std::fmt::Display`]
//! implementation for a report line -- so this surface writes that value's own spelling,
//! one line per present, and the artifact of a headless run is readable by a person with
//! `cat` and comparable by a test with `==`.
//!
//! # Why a file, and why buffered
//!
//! The frame path of a CI or SSH session has nobody watching it: the stream is kept so that
//! a failed run has a trace of what was presented, and a trace is a file.  It is buffered
//! because a frame loop must not pay a syscall per line to write a record nobody reads
//! while the run is in progress; [`Screencast::flush`] is what puts the lines on disk, and
//! a dropped surface flushes what `std::io::BufWriter` holds.
//!
//! # A failure is named, and it is not raised into the frame loop
//!
//! Two failures are possible and they are handled differently, because they happen at
//! different times:
//!
//! - *the file cannot be opened*: that is [`Screencast::create`]'s, which answers
//!   `std::io::Result` with an error that names the path.  A missing frame backend -- a
//!   runtime directory that does not exist, a read-only disk -- is a named refusal and not a
//!   crash, and it happens before a single frame is presented.
//! - *a write fails later*: a [`Surface`] cannot report it, because
//!   [`Surface::present`] returns nothing on purpose (a
//!   surface is acquired before it is presented into, so the frame loop has no error path).
//!   So the first failure is kept, the surface stops writing, and [`Screencast::flush`]
//!   hands it to whoever is finishing the run -- once, with the path in the sentence, instead
//!   of a panic inside a present or an error nobody reads.

use std::fmt;
use std::fs::File;
use std::io::{BufWriter, Error, Write};
use std::path::{Path, PathBuf};

use anansi_view::{Presented, Surface};

/// A surface that writes one line per presented frame into a file.
///
/// The line is [`Presented`]'s own [`std::fmt::Display`] spelling, so a reader sees
/// `view 1 frame 2 1280x720 at 0,0 640x360 1x`: the view, the frame's serial, the frame's
/// size in device pixels, the rectangle in logical points and the scale.  Nothing is
/// invented here and nothing is summarised: a line is the presentation, and the file is the
/// screen.
#[derive(Debug)]
pub struct Screencast {
    path: PathBuf,
    lines: BufWriter<File>,
    written: usize,
    failure: Option<Error>,
}

impl Screencast {
    /// Open `path` and start a screencast into it.
    ///
    /// An existing file is truncated: a screencast is one run's screen and not an append
    /// log, so a second run of a test cannot read the first run's lines by accident.  The
    /// parent directory is *not* created -- a runtime directory this program was told about
    /// and that is not there is the caller's mistake, and it is reported as one, naming the
    /// path in the error.
    ///
    /// # Errors
    ///
    /// The `std::io::Error` the filesystem gives, with the path in its message: a
    /// [`std::io::ErrorKind::NotFound`] for a missing directory, a
    /// [`std::io::ErrorKind::PermissionDenied`] for a file this process may not write, and
    /// so on.  The kind is the filesystem's; only the sentence is this crate's.
    pub fn create(path: impl AsRef<Path>) -> std::io::Result<Self> {
        let path = path.as_ref();
        let file = File::create(path).map_err(|error| named(path, error))?;
        Ok(Self {
            path: path.to_path_buf(),
            lines: BufWriter::new(file),
            written: 0,
            failure: None,
        })
    }

    /// The file this screencast writes into.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// How many lines this surface accepted.
    ///
    /// "Accepted" and not "on disk": the file is buffered, so a caller that wants the count
    /// to be a fact about the file calls [`Screencast::flush`] first.  A line that could not
    /// be written is not counted, and it is the one [`Screencast::failure`] reports.
    #[must_use]
    pub fn written(&self) -> usize {
        self.written
    }

    /// The first write that failed, already carrying the path, or `None`.
    ///
    /// It is a value and not a `Result` because a present cannot carry one: a surface is
    /// acquired before it is presented into, so the frame loop has no per-frame error path
    /// and the failure is reported once -- here, and in [`Screencast::flush`] -- to the
    /// caller that owns the run.
    #[must_use]
    pub fn failure(&self) -> Option<&Error> {
        self.failure.as_ref()
    }

    /// Put the lines on disk and answer whether the whole screencast was written.
    ///
    /// # Errors
    ///
    /// The first failure of either half: the flush's own [`std::io::Error`], or the write
    /// that failed earlier and was kept.  Both name the path.
    pub fn flush(&mut self) -> std::io::Result<()> {
        self.lines
            .flush()
            .map_err(|error| named(&self.path, error))?;
        match &self.failure {
            // The stored error is already named, so it is handed back as it was kept
            // instead of being wrapped in a second sentence about the same path.
            Some(error) => Err(Error::new(error.kind(), error.to_string())),
            None => Ok(()),
        }
    }
}

impl Surface for Screencast {
    /// Write `presentation` as one line, or keep the failure and stop writing.
    ///
    /// After a failure this does nothing: a surface that could not write line 400 cannot
    /// write line 401 either, and retrying per frame would turn one disk-full into a
    /// thousand identical errors and a frame loop that looks slow for no visible reason.
    fn present(&mut self, presentation: &Presented) {
        if self.failure.is_some() {
            return;
        }
        match writeln!(self.lines, "{presentation}") {
            Ok(()) => self.written += 1,
            Err(error) => self.failure = Some(named(&self.path, error)),
        }
    }
}

impl fmt::Display for Screencast {
    /// The path and how many lines were accepted, which is what "which screencast?" asks.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            formatter,
            "{} ({} lines)",
            self.path.display(),
            self.written
        )
    }
}

/// The filesystem's error, with the path this crate was writing to in the sentence.
///
/// Every error this module produces goes through here, so a report says *which* file could
/// not be written instead of "permission denied" beside a run with twenty files in it.  The
/// kind is preserved: a caller that wants to distinguish a missing directory from a full
/// disk still can.
fn named(path: &Path, error: Error) -> Error {
    Error::new(
        error.kind(),
        format!("cannot write the screencast {}: {error}", path.display()),
    )
}
