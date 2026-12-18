// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Bounded walks: a list, alist or vector is refused, never truncated or walked
//! forever.
//!
//! Configuration is user input (README.md, the guile-safe rules, rule 6), and two things
//! in Scheme have no natural end: a list longer than the machine can convert,
//! and a list that points back at itself.  `(set-cdr! (cddr x) x)` builds the
//! second one in one line, and a boundary that walks it hangs the process -- on
//! the host's thread, in the middle of a reload.  A cap alone would catch the
//! cycle *eventually*, which is why this crate does both: a hard cap of
//! [`MAX_ELEMENTS`] for width, a visited set for the cycle, so the refusal is a
//! named error and not a long wait.
//!
//! The property asserted here is "refused", not "refused quietly": a truncated
//! list is worse than an error, because a configuration that half-loaded looks
//! like a configuration that was read.
//!
//! Guile is global and thread-affine, so this binary has its own `main` and does
//! everything on one thread (README.md, the guile-safe rules, rule 1).

mod harness;

use anansi_guile_safe::{Error, MAX_ELEMENTS, Value, init};
use harness::{Cases, check, equal};
use std::time::Instant;

/// A proper list of `count` integers, built in Scheme.
fn counted_list(count: usize) -> String {
    format!("(let loop ((n {count}) (acc '())) (if (zero? n) acc (loop (- n 1) (cons n acc))))")
}

fn main() {
    let guile = match init() {
        Ok(runtime) => runtime,
        Err(error) => {
            println!("walk: Guile did not start: {error}");
            std::process::exit(1);
        }
    };

    let mut cases = Cases::new("walk");

    // -- the width cap -------------------------------------------------------
    cases.case("a 5000-element list is refused, not truncated", || {
        let long = guile
            .eval_rooted(&counted_list(5000))
            .expect("a long list is built");

        match guile.list(&long) {
            Err(Error::CapExceeded { what, cap }) => {
                equal("what was walked", "list", what);
                equal("the cap", MAX_ELEMENTS, cap);
                // Named, not a number a reader has to look up.
                check(
                    "the message states the cap",
                    Error::CapExceeded {
                        what: "list",
                        cap: MAX_ELEMENTS,
                    }
                    .to_string()
                    .contains("4096"),
                );
            }
            Ok(items) => panic!(
                "a 5000-element list should be refused, got {} items",
                items.len()
            ),
            Err(other) => panic!("expected the cap error, got {other:?}"),
        }

        // The conversion of the same value is refused the same way: the list is
        // one structure and one answer, whichever door it is asked through.
        check(
            "converting the same list is refused",
            matches!(
                guile.to_value(&long),
                Err(Error::CapExceeded {
                    what: "list",
                    cap: MAX_ELEMENTS
                })
            ),
        );
    });

    cases.case("a list under the cap converts exactly", || {
        let short = guile
            .eval_rooted(&counted_list(10))
            .expect("a short list is built");

        equal(
            "the values",
            Value::List((1..=10).map(Value::Integer).collect()),
            guile.to_value(&short).expect("a short list converts"),
        );
        equal(
            "the count",
            10usize,
            guile.list(&short).expect("a short list is walked").len(),
        );
    });

    // -- the cycle ----------------------------------------------------------
    cases.case("a circular list is refused, not walked forever", || {
        // Built through the boundary, with `set-cdr!`: three pairs, the last one
        // pointing back at the first.  Nothing in the value says it is circular.
        let circle = guile
            .eval_rooted("(let ((x (list 1 2 3))) (set-cdr! (cddr x) x) x)")
            .expect("a circular list is built");

        let started = Instant::now();
        let walked = guile.list(&circle);
        let elapsed = started.elapsed();

        check(
            &format!("refused: {walked:?}"),
            matches!(walked, Err(Error::Circular { what: "list" })),
        );
        // The refusal has to be immediate: a walk that notices the cycle only by
        // exhausting the cap is a walk that did 4096 steps to say the same
        // thing, and one that never notices never returns at all.  The bound is
        // generous on purpose -- it is here to catch a hang, not to measure.
        check(&format!("refused in {elapsed:?}"), elapsed.as_secs() < 5);
        check(
            "converting the same list is refused",
            matches!(
                guile.to_value(&circle),
                Err(Error::Circular { what: "list" })
            ),
        );
    });

    cases.case("a circular alist is refused too", || {
        let circle = guile
            .eval_rooted("(let ((x (list (cons 'a 1)))) (set-cdr! x x) x)")
            .expect("a circular alist is built");

        check(
            "the alist walk refuses it",
            matches!(guile.alist(&circle), Err(Error::Circular { what: "alist" })),
        );
    });

    // -- alists -------------------------------------------------------------
    cases.case(
        "an alist's keys normalise, whichever way they are spelled",
        || {
            let alist = guile
                .eval_rooted("'((name . \"x\") (\"count\" . 3))")
                .expect("an alist is built");
            let entries = guile.alist(&alist).expect("an alist is walked");
            let keys: Vec<&str> = entries.iter().map(|(key, _)| key.as_str()).collect();

            equal("the keys", vec!["name", "count"], keys);
            equal(
                "the first value",
                "x".to_owned(),
                guile
                    .text(&entries[0].1)
                    .expect("a string is read from the alist"),
            );
            equal(
                "the second value",
                Value::Integer(3),
                guile.to_value(&entries[1].1).expect("3 converts"),
            );
        },
    );

    cases.case("an alist with an unusable key is an error", || {
        let alist = guile.eval_rooted("'((42 . 1))").expect("an alist is built");

        match guile.alist(&alist) {
            Err(Error::NotOfShape { expected, found }) => {
                equal("what was needed", "a symbol or a string", expected);
                equal("what was found", "an exact integer", found);
            }
            other => panic!("expected a shape error, got {other:?}"),
        }
    });

    cases.case("an alist whose entry is not a pair is an error", || {
        let not_an_alist = guile.eval_rooted("'(1 2 3)").expect("a list is built");

        check(
            "the entry is refused",
            matches!(
                guile.alist(&not_an_alist),
                Err(Error::NotOfShape {
                    expected: "a pair (an alist entry)",
                    ..
                })
            ),
        );
    });

    // -- vectors ------------------------------------------------------------
    cases.case("a vector converts, and a huge one is refused", || {
        equal(
            "the vector",
            Value::Vector(vec![Value::Integer(1), Value::Integer(2)]),
            guile.eval("(vector 1 2)").expect("(vector 1 2) evaluates"),
        );

        let huge = guile
            .eval_rooted("(make-vector 5000 0)")
            .expect("a huge vector is built");

        check(
            "the vector is refused",
            matches!(
                guile.vector(&huge),
                Err(Error::CapExceeded {
                    what: "vector",
                    cap: MAX_ELEMENTS
                })
            ),
        );
        check(
            "converting it is refused",
            matches!(
                guile.to_value(&huge),
                Err(Error::CapExceeded {
                    what: "vector",
                    cap: MAX_ELEMENTS
                })
            ),
        );
    });

    // -- depth and shape ----------------------------------------------------
    cases.case(
        "a deeply nested structure is refused, not overflowed",
        || {
            // Five hundred levels of `list` around nothing. The conversion recurses,
            // so this is the case that would exhaust the Rust stack instead of
            // answering, if the depth were not bounded.
            let deep = guile
                .eval_rooted(
                    "(let loop ((n 500) (acc '())) (if (zero? n) acc (loop (- n 1) (list acc))))",
                )
                .expect("a deep structure is built");

            check(
                "the nesting is refused",
                matches!(guile.to_value(&deep), Err(Error::TooDeep { cap }) if cap == 64),
            );
        },
    );

    cases.case("an improper list is refused, not silently cut", || {
        let improper = guile
            .eval_rooted("'(1 2 . 3)")
            .expect("an improper list is built");

        match guile.to_value(&improper) {
            Err(Error::NotOfShape { expected, found }) => {
                equal("what was needed", "a proper list", expected);
                equal("what was found", "an exact integer", found);
            }
            other => panic!("expected a shape error, got {other:?}"),
        }
    });

    cases.case("the empty list is a list with no elements", || {
        let empty = guile.eval_rooted("'()").expect("'() evaluates");

        equal(
            "the value",
            Value::List(Vec::new()),
            guile.to_value(&empty).expect("'() converts"),
        );
        check(
            "the walk",
            guile.list(&empty).expect("'() walks").is_empty(),
        );
        check(
            "the alist walk",
            guile
                .alist(&empty)
                .expect("'() walks as an alist")
                .is_empty(),
        );
    });

    cases.finish()
}
