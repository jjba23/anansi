// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! A harness for test binaries that own a Guile interpreter.
//!
//! libtest runs every `#[test]` on a worker thread it spawns, and Guile is
//! thread-affine: an interpreter started on the main thread must be called from
//! the main thread, so a libtest binary either aborts or corrupts memory
//! (README.md, the guile-safe rules, rule 1).  Each test target here is declared with
//! `harness = false` and has its own `main`, which means one process, one main
//! thread and one interpreter.
//!
//! What this tiny harness adds on top of that:
//!
//! - a case that panics is *one* failed case, not a dead binary, so a broken
//!   property cannot hide the four that still hold;
//! - an assertion failure is printed with the case that made it, and the reason
//!   is kept for the summary;
//! - the summary is a count and an exit code, which is what CI reads.
//!
//! It is deliberately not a testing framework: a test binary that needs more
//! than "did these cases pass" should say so in a comment here rather than grow
//! one.

// Not every test binary uses every helper here, and a warning in a shared test
// module says nothing about the code under test.
#![allow(dead_code)]

use std::fmt::Debug;
use std::panic::{AssertUnwindSafe, catch_unwind};

/// The cases of one test binary, and what became of them.
pub struct Cases {
    name: &'static str,
    passed: usize,
    failed: Vec<(String, String)>,
    skipped: Vec<(String, String)>,
}

impl Cases {
    /// Start the cases of the binary called `name`.
    pub fn new(name: &'static str) -> Self {
        Self {
            name,
            passed: 0,
            failed: Vec::new(),
            skipped: Vec::new(),
        }
    }

    /// Run one case.  A panic counts as a failure and the next case still runs.
    pub fn case(&mut self, what: &str, body: impl FnOnce()) {
        // The body borrows the interpreter, which is not `UnwindSafe` by
        // declaration; the panic it might raise is a Rust assertion about a
        // value the boundary already converted, so unwinding here breaks no
        // invariant of Guile's.
        match catch_unwind(AssertUnwindSafe(body)) {
            Ok(()) => {
                self.passed += 1;
                println!("ok   {}: {what}", self.name);
            }
            Err(payload) => {
                let reason = panic_message(payload);

                println!("FAIL {}: {what}: {reason}", self.name);
                self.failed.push((what.to_owned(), reason));
            }
        }
    }

    /// Record a case that could not run, with the reason and not silently.
    ///
    /// README.md, the testing and CI chapter: a test that cannot run on a runner is skipped with
    /// a named reason, never passed quietly.
    pub fn skip(&mut self, what: &str, reason: &str) {
        println!("skip {}: {what}: {reason}", self.name);
        self.skipped.push((what.to_owned(), reason.to_owned()));
    }

    /// Print the summary and exit with the status CI reads.
    pub fn finish(self) -> ! {
        for (what, reason) in &self.failed {
            println!("FAILED {}: {what}: {reason}", self.name);
        }

        println!(
            "{}: {} passed, {} failed, {} skipped",
            self.name,
            self.passed,
            self.failed.len(),
            self.skipped.len()
        );

        std::process::exit(if self.failed.is_empty() { 0 } else { 1 });
    }
}

/// The message a panic carried, as text.
fn panic_message(payload: Box<dyn std::any::Any + Send>) -> String {
    if let Some(message) = payload.downcast_ref::<&str>() {
        return (*message).to_owned();
    }

    if let Some(message) = payload.downcast_ref::<String>() {
        return message.clone();
    }

    "panicked with a payload that is not text".to_owned()
}

/// Assert two values are equal, naming what was compared.
pub fn equal<T>(what: &str, expected: T, actual: T)
where
    T: PartialEq + Debug,
{
    if expected != actual {
        panic!("{what}: expected {expected:?}, got {actual:?}");
    }
}

/// Assert a condition, naming what was expected.
pub fn check(what: &str, condition: bool) {
    if !condition {
        panic!("{what}: expected this to hold");
    }
}
