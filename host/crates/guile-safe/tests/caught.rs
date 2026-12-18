// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Caught exceptions: a Scheme exception becomes a `Result`, never a crash.
//!
//! `throw` in Guile is a `longjmp`.  If it travels through a Rust frame the
//! process is in undefined territory -- the frame's destructors do not run, and
//! anything that was borrowed across it is stale.  So the rule is not "handle
//! the error" but "the error never gets out": every call that can raise goes
//! through `scm_internal_catch`, and the exception becomes an [`Error::Raised`]
//! that names the form (README.md, the guile-safe rules, rule 3).
//!
//! The second half of the property is the one that is easy to miss: after a
//! caught exception the interpreter must be exactly as usable as before.  The
//! `parameterize` case below is what proves it -- a `parameterize` is a
//! `dynamic-wind`, so if the catch left Scheme's dynamic state half unwound, the
//! parameter would still read `inner` and the test would fail.  A bridge that
//! only checks "no crash" would pass with that bug.
//!
//! Guile is global and thread-affine, so this binary has its own `main` and does
//! everything on one thread (README.md, the guile-safe rules, rule 1).

mod harness;

use anansi_guile_safe::{Error, Value, init};
use harness::{Cases, check, equal};

fn main() {
    let guile = match init() {
        Ok(runtime) => runtime,
        Err(error) => {
            println!("caught: Guile did not start: {error}");
            std::process::exit(1);
        }
    };

    let mut cases = Cases::new("caught");

    cases.case("(error ...) arrives as an error naming the form", || {
        let source = "(error \"boom: ~a\" 42)";
        let raised = guile.eval(source);

        match raised {
            Err(Error::Raised { form, key, report }) => {
                // The form is what was being run, so a reader can find it in a
                // settings file.
                equal("the form it names", source.to_owned(), form);
                // The key is how Scheme spelled the exception.
                equal("the exception key", "misc-error".to_owned(), key);
                // The report is the message *and* its arguments: a message that
                // said only "it raised" would leave the user with nothing.
                check(
                    &format!("the report carries the message: {report}"),
                    report.contains("boom: ~a"),
                );
                check(
                    &format!("the report carries the irritant: {report}"),
                    report.contains("42"),
                );
            }
            other => panic!("expected a caught exception, got {other:?}"),
        }
    });

    cases.case(
        "the rendered error names the form and the arguments",
        || {
            // A caller that only prints the error -- a config checker does -- still
            // has to be able to say which form raised what.
            let rendered = guile
                .eval("(error \"boom: ~a\" 42)")
                .expect_err("(error ...) raises")
                .to_string();

            check(
                &format!("names the form: {rendered}"),
                rendered.contains("error"),
            );
            check(
                &format!("names the message: {rendered}"),
                rendered.contains("boom: ~a"),
            );
            check(
                &format!("names the argument: {rendered}"),
                rendered.contains("42"),
            );
            check(
                &format!("names the key: {rendered}"),
                rendered.contains("misc-error"),
            );
        },
    );

    cases.case("the interpreter keeps working after a raise", || {
        // Three calls in a row: raise, ordinary work, raise again. If the catch
        // leaked state, the second raise or the call between them would show it.
        for round in 0..3 {
            check(
                &format!("raise {round}"),
                guile.eval("(error \"round ~a\" 1)").is_err(),
            );
            equal(
                &format!("work after raise {round}"),
                Value::Integer(3),
                guile
                    .eval("(+ 1 2)")
                    .unwrap_or_else(|error| panic!("work after raise {round}: {error}")),
            );
        }
    });

    cases.case(
        "a raise does not leave Scheme's dynamic state unwound",
        || {
            // `parameterize` is a `dynamic-wind`: it restores the parameter on the
            // way out, however the body leaves. If the catch swallowed that
            // unwinding, this parameter would still read `inner` afterwards.
            guile
                .eval("(define catch-probe (make-parameter 'outer))")
                .expect("a parameter is defined");

            let raised = guile.eval("(parameterize ((catch-probe 'inner)) (error \"inside\"))");

            check("the parameterized body raises", raised.is_err());
            equal(
                "the parameter after the raise",
                Value::Symbol("outer".to_owned()),
                guile
                    .eval("(catch-probe)")
                    .expect("the parameter is still readable"),
            );
        },
    );

    cases.case(
        "a raise does not lose what the interpreter already knew",
        || {
            guile
                .eval("(define catch-survivor 7)")
                .expect("a definition is evaluated");

            check(
                "the raise happens",
                guile.eval("(error \"after the definition\")").is_err(),
            );
            equal(
                "the definition after the raise",
                Value::Integer(7),
                guile
                    .eval("catch-survivor")
                    .expect("the definition survived"),
            );
        },
    );

    cases.case("a raise inside a procedure call names that call", || {
        // The form here cannot be the procedure's source -- the boundary does
        // not have it -- so it names the call the boundary made.
        let car = guile
            .module("guile")
            .expect("(guile) resolves")
            .procedure("car")
            .expect("car is a procedure");
        let number = guile.to_scheme(&Value::Integer(1)).expect("1 is built");

        match car.call(&[&number]) {
            Err(Error::Raised { form, .. }) => {
                check(&format!("names the module: {form}"), form.contains("guile"));
                check(
                    &format!("names the procedure: {form}"),
                    form.contains("car"),
                );
            }
            other => panic!("expected a caught exception, got {other:?}"),
        }
    });

    cases.case("source that will not read is an error, not a crash", || {
        let raised = guile.eval("(let ((x 1)");

        match raised {
            Err(Error::Raised { report, .. }) => {
                check(&format!("says something: {report}"), !report.is_empty());
            }
            other => panic!("expected a caught read error, got {other:?}"),
        }
    });

    cases.case(
        "an exception whose key is not a symbol is still described",
        || {
            // `(throw 42 ...)` has no symbol key. A describer that called
            // `symbol->string` on it would raise *inside the handler*, where there is
            // nowhere for the exception to go: the interpreter would abort. The
            // describer is a Scheme procedure with its own `catch` for this reason.
            let raised = guile.eval("(throw 42 'not-a-condition)");

            match raised {
                Err(Error::Raised { report, key, .. }) => {
                    check(&format!("names the key: {key}"), !key.is_empty());
                    check(&format!("describes it: {report}"), !report.is_empty());
                }
                other => panic!("expected a caught throw, got {other:?}"),
            }

            // And the interpreter is still there afterwards, which is the whole
            // point of describing defensively.
            equal(
                "a call after the throw",
                Value::Integer(2),
                guile.eval("(+ 1 1)").expect("(+ 1 1) evaluates"),
            );
        },
    );

    cases.case("a very long message is described, not truncated", || {
        // The report is built from a 20 kB string: an implementation that wrote
        // into a fixed buffer would either truncate or overflow, and one that
        // raised while describing would lose the interpreter.
        let raised = guile.eval("(error (make-string 20000 #\\x))");

        match raised {
            Err(Error::Raised { report, .. }) => {
                check(
                    &format!("the report is {} characters", report.chars().count()),
                    report.chars().count() > 10_000,
                );
            }
            other => panic!("expected a caught exception, got {other:?}"),
        }
    });

    cases.finish()
}
