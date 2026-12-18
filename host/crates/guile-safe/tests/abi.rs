// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The ABI: what crosses libguile's C boundary must arrive unchanged.
//!
//! # What "ABI" is being pinned here
//!
//! Two things, and neither is a Scheme semantic that a test of the *core*
//! language would cover:
//!
//! 1. *The representation.*  An `SCM` is one machine word -- `scm_unused_struct
//!    *` in Guile 3, the same size as `scm_t_bits`, which is `uintptr_t`.  The
//!    crate depends on that: `Root` is a handle around a pointer, the guard's
//!    whole job is to pass the same word back to `scm_gc_unprotect_object`, and
//!    `#t`/`#f` are recognised by comparing that word rather than by a
//!    truthiness test.  If the size ever changed, every one of those becomes a
//!    lie that the type system cannot catch.
//! 2. *The conversions.*  That `scm_from_int64`/`scm_to_int64` are exact over
//!    the whole `i64` range rather than over C `long`, that a string converts
//!    with a length so an interior NUL survives and a multi-byte character is
//!    one character to Scheme, that a symbol this crate builds from a Rust
//!    `&str` is the symbol Scheme interns, and that `#t`, `#f` and `'()` are
//!    three different words.
//!
//! A size assertion belongs *here*, in the ABI test, and not in a behaviour
//! test: it is not about what the interpreter computes, it is about the promise
//! the `unsafe` code in `src/sys.rs` is written against.  It is the one
//! assertion here that would still be worth running if every other case in the
//! crate were deleted.
//!
//! A wrong-typed argument is the other half of the same property: the ABI is
//! only crossed correctly if a value of the wrong shape is *refused* at the
//! boundary.  A wrong type that reached libguile unchecked would be a crash on
//! whatever thread asked, so "an error, not a crash" is an assertion about the
//! representation being handled, not about Scheme's error messages.
//!
//! Guile is global and thread-affine, so this binary has its own `main` and does
//! everything on one thread (README.md, the guile-safe rules, rule 1).

mod harness;

use anansi_guile_safe::{Error, GUILE_VERSION, SCM_BYTES, Value, init, is_initialized};
use harness::{Cases, check, equal};
use std::mem::size_of;

fn main() {
    let guile = match init() {
        Ok(runtime) => runtime,
        Err(error) => {
            println!("abi: Guile did not start: {error}");
            std::process::exit(1);
        }
    };

    let mut cases = Cases::new("abi");

    // -- the representation --------------------------------------------------
    cases.case("a value is one machine word", || {
        // `scm_t_bits` is `uintptr_t`; an `SCM` is that word.  Everything the
        // guard type does -- protect, unprotect, compare for `#f` -- follows
        // from this one size.
        equal("SCM_BYTES", size_of::<usize>(), SCM_BYTES);
        equal("SCM_BYTES over a pointer", size_of::<*mut ()>(), SCM_BYTES);
    });

    cases.case("the interpreter is Guile 3", || {
        check(
            &format!("GUILE_VERSION is {GUILE_VERSION}"),
            GUILE_VERSION.starts_with("3."),
        );
        check("and it is initialised", is_initialized());
    });

    // -- integers ------------------------------------------------------------
    cases.case("an integer evaluates to the same integer", || {
        equal(
            "(* 6 7)",
            Value::Integer(42),
            guile.eval("(* 6 7)").expect("(* 6 7) evaluates"),
        );
    });

    cases.case("an integer crosses the whole i64 range", || {
        // `scm_to_int64` is a promise the crate relies on: a boundary that used
        // `scm_to_long`/`scm_to_int` would pass on this machine and fail on a
        // 32-bit one, silently.
        for number in [0i64, 1, -1, 1 << 53, (1 << 53) + 1, i64::MIN, i64::MAX] {
            let value = Value::Integer(number);
            let rooted = guile.to_scheme(&value).expect("an integer is built");

            equal(
                &format!("{number} round trip"),
                Value::Integer(number),
                guile.to_value(&rooted).expect("an integer is read"),
            );
        }
    });

    cases.case("an integer is exact, and a real is not", || {
        // The exact/inexact distinction is what tells `Integer` from `Real`; a
        // bridge that read every number as a double would lose it.
        equal(
            "(exact? 42)",
            Value::Bool(true),
            guile.eval("(exact? 42)").expect("exact? evaluates"),
        );
        equal(
            "(exact? 4.5)",
            Value::Bool(false),
            guile.eval("(exact? 4.5)").expect("exact? evaluates"),
        );
        equal(
            "4.5",
            Value::Real(4.5),
            guile.eval("4.5").expect("4.5 evaluates"),
        );
    });

    // -- strings -------------------------------------------------------------
    cases.case(
        "a string crosses with its length, not its first NUL",
        || {
            // `scm_from_utf8_stringn`/`scm_to_utf8_stringn` take and answer a
            // length.  A NUL-terminated conversion would cut this string at the
            // interior NUL, which is the bug README.md, the guile-safe rules, rule 9 names.
            // The length is asked of the interpreter, through a procedure call, so
            // the Scheme side of the crossing is asserted and not just the Rust one.
            let text = "before\0after".to_owned();
            let rooted = guile
                .to_scheme(&Value::Text(text.clone()))
                .expect("a string is built");
            let length = guile
                .module("guile")
                .expect("(guile) resolves")
                .procedure("string-length")
                .expect("string-length is a procedure")
                .call(&[&rooted])
                .expect("string-length answers");

            equal(
                "the text, including the NUL",
                text,
                guile.text(&rooted).expect("a string is read"),
            );
            equal(
                "the Scheme length",
                Value::Integer(12),
                guile.to_value(&length).expect("a length is read"),
            );
        },
    );

    cases.case("a multi-byte string is one character per character", || {
        // The locale API would answer bytes here and characters to Scheme; the
        // UTF-8 API is what makes the two agree.
        let text = "日本語 and é".to_owned();
        let rooted = guile
            .to_scheme(&Value::Text(text.clone()))
            .expect("a string is built");

        equal(
            "the text",
            text,
            guile.text(&rooted).expect("a string is read"),
        );
        equal(
            "(string-length \"日本語\")",
            Value::Integer(3),
            guile
                .eval("(string-length \"日本語\")")
                .expect("string-length evaluates"),
        );
    });

    // -- symbols -------------------------------------------------------------
    cases.case("a symbol round trips as a symbol", || {
        let rooted = guile
            .to_scheme(&Value::Symbol("mode".to_owned()))
            .expect("a symbol is built");

        equal(
            "the symbol",
            Value::Symbol("mode".to_owned()),
            guile.to_value(&rooted).expect("a symbol is read"),
        );
    });

    cases.case("a symbol built from Rust is the one Scheme interns", || {
        // Two ways of writing `mode` have to be the same symbol, or a config
        // file's `'mode` and the host's `"mode"` would be different names.
        let built = guile
            .to_scheme(&Value::Symbol("mode".to_owned()))
            .expect("a symbol is built");
        let interned = guile
            .eval_rooted("(string->symbol \"mode\")")
            .expect("string->symbol evaluates");

        equal(
            "(eq? (string->symbol \"mode\") 'mode)",
            Value::Bool(true),
            guile
                .eval("(eq? (string->symbol \"mode\") 'mode)")
                .expect("eq? evaluates"),
        );
        equal(
            "the same value twice",
            guile.to_value(&interned).expect("a symbol is read"),
            guile.to_value(&built).expect("a symbol is read"),
        );
    });

    // -- booleans ------------------------------------------------------------
    cases.case("#t and #f are the interpreter's own", || {
        equal(
            "#t",
            Value::Bool(true),
            guile.eval("#t").expect("#t evaluates"),
        );
        equal(
            "#f",
            Value::Bool(false),
            guile.eval("#f").expect("#f evaluates"),
        );
        equal(
            "(eq? #f #f)",
            Value::Bool(true),
            guile.eval("(eq? #f #f)").expect("eq? evaluates"),
        );
    });

    cases.case("#f is not zero, and not the empty list", || {
        // The cached `#f` is compared by word.  These are four different words,
        // which is the whole of README.md, the guile-safe rules, rule 7.
        let falsity = guile.eval_rooted("(not #t)").expect("#f evaluates");
        let nil = guile.eval_rooted("'()").expect("'() evaluates");
        let zero = guile.eval_rooted("0").expect("0 evaluates");

        check("#f is #f", guile.is_false_value(&falsity));
        check("'() is not #f", !guile.is_false_value(&nil));
        check("0 is not #f", !guile.is_false_value(&zero));
        equal(
            "'()",
            Value::List(Vec::new()),
            guile.to_value(&nil).expect("'() converts"),
        );
        equal(
            "0",
            Value::Integer(0),
            guile.to_value(&zero).expect("0 converts"),
        );
        equal(
            "(if '() 'true 'false)",
            Value::Symbol("true".to_owned()),
            guile.eval("(if '() 'true 'false)").expect("if evaluates"),
        );
    });

    // -- structures ----------------------------------------------------------
    cases.case("a list and a vector round trip", || {
        let list = Value::List(vec![
            Value::Integer(1),
            Value::Text("two".to_owned()),
            Value::Bool(false),
        ]);
        let vector = Value::Vector(vec![Value::Integer(1), Value::Symbol("two".to_owned())]);

        for value in [list, vector] {
            let rooted = guile.to_scheme(&value).expect("a structure is built");

            equal(
                &format!("{} round trip", value.shape()),
                value.clone(),
                guile.to_value(&rooted).expect("a structure is read"),
            );
        }
    });

    cases.case("a number it cannot carry is named, not truncated", || {
        // An exact integer past `i64` and a complex number have no `Value`
        // variant: the boundary says which they are instead of wrapping, rounding
        // or dropping them.
        for (source, shape) in [
            ("(expt 2 200)", "an exact integer too large for 64 bits"),
            ("(make-rectangular 1 2)", "a complex number"),
            ("(lambda (x) x)", "a value this crate does not convert"),
        ] {
            match guile.eval(source) {
                Ok(Value::Other(found)) => equal(&format!("what {source} is"), shape, found),
                other => panic!("expected an unsupported value for {source}, got {other:?}"),
            }
        }
    });

    cases.case(
        "a call converts both ways, with no arguments or several",
        || {
            let append = guile
                .module("guile")
                .expect("(guile) resolves")
                .procedure("string-append")
                .expect("string-append is a procedure");

            equal("the procedure's name", "string-append", append.name());
            equal("its module", "guile", append.module());
            equal(
                "two arguments",
                Value::Text("ab".to_owned()),
                append
                    .call_values(&[Value::Text("a".to_owned()), Value::Text("b".to_owned())])
                    .expect("string-append answers"),
            );

            let module_name = guile
                .module("ice-9 popen")
                .map(|module| module.name().to_owned());
            // `(ice-9 popen)` is a module the interpreter ships; if this build does
            // not have it, the name handling is still exercised by the case above.
            if let Ok(name) = module_name {
                equal("the module's name", "ice-9 popen".to_owned(), name);
            }

            let list = guile
                .module("guile")
                .expect("(guile) resolves")
                .procedure("list")
                .expect("list is a procedure");

            equal(
                "no arguments",
                Value::List(Vec::new()),
                list.call0().expect("list answers"),
            );
        },
    );

    // -- wrong shapes --------------------------------------------------------
    cases.case("a wrong-typed argument is an error, not a crash", || {
        // `car` needs a pair.  The boundary hands libguile a string, libguile
        // raises, the catch turns it into an error, and the process is still
        // running afterwards -- which is the property, because the alternative
        // is a `longjmp` through a Rust frame.
        let car = guile
            .module("guile")
            .expect("(guile) resolves")
            .procedure("car")
            .expect("car is a procedure");
        let not_a_pair = guile.string("not a pair").expect("a string is built");

        match car.call(&[&not_a_pair]) {
            Err(Error::Raised { key, .. }) => {
                equal("the exception key", "wrong-type-arg".to_owned(), key);
            }
            other => panic!("expected a caught exception, got {other:?}"),
        }

        // The interpreter is still usable, which it would not be if the
        // exception had escaped.
        equal(
            "the next call",
            Value::Integer(3),
            guile.eval("(+ 1 2)").expect("(+ 1 2) evaluates"),
        );
    });

    cases.case(
        "the wrong number of arguments is an error, not a crash",
        || {
            let car = guile
                .module("guile")
                .expect("(guile) resolves")
                .procedure("car")
                .expect("car is a procedure");
            let one = guile.to_scheme(&Value::Integer(1)).expect("1 is built");
            let two = guile.to_scheme(&Value::Integer(2)).expect("2 is built");

            check(
                "a call with too many arguments is refused",
                matches!(car.call(&[&one, &two]), Err(Error::Raised { .. })),
            );
            equal(
                "the next call",
                Value::Integer(3),
                guile.eval("(+ 1 2)").expect("(+ 1 2) evaluates"),
            );
        },
    );

    // -- thread affinity -----------------------------------------------------
    cases.case("a second init, and init from a worker, are refused", || {
        match init() {
            Err(Error::AlreadyInitialized) => {}
            other => panic!("a second init on the owning thread should say so, got {other:?}"),
        }

        // A worker cannot even name the runtime -- `Runtime` holds a pointer
        // into the interpreter, so it is not `Send`.  A free `init()` is what a
        // worker *can* call, and the interpreter's thread rule has to be the
        // answer rather than a second interpreter.
        let worker = std::thread::spawn(|| init().map(|_| ()))
            .join()
            .expect("the worker thread does not panic");

        match worker {
            Err(Error::WrongThread) => {}
            other => panic!("a worker should be refused, got {other:?}"),
        }
    });

    cases.finish()
}
