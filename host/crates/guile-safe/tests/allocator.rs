// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Allocator discipline: a buffer is freed exactly once, by the allocator that
//! made it.
//!
//! Two allocators meet at this boundary (README.md, the guile-safe rules, rule 5):
//!
//! - *Rust to Scheme.*  [`Runtime::string`](anansi_guile_safe::Runtime::string)
//!   hands a `&str` to `scm_from_utf8_stringn`, which copies the bytes into
//!   Guile's heap.  The copy belongs to Guile's collector; the Rust string stays
//!   the caller's and is freed by Rust's allocator.  Nothing changes hands.
//! - *Scheme to Rust.*  [`Runtime::text`](anansi_guile_safe::Runtime::text)
//!   asks `scm_to_utf8_stringn` for a buffer, which libguile allocates with
//!   `scm_malloc` -- the C library's `malloc` in Guile 3.  That buffer is **not**
//!   a Scheme value and the collector will never free it, so the crate frees it
//!   with the C library's `free`, through the `Buffer` type in `src/sys.rs`,
//!   whose `Drop` is the only place it can happen.  `g_free` (GLib) and Rust's
//!   `dealloc` are both wrong here, and both are the kind of wrong that works
//!   until it does not.
//!
//! # What this test can prove, and what it cannot
//!
//! It repeats the round trip a few thousand times and asserts that resident
//! memory does not grow with the number of round trips.  That catches:
//!
//! - *a double free or a mismatched free*: glibc aborts the process on a double
//!   free, so the binary would die with a signal and print no summary instead of
//!   printing one;
//! - *a leak*: a 4 KiB buffer that is never freed, a few thousand times, is
//!   about 8 MiB of resident memory, which is far outside the noise this test
//!   allows.
//!
//! It cannot prove the *identity* of the allocator in the abstract: a mismatched
//! free that happened to be harmless on this libc would be invisible to a memory
//! measurement.  What it proves is the observable half -- freed exactly once, and
//! by something that agrees with the allocator that produced the pointer.  The
//! other half is in the type system: `Buffer` has no public constructor and no
//! `free` method, so the only thing that can happen to the pointer is its `Drop`.
//!
//! Guile is global and thread-affine, so this binary has its own `main` and does
//! everything on one thread (README.md, the guile-safe rules, rule 1).

mod harness;

use anansi_guile_safe::{Value, init};
use harness::{Cases, check, equal};

/// The number of round trips the memory measurement covers.
///
/// With a 4 KiB payload, one leaked buffer per round trip is 8 MiB, while the
/// same loop with correct frees keeps the process where it was.
const ROUND_TRIPS: usize = 2000;

/// How much resident memory the loop is allowed to add.
///
/// The allocators reuse the chunks they free, so the honest answer is "nothing
/// that grows with the count"; this bound is loose enough that a page of
/// collector bookkeeping or a growth of the interpreter's own heap does not fail
/// the test, and tight enough that one leaked 4 KiB buffer per iteration does.
const TOLERATED_GROWTH_BYTES: u64 = 4 * 1024 * 1024;

/// Resident memory, as the kernel reports it.
///
/// Read from `/proc/self/status` at run time, not behind an OS conditional: on a
/// kernel without it this answers `None` and the case is skipped with a named
/// reason (README.md, the testing and CI chapter) rather than passed quietly.
fn resident_bytes() -> Option<u64> {
    let status = std::fs::read_to_string("/proc/self/status").ok()?;

    for line in status.lines() {
        let Some(rest) = line.strip_prefix("VmRSS:") else {
            continue;
        };

        let kilobytes = rest.trim().trim_end_matches("kB").trim();

        return kilobytes.parse::<u64>().ok().map(|value| value * 1024);
    }

    None
}

/// A 4 KiB string that is not ASCII, so a byte-for-byte conversion is visible
/// and a locale-dependent one is not silently "fine".
fn payload() -> String {
    let unit = "héllo→";
    let repeats = 4096usize.div_ceil(unit.len());

    unit.repeat(repeats)
}

fn main() {
    let guile = match init() {
        Ok(runtime) => runtime,
        Err(error) => {
            println!("allocator: Guile did not start: {error}");
            std::process::exit(1);
        }
    };

    let mut cases = Cases::new("allocator");

    cases.case(
        "a string crosses the boundary and comes back intact",
        || {
            // The correctness half: whatever the allocators do, the bytes must not
            // change.
            let text = payload();
            let rooted = guile
                .to_scheme(&Value::Text(text.clone()))
                .expect("a string is built");

            for round in 0..8 {
                equal(
                    &format!("round trip {round}"),
                    text.clone(),
                    guile.text(&rooted).expect("a string is read"),
                );
            }
        },
    );

    if resident_bytes().is_some() {
        cases.case("the round trip is stable over a few thousand trips", || {
            let text = payload();

            // Warm up: the first trips are where glibc grows its heap and where
            // the interpreter's own heap reaches its working size.  Measuring
            // from before those would measure startup, not the loop.
            for _ in 0..200 {
                let rooted = guile
                    .to_scheme(&Value::Text(text.clone()))
                    .expect("a string is built");

                let _ = guile.text(&rooted).expect("a string is read");
            }

            guile.collect_garbage().expect("a collection runs");

            let before = resident_bytes().expect("resident memory is readable");

            for round in 0..ROUND_TRIPS {
                let rooted = guile
                    .to_scheme(&Value::Text(text.clone()))
                    .expect("a string is built");
                let read = guile.text(&rooted).expect("a string is read");

                if read != text {
                    panic!("round trip {round} changed the text");
                }
            }

            guile.collect_garbage().expect("a collection runs");

            let after = resident_bytes().expect("resident memory is readable");
            let growth = after.saturating_sub(before);

            println!(
                "     {ROUND_TRIPS} round trips of {} bytes: resident memory \
                 {before} -> {after} bytes (+{growth}), tolerated +{TOLERATED_GROWTH_BYTES}",
                text.len()
            );

            // The number is printed either way, so a failure says how far off it
            // was and a pass says what "stable" meant this time.
            check(
                &format!("resident memory grew by {growth} bytes"),
                growth <= TOLERATED_GROWTH_BYTES,
            );
        });
    } else {
        cases.skip(
            "the round trip is stable over a few thousand trips",
            "no /proc/self/status: resident memory cannot be measured here",
        );
    }

    cases.case(
        "reading the same rooted string many times frees every buffer",
        || {
            // The narrow form of the same property: one Scheme string, five thousand
            // reads, each of which allocates a buffer on the C side and frees it
            // here.  A buffer freed twice would abort the process inside this loop.
            let text = payload();
            let rooted = guile
                .to_scheme(&Value::Text(text.clone()))
                .expect("a string is built");
            let mut lengths = std::collections::HashSet::new();

            for _ in 0..5000 {
                lengths.insert(guile.text(&rooted).expect("a string is read").len());
            }

            equal("one length, five thousand times", 1usize, lengths.len());
            equal(
                "the length",
                text.len(),
                *lengths.iter().next().expect("one length"),
            );
        },
    );

    cases.case("a string the interpreter made is read the same way", || {
        // The buffer comes from a value the interpreter built rather than from
        // one this crate protected: the allocator pair does not care who made
        // the string.
        let expected = Value::Text("hello from Scheme".to_owned());

        for _ in 0..2000 {
            let value = guile
                .eval("(string-append \"hello\" \" from \" \"Scheme\")")
                .expect("the form evaluates");

            equal(
                "the value the interpreter made",
                expected.clone(),
                value.clone(),
            );

            let rooted = guile.to_scheme(&value).expect("a string is built");

            equal(
                "the text read back",
                "hello from Scheme".to_owned(),
                guile.text(&rooted).expect("a string is read"),
            );
        }
    });

    cases.finish()
}
