// navigisto-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! navigisto's one audited boundary to libguile (README.org, Section 16).
//!
//! # Why this crate exists
//!
//! navigisto's browser logic is Guile Scheme, and it runs in its own process,
//! not in the host (README.org, Section 3.2).  So this crate is *not* the path a
//! command takes: commands go over the socket that `protocol/` describes.  What
//! lives here is the other direction -- configuration tooling that has to read a
//! real module, tests that have to drive a real interpreter, and the embedding
//! the design holds open for later.  All three need the same thing: to call into
//! libguile from Rust without losing a value, a thread or an exception.
//!
//! The ten `~/Hacking` projects each grew that bridge separately, 450 to 530
//! lines apiece, and the places where the copies disagree are exactly the places
//! where the bugs are: a value stored in a struct without a root, an exception
//! escaping through a foreign frame, a list walked with no end, a string freed
//! with the wrong allocator, `#f` compared against a C zero, a public reference
//! called without checking it is a procedure.  README.org, Section 16 wrote those
//! bugs down as twelve rules.  This crate is the one implementation of them, and
//! every rule is answered by a named item here rather than by a habit.
//!
//! # The shape of the API
//!
//! - [`init`] starts Guile once, on the calling thread, and answers the one
//!   [`Runtime`] this process may have (rules 1, 10 and 11).
//! - A [`Runtime`] answers values three ways: as owned Rust data ([`Value`]),
//!   as a [`Root`] that keeps a value alive across calls, or as text and names.
//!   There is no way to get a bare Guile value out of it (rule 2).
//! - Every method converts with a walk that is bounded on the way in, on the way
//!   out, and in depth, and refuses a structure that points back at itself
//!   (rule 6).
//! - A [`Module`] resolves a module, checks a public reference with
//!   `scm_procedure_p`, and calls it with a bounded argument list (rule 4).
//! - Every call that can raise goes through `scm_internal_catch` and comes back
//!   as an [`Error`] naming the form, the exception key and Guile's own report
//!   of the message and its arguments (rule 3).
//!
//! # The safety story, in one paragraph
//!
//! `unsafe` is allowed in this crate and nowhere else in navigisto's Guile
//! direction.  It is confined to `src/sys.rs` -- the C signatures, the buffer the
//! C library frees, and the two `extern "C"` trampolines Guile calls back into --
//! plus the single `unsafe { sys::init() }` call in `runtime.rs`, which is where
//! the `AtomicBool` that makes starting the interpreter safe lives, and every
//! block carries a `SAFETY` comment naming the invariant that makes it sound.  Two
//! invariants carry the rest: an `Scm` can only be made by a libguile call, and
//! the only type that keeps one is [`Root`], whose `Drop` unprotects it exactly
//! once.  Everything above `sys` is safe Rust built on those two.
//!
//! # What this crate deliberately does not do
//!
//! - *Own the process's main loop.*  The host owns it, so the interpreter is
//!   started with `scm_init_guile` and not `scm_boot_guile`; the two are never
//!   mixed (rule 10).
//! - *Start a second interpreter to read a second module.*  A runtime belongs to
//!   the process; a second one is a bug, and [`init`] refuses it (rule 11).
//! - *Define procedures for Scheme to call.*  `scm_c_define_gsubr` plus
//!   `scm_c_export` (rule 12) is the Scheme-to-Rust direction, and there is no
//!   caller for it yet: the host does not serve Scheme callbacks until something
//!   needs them, and a callback that touched the window would also have to queue
//!   its work onto the host's loop, which is a host module's job and not a
//!   boundary's.  When it arrives it belongs in this crate, on top of the same
//!   catch and the same roots.
//! - *Read files.*  Loading a settings file is the config tooling's decision --
//!   hittir reads and evaluates rather than using `load`, because `load`'s
//!   compiled-copy cache decides freshness from a one-second timestamp -- so the
//!   boundary takes source, not a path.
//!
//! # Example
//!
//! The example is `no_run` on purpose: a doctest is compiled into libtest's
//! harness and run on a worker thread, and Guile is thread-affine (rule 1).  It
//! is compiled, so it cannot drift from the API; the properties it shows are
//! asserted in `tests/abi.rs`, which has its own `main` and one thread.
//!
//! ```no_run
//! use navigisto_guile_safe::{Value, init};
//!
//! # fn main() -> Result<(), navigisto_guile_safe::Error> {
//! let guile = init()?;                       // once, on this thread
//! let answer = guile.eval("(* 6 7)")?;       // a caught call, converted
//! assert_eq!(answer, Value::Integer(42));
//!
//! let core = guile.module("ice-9 popen")?;   // a module the image already has
//! let version = core.value("OPEN_READ")?;    // a public binding, as Rust data
//! # let _ = version;
//! # Ok(())
//! # }
//! ```

#![deny(missing_docs)]
#![deny(unsafe_op_in_unsafe_fn)]

pub mod error;
pub mod module;
pub mod runtime;
pub mod value;

mod sys;

pub use error::{Error, MAX_ARGUMENTS, MAX_DEPTH, MAX_ELEMENTS, MAX_FORM_CHARS};
pub use module::{Module, Procedure};
pub use runtime::{Root, Runtime, init, is_initialized};
pub use sys::SCM_BYTES;
pub use value::Value;

/// The Guile this crate was compiled against, as pkg-config reported it.
///
/// The boundary is pinned to one interpreter's ABI, so a bug report has to be
/// able to say which.  The value is written by `build.rs`, which is also where
/// the lookup lives, so this constant cannot disagree with the library that was
/// linked.
pub const GUILE_VERSION: &str = env!("NAVIGISTO_GUILE_VERSION");
