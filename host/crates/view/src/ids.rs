// navigisto-view -- the display contract every engine view implements.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The handles the display layer is keyed by.
//!
//! Three newtypes, because a view, a buffer and a frame serial are three different
//! kinds of identity and a tree that spelled all of them `u64` would let a caller
//! pass the wrong one without a compiler objection.
//!
//! [`ViewId`] is the host's handle for one engine view: minted where the view is
//! created, stable for the view's life, and never reused while the host runs.  The
//! IPC layer spells it to the core as an opaque string (README.org, Section 5.3),
//! which is why nothing outside this crate may do arithmetic on the number: a handle
//! is identity, not an index.
//!
//! [`BufferId`] is here for the same reason, and only for that reason: an engine
//! view is attached *for* a buffer, and the host records which one so that a crash
//! report can name it.  What a buffer *is* -- its modes, its history, whether it is
//! current -- is core state (README.org, invariant 4) and this crate knows none of
//! it.  The handle is a name the host can carry, not a model.

use std::fmt;

/// The host's handle for one engine view.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ViewId(u64);

impl ViewId {
    /// The handle for the view the host numbered `value`.
    #[must_use]
    pub const fn new(value: u64) -> Self {
        Self(value)
    }

    /// The number, for a log line or an IPC field that wants it.
    #[must_use]
    pub const fn get(self) -> u64 {
        self.0
    }
}

impl fmt::Display for ViewId {
    /// `view 3`, which is how a view id reads inside an error sentence.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "view {}", self.0)
    }
}

/// The core's handle for the buffer an engine view is showing.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct BufferId(u64);

impl BufferId {
    /// The handle for the buffer the core numbered `value`.
    #[must_use]
    pub const fn new(value: u64) -> Self {
        Self(value)
    }

    /// The number, for a log line or an IPC field that wants it.
    #[must_use]
    pub const fn get(self) -> u64 {
        self.0
    }
}

impl fmt::Display for BufferId {
    /// `buffer 2`, which is how a buffer id reads inside an error sentence.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "buffer {}", self.0)
    }
}

/// The engine's own counter for the frames it produced for one view.
///
/// It exists so that two presents of the same frame are recognisable as the same
/// picture, and so that a frame that arrives out of order is a fact a caller could
/// notice rather than a guess.  It is monotonic per view and has no meaning outside
/// the engine that minted it: this crate compares serials, it does not interpret
/// them.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct FrameSerial(u64);

impl FrameSerial {
    /// The serial `value`.
    #[must_use]
    pub const fn new(value: u64) -> Self {
        Self(value)
    }

    /// The number, for a log line or a test assertion.
    #[must_use]
    pub const fn get(self) -> u64 {
        self.0
    }

    /// The next serial.
    ///
    /// Saturating rather than wrapping: a view that produced a `u64::MAX` frames has
    /// run for longer than the machine will, and a serial that wrapped would make an
    /// old frame look new -- the one thing a serial may never do.
    #[must_use]
    pub const fn next(self) -> Self {
        Self(self.0.saturating_add(1))
    }
}

impl fmt::Display for FrameSerial {
    /// `frame 7`, which is how a serial reads inside a test's failure message.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "frame {}", self.0)
    }
}
