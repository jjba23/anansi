// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Symbols and strings: two values that may name the same thing, normalised at
//! the boundary and never confused with a third.
//!
//! A settings file spells a name two ways -- `'mode` and `"mode"` -- and both
//! mean the same name.  A boundary that accepted only one would make the
//! language pickier than Scheme; a boundary that accepted *anything* would let a
//! number become a name.  So [`Runtime::name`] takes a symbol or a string and
//! answers a `String`, and anything else is an error that says what it found
//! (README.md, the guile-safe rules, rule 8).
//!
//! The other half is rule 7: `#f` is not a name, not an absence and not a zero.
//! It is reported as the boolean `#f`, which is only possible because the
//! boundary holds the interpreter's own `#f` and compares its word.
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
            println!("symbol_string: Guile did not start: {error}");
            std::process::exit(1);
        }
    };

    let mut cases = Cases::new("symbol_string");

    cases.case(
        "a symbol and a string naming the same thing normalise alike",
        || {
            let symbol = guile.symbol("mode").expect("a symbol is built");
            let string = guile.string("mode").expect("a string is built");

            equal(
                "the symbol's name",
                "mode".to_owned(),
                guile.name(&symbol).expect("a symbol names"),
            );
            equal(
                "the string's name",
                "mode".to_owned(),
                guile.name(&string).expect("a string names"),
            );
            equal(
                "they name the same thing",
                guile.name(&symbol).expect("a symbol names"),
                guile.name(&string).expect("a string names"),
            );
        },
    );

    cases.case("a symbol and a string stay different values", || {
        // Normalising at the boundary does not mean forgetting which one it was:
        // a caller converting a value (rather than a name) sees the difference.
        equal(
            "the symbol",
            Value::Symbol("mode".to_owned()),
            guile
                .to_value(&guile.symbol("mode").expect("a symbol is built"))
                .expect("a symbol converts"),
        );
        equal(
            "the string",
            Value::Text("mode".to_owned()),
            guile
                .to_value(&guile.string("mode").expect("a string is built"))
                .expect("a string converts"),
        );
    });

    cases.case(
        "a name that is neither a symbol nor a string is a named error",
        || {
            for (source, found) in [
                ("42", "an exact integer"),
                ("4.5", "a number"),
                ("'()", "the empty list"),
                ("(list 1)", "a pair"),
                ("(vector 1)", "a vector"),
            ] {
                let value = guile
                    .eval_rooted(source)
                    .unwrap_or_else(|error| panic!("{source} evaluates: {error}"));

                match guile.name(&value) {
                    Err(Error::NotOfShape {
                        expected,
                        found: what,
                    }) => {
                        equal(
                            &format!("what {source} needed"),
                            "a symbol or a string",
                            expected,
                        );
                        equal(&format!("what {source} was"), found, what);
                    }
                    other => panic!("expected a shape error for {source}, got {other:?}"),
                }
            }
        },
    );

    cases.case("#f is a boolean, not a name and not a zero", || {
        // The interpreter's `#f`, compared by word: the report has to say
        // "the boolean #f" and not "an exact integer 0" (rule 7).
        let falsity = guile.eval_rooted("#f").expect("#f evaluates");

        match guile.name(&falsity) {
            Err(Error::NotOfShape { found, .. }) => {
                equal("what #f was", "the boolean #f", found);
            }
            other => panic!("expected a shape error for #f, got {other:?}"),
        }
    });

    cases.case(
        "a keyword is reported as a keyword, not called a symbol",
        || {
            // `#:mode` is not a symbol in Guile; a boundary that said "a symbol"
            // here would send a caller looking for a bug that is not there.
            let keyword = guile.eval_rooted("#:mode").expect("#:mode evaluates");

            match guile.name(&keyword) {
                Err(Error::NotOfShape { found, .. }) => {
                    equal("what #:mode was", "a keyword", found);
                }
                other => panic!("expected a shape error for #:mode, got {other:?}"),
            }
        },
    );

    cases.case("a non-ASCII name crosses as itself", || {
        // `scm_from_utf8_symboln`/`scm_from_utf8_stringn` take a length, so a
        // name is bytes of UTF-8 and not the process's locale. A locale-based
        // conversion would mangle this.
        let name = "λ-mode 日本語";

        equal(
            "the symbol's name",
            name.to_owned(),
            guile
                .name(&guile.symbol(name).expect("a symbol is built"))
                .expect("a symbol names"),
        );
        equal(
            "the string's name",
            name.to_owned(),
            guile
                .name(&guile.string(name).expect("a string is built"))
                .expect("a string names"),
        );
        equal(
            "the value",
            Value::Symbol(name.to_owned()),
            guile
                .to_value(&guile.symbol(name).expect("a symbol is built"))
                .expect("a symbol converts"),
        );
    });

    cases.case(
        "a name that Scheme would read differently is still one name",
        || {
            // A symbol whose name has spaces or parentheses cannot be read back as
            // source, which is exactly the case a boundary must carry without
            // re-reading it: the round trip is through `scm_from_utf8_symboln` and
            // `symbol->string`, never through `eval`.
            let name = "a name (with parens) and a \"quote\"";

            equal(
                "the name",
                name.to_owned(),
                guile
                    .name(&guile.symbol(name).expect("a symbol is built"))
                    .expect("a symbol names"),
            );
        },
    );

    cases.case("a name may contain any character, including a NUL", || {
        // Names cross as Scheme symbols and strings, which carry a length, so
        // there is no C-string rule to break here: a name with an interior NUL
        // is a name, and the boundary carries it (README.md, the guile-safe rules,
        // rule 9).
        let name = "a\0b";

        equal(
            "the name",
            name.to_owned(),
            guile
                .name(&guile.string(name).expect("a string is built"))
                .expect("a string names"),
        );

        // And a module name with a NUL is refused one way or the other rather
        // than being cut at the NUL and looked up as something else: the
        // interpreter either has no such module or raises while trying to load
        // it, and both arrive here as named errors.
        check(
            "a module name",
            matches!(
                guile.module("anansi\0config"),
                Err(Error::NoSuchModule { .. }) | Err(Error::Raised { .. })
            ),
        );
    });

    cases.case(
        "a name that is not in the module is an error, not a call",
        || {
            // Rule 4: the reference is looked up and then checked, so a name the
            // module does not export is an answer and not a sentinel that crashes
            // when it is called.  Guile raises for a binding that is not there, and
            // the raise is caught like any other; what matters is that the boundary
            // says so and the process keeps running.
            let guile_module = guile.module("guile").expect("(guile) resolves");

            check(
                "a missing binding",
                matches!(
                    guile_module.procedure("no-such-procedure-here"),
                    Err(Error::Raised { .. }) | Err(Error::NoPublicProcedure { .. })
                ),
            );
            equal(
                "the next call",
                Value::Integer(3),
                guile.eval("(+ 1 2)").expect("(+ 1 2) evaluates"),
            );
        },
    );

    cases.case(
        "a public binding that is not a procedure is named as such",
        || {
            // `(guile) EPERM` is a public constant: the reference exists, so only
            // the `scm_procedure_p` check stands between it and a call it could not
            // survive.
            let guile_module = guile.module("guile").expect("(guile) resolves");

            match guile_module.procedure("EPERM") {
                Err(Error::NoPublicProcedure { module, name }) => {
                    equal("the module", "guile".to_owned(), module);
                    equal("the name", "EPERM".to_owned(), name);
                }
                other => panic!("expected a non-procedure error, got {other:?}"),
            }

            // It is readable as a value, which is the other half of the same check.
            equal(
                "the constant",
                Value::Integer(1),
                guile_module.value("EPERM").expect("EPERM reads as a value"),
            );
        },
    );

    cases.case("a module that does not exist is an error", || {
        match guile.module("anansi no-such-module") {
            Err(Error::NoSuchModule { name }) => {
                equal("the name", "anansi no-such-module".to_owned(), name);
            }
            other => panic!("expected a missing-module error, got {other:?}"),
        }
    });

    cases.case("an alist's keys come out as names", || {
        // The name path is what alist keys go through, so both spellings work
        // there too and both come out as the same `String`.
        let alist = guile
            .eval_rooted("'((mode . 1) (\"mode\" . 2))")
            .expect("an alist is built");
        let entries = guile.alist(&alist).expect("an alist is walked");
        let keys: Vec<String> = entries.into_iter().map(|(key, _)| key).collect();

        equal("the keys", vec!["mode".to_owned(), "mode".to_owned()], keys);
    });

    cases.finish()
}
