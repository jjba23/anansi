// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The interpreter, its guard, and the conversions across it.
//!
//! A [`Runtime`] is the only thing in anansi that may talk to Guile.  It is
//! created once, by [`init`], on the thread that will own the interpreter for
//! the rest of the process's life, and every method on it checks that it is
//! still on that thread before it calls anything (README.md, the guile-safe rules,
//! rule 1).  A value that must outlive a call is held in a [`Root`], which
//! protects it with `scm_gc_protect_object` and unprotects it exactly once when
//! it is dropped (rule 2).  Everything else is converted to owned Rust data
//! immediately, in a walk that is bounded in width, depth and structure
//! (rule 6).
//!
//! # Why `scm_init_guile` and not `scm_boot_guile`
//!
//! `scm_boot_guile` hands the process's main loop to Guile: it takes `argc` and
//! `argv`, runs a callback, and returns only when Guile's loop is done.  A
//! browser owns its loop -- the window, the engine and the event source are the
//! host's -- so the host calls `scm_init_guile`, which starts the interpreter on
//! the calling thread and returns, leaving the loop where it belongs
//! (README.md, the guile-safe rules, rule 10).  Picking one style and never mixing is the
//! rule; this crate picks this one and says so once.
//!
//! # What happens on a second call, and from another thread
//!
//! [`init`] is guarded by an [`AtomicBool`] because Guile is global: starting it
//! twice corrupts the interpreter, and starting it on a second thread makes
//! every value in this process suspect.  A second call from the owning thread
//! answers [`Error::AlreadyInitialized`]; a call from any other thread answers
//! [`Error::WrongThread`].  Neither retries, neither panics, and neither leaves
//! half an interpreter behind: the claim is made before `scm_init_guile` runs,
//! so a failed start leaves Guile's "already started" state honest -- the
//! process keeps running, and the boundary keeps refusing.
//!
//! A method called from the wrong thread is refused the same way.  This is a
//! runtime check and not a compile-time one because a thread's identity is not
//! part of a Rust type; what the type system does guarantee is that a `Runtime`
//! and the `Root`s that came from it can never be *sent* to another thread in the
//! first place, because every one of them holds a raw pointer.  The `abi` test
//! binary asserts the other half of that statement: a free [`init`] called from a
//! spawned thread is refused with [`Error::WrongThread`].

use std::collections::HashSet;
use std::fmt;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::{self, ThreadId};

use crate::error::{Error, MAX_DEPTH, MAX_ELEMENTS, MAX_FORM_CHARS};
use crate::module::Module;
use crate::sys::{self, Scm};
use crate::value::Value;

/// Whether this process has claimed Guile.
///
/// It is set *before* the interpreter starts, so that two threads cannot both
/// decide to start it; see the module documentation for what that means when a
/// start fails.
static STARTED: AtomicBool = AtomicBool::new(false);

/// The thread that claimed Guile, for telling "twice" from "from a worker".
static OWNER: OnceLock<ThreadId> = OnceLock::new();

/// Whether Guile has been claimed in this process.
///
/// `true` means [`init`] ran here -- successfully, or far enough that Guile
/// cannot be started again.  It is the answer to "is this process a Guile
/// process", which is what config tooling and tests ask before deciding whether
/// to try.
pub fn is_initialized() -> bool {
    STARTED.load(Ordering::SeqCst)
}

/// Start Guile on this thread and return the one runtime this process may have.
///
/// Call this once, from the thread that will own the interpreter.  Everything
/// after it goes through the returned [`Runtime`], which is not `Send`: the
/// interpreter's lifetime is the process's, its thread is this one, and there is
/// no second chance (README.md, the guile-safe rules, rules 1, 10 and 11).
///
/// Dropping the returned runtime unprotects the values it cached.  It does not
/// shut Guile down -- libguile has no supported way to do that, and a process
/// that started it is a Guile process until it exits.
///
/// # Errors
///
/// [`Error::AlreadyInitialized`] on the second call in one process,
/// [`Error::WrongThread`] from a thread that does not own the interpreter, and
/// [`Error::Startup`] when the interpreter started but the values this crate
/// caches for it could not be built.
pub fn init() -> Result<Runtime, Error> {
    let here = thread::current().id();

    if STARTED.swap(true, Ordering::SeqCst) {
        return Err(match OWNER.get() {
            Some(owner) if *owner == here => Error::AlreadyInitialized,
            _ => Error::WrongThread,
        });
    }

    let _ = OWNER.set(here);

    Runtime::start(here)
}

/// A Scheme value kept alive across calls.
///
/// This is the only type in anansi that holds a Guile value, and the only way
/// to get one is to be handed it by the boundary: there is no public
/// constructor, no `Clone`, and no accessor that answers a raw value
/// (README.md, the guile-safe rules, rule 2).  It protects the value in Guile's root set
/// when it is made and unprotects it in `Drop` -- exactly once, because `Drop`
/// runs exactly once -- so the collector cannot free it while it is held, and
/// the root set cannot grow by accident.
///
/// A `Root` is not `Send` and not `Sync`: it holds a pointer into a particular
/// interpreter on a particular thread.
pub struct Root {
    value: Scm,
}

impl Root {
    /// Protect `value`, which must come from this process's interpreter.
    pub(crate) fn new(value: Scm) -> Self {
        sys::protect(value);

        Self { value }
    }

    /// The value, for the FFI.  Never public: an `Scm` outside this crate would
    /// be a value nothing keeps alive.
    pub(crate) fn value(&self) -> Scm {
        self.value
    }
}

impl Drop for Root {
    fn drop(&mut self) {
        sys::unprotect(self.value);
    }
}

impl fmt::Debug for Root {
    /// Deliberately uninformative: printing a rooted value would mean running
    /// Scheme from `Debug`, which can raise, and a debug implementation that can
    /// raise is worse than one that says nothing.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("Root(<a Scheme value held by the boundary>)")
    }
}

/// The one Guile interpreter this process may have.
///
/// Every method checks the calling thread first and either converts a value to
/// owned data or hands back a [`Root`].  There is no method that answers a bare
/// Guile value, because a bare value is a value nothing keeps alive.
///
/// See the module documentation for why there is exactly one of these and why it
/// cannot be sent between threads.
pub struct Runtime {
    thread: ThreadId,
    /// The interpreter's `#t`.
    ///
    /// Held as a root, not as a `bool`, so that "the same value Scheme means by
    /// `#t`" is a fact this crate can compare instead of assume: `#f` is
    /// recognised by comparing the word the interpreter gave us, never by
    /// comparing a C integer to zero (README.md, the guile-safe rules, rule 7).
    truth: Root,
    /// The interpreter's `#f`.
    falsity: Root,
    /// The interpreter's `'()`.
    nil: Root,
    /// The interpreter's unspecified value, which is what a definition and a
    /// `set!` answer.
    unspecified: Root,
    /// `(lambda (key args) ...)`, which turns a caught exception into the key and
    /// the report an error message quotes.
    describe: Root,
    /// `(lambda (value) (symbol? value))`.
    ///
    /// Guile exports `scm_is_symbol` only as a header macro, so the question is
    /// asked of the interpreter instead of reimplementing its tag encoding.
    symbol_p: Root,
}

impl fmt::Debug for Runtime {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("Runtime(<this process's Guile interpreter>)")
    }
}

impl Runtime {
    /// Start the interpreter and cache the values the boundary needs.
    fn start(thread: ThreadId) -> Result<Self, Error> {
        // SAFETY: `init` claimed the process with the atomic above, so this runs
        // exactly once, on this thread, before any other libguile call.
        unsafe { sys::init() };

        // Bootstrap.  A catch handler has to answer Guile with a value, and the
        // interpreter's own `#f` is the value that means "nothing", so the first
        // two values cannot themselves be caught.  They are literals: nothing in
        // `#f` or `#t` can raise, and every call after this pair goes through
        // `guarded`.
        let falsity = Root::new(sys::eval("#f"));
        let truth = Root::new(sys::eval("#t"));

        let literal = |source: &str, form: &str| -> Result<Root, Error> {
            let answer = sys::guarded(
                form,
                sys::Call::Eval(source.to_owned()),
                truth.value(),
                falsity.value(),
                None,
            )?;

            Ok(Root::new(answer.value))
        };

        let nil = literal("'()", "'()").map_err(|error| Error::Startup {
            reason: error.to_string(),
        })?;
        let unspecified = literal("(if #f #f)", "(if #f #f)").map_err(|error| Error::Startup {
            reason: error.to_string(),
        })?;

        // The describer.  Its own `catch` is what keeps the handler it is called
        // from from raising: inside a handler an exception has nowhere to go.
        // `print-exception` is the interpreter's own printer, so a caught error
        // reads the way a REPL would print it, arguments and all.
        const DESCRIBE: &str = concat!(
            "(lambda (key args)",
            " (cons (catch #t",
            " (lambda () (call-with-output-string (lambda (port) (write key port))))",
            " (lambda ignored \"unknown\"))",
            " (catch #t",
            " (lambda () (call-with-output-string",
            " (lambda (port) (print-exception port #f key args))))",
            " (lambda ignored \"an exception that could not be described\"))))"
        );
        let describe =
            literal(DESCRIBE, "the boundary's exception describer").map_err(|error| {
                Error::Startup {
                    reason: error.to_string(),
                }
            })?;

        // Guile exposes `symbol?` to C only as a macro over its tag bits, so the
        // boundary asks the interpreter.  Reading the tags here would pin an
        // internal representation that Guile is free to change.
        let symbol_p =
            literal("(lambda (value) (symbol? value))", "(symbol? value)").map_err(|error| {
                Error::Startup {
                    reason: error.to_string(),
                }
            })?;

        Ok(Self {
            thread,
            truth,
            falsity,
            nil,
            unspecified,
            describe,
            symbol_p,
        })
    }

    /// Refuse to run Guile anywhere but the thread that owns it.
    pub(crate) fn ensure_thread(&self) -> Result<(), Error> {
        if thread::current().id() == self.thread {
            Ok(())
        } else {
            Err(Error::WrongThread)
        }
    }

    /// Run one raising call, with a catch installed around it.
    pub(crate) fn catch(&self, form: &str, call: sys::Call) -> Result<Scm, Error> {
        self.guard(form, call).map(|answer| answer.value)
    }

    /// Run one raising call and keep everything it answered.
    fn guard(&self, form: &str, call: sys::Call) -> Result<sys::Answer, Error> {
        self.ensure_thread()?;

        sys::guarded(
            form,
            call,
            self.truth.value(),
            self.falsity.value(),
            Some(self.describe.value()),
        )
    }

    /// One Scheme string as owned Rust text.
    ///
    /// `scm_to_utf8_stringn` is one of the calls that can raise -- a string the
    /// interpreter cannot encode has no UTF-8 bytes -- so it runs inside the
    /// catch like any other, which is why the conversion is a [`sys::Call`] and
    /// not a helper called from Rust's side of the boundary.
    fn text_of(&self, value: Scm) -> Result<String, Error> {
        let answer = self.guard("(string->utf8 value)", sys::Call::ToText(value))?;

        answer.text.ok_or(Error::NotUtf8)
    }

    /// Whether `value` is the interpreter's `#f`, by word.
    pub(crate) fn is_false(&self, value: Scm) -> bool {
        value.bits() == self.falsity.value().bits()
    }

    /// Whether `value` is anything but the interpreter's `#f`.
    ///
    /// This is Scheme's own rule: only `#f` is false, so a predicate's answer is
    /// read by comparing its word (README.md, the guile-safe rules, rule 7).
    pub(crate) fn is_true(&self, value: Scm) -> bool {
        !self.is_false(value)
    }

    /// `value` is the interpreter's `#f`.
    ///
    /// The public form of the check above: a caller holding a [`Root`] asks
    /// whether it is false, and no other value -- not `0`, not `'()`, not the
    /// empty string -- is ever confused with it.
    pub fn is_false_value(&self, value: &Root) -> bool {
        self.is_false(value.value())
    }

    /// Whether `value` is the interpreter's `'()`.
    fn is_nil(&self, value: Scm) -> bool {
        value.bits() == self.nil.value().bits()
    }

    /// Whether `value` is the unspecified value.
    fn is_unspecified(&self, value: Scm) -> bool {
        value.bits() == self.unspecified.value().bits()
    }

    /// Evaluate Scheme source and convert the answer to owned Rust data.
    ///
    /// The source is evaluated in the interpreter's current module.  A raise is
    /// an [`Error::Raised`] naming this form, never a panic and never an unwind
    /// (README.md, the guile-safe rules, rule 3).
    pub fn eval(&self, source: &str) -> Result<Value, Error> {
        let value = self.eval_rooted(source)?;

        self.to_value(&value)
    }

    /// Evaluate Scheme source and hold the answer in a [`Root`].
    ///
    /// For a form whose answer is a structure the caller wants to keep -- or to
    /// look at with an explicit walk, so that a refusal names the walk that
    /// refused it.
    ///
    /// The source is UTF-8 because it is a `&str`, and it stays UTF-8 through
    /// the interpreter's reader whatever the process's locale is: the source is
    /// turned into a Scheme string with the UTF-8 API before it is read
    /// (README.md, the guile-safe rules, rule 9).
    pub fn eval_rooted(&self, source: &str) -> Result<Root, Error> {
        self.ensure_thread()?;

        let form = form_of(source);
        let value = self.catch(&form, sys::Call::Eval(source.to_owned()))?;

        Ok(Root::new(value))
    }

    /// A Scheme value as owned Rust data.
    ///
    /// The whole conversion is bounded: at most [`MAX_ELEMENTS`] elements per
    /// list, alist or vector, at most [`MAX_DEPTH`] levels of nesting, and a
    /// structure that points back at itself is refused instead of walked
    /// (README.md, the guile-safe rules, rule 6).
    pub fn to_value(&self, value: &Root) -> Result<Value, Error> {
        self.ensure_thread()?;

        self.value_of(value.value(), 0)
    }

    /// Owned Rust data as a Scheme value, held in a [`Root`].
    ///
    /// This is the Rust-to-Scheme direction: every string is copied into
    /// Guile's heap (`scm_from_utf8_stringn`), so the Rust value stays the
    /// caller's and Guile's copy is the collector's (README.md, the guile-safe rules,
    /// rules 5 and 9).
    pub fn to_scheme(&self, value: &Value) -> Result<Root, Error> {
        self.ensure_thread()?;

        self.scheme_of(value, 0)
    }

    /// A Scheme string as UTF-8.
    ///
    /// The buffer Guile allocates is freed exactly once, by the C library's
    /// `free`, when the copy is made: the allocator question is answered by the
    /// type that holds the buffer, not by a comment here (rule 5).
    pub fn text(&self, value: &Root) -> Result<String, Error> {
        self.ensure_thread()?;

        let raw = value.value();

        if !sys::is_string(raw) {
            return Err(self.not_of_shape("a string", raw));
        }

        self.text_of(raw)
    }

    /// A Rust string as a Scheme string.
    ///
    /// An interior NUL is carried, not truncated: the conversion passes a length
    /// with the bytes (rule 9).
    pub fn string(&self, text: &str) -> Result<Root, Error> {
        self.ensure_thread()?;

        Ok(Root::new(sys::from_utf8(text)))
    }

    /// A name as text: a symbol or a string, either one.
    ///
    /// Configuration spells names both ways -- `'mode` and `"mode"` -- and the
    /// boundary normalises both to the same `String`, so nothing downstream has
    /// to know which one the file used (README.md, the guile-safe rules, rule 8).  Any
    /// other value is an [`Error::NotOfShape`] that says what it found.
    pub fn name(&self, value: &Root) -> Result<String, Error> {
        self.ensure_thread()?;

        self.name_of(value.value())
    }

    /// A name as a Scheme symbol, interned by the interpreter.
    ///
    /// The other half of [`Runtime::name`]: a name that came from Rust goes back
    /// to Scheme as a symbol, which is what mode and command names are there.
    pub fn symbol(&self, name: &str) -> Result<Root, Error> {
        self.ensure_thread()?;

        Ok(Root::new(sys::from_utf8_symbol(name)))
    }

    /// The elements of a proper list.
    ///
    /// Refused, not truncated, when the list is longer than [`MAX_ELEMENTS`],
    /// and refused when it points back at itself.  Each element is returned
    /// rooted, so the caller may keep it, convert it or drop it independently.
    pub fn list(&self, value: &Root) -> Result<Vec<Root>, Error> {
        self.ensure_thread()?;

        let head = value.value();

        if self.is_nil(head) {
            return Ok(Vec::new());
        }

        if !sys::is_pair(head) {
            return Err(self.not_of_shape("a proper list", head));
        }

        let mut items = Vec::new();

        self.spine(head, "list", |element| {
            items.push(Root::new(element));

            Ok(())
        })?;

        Ok(items)
    }

    /// The entries of an association list, with each key normalised to text.
    ///
    /// An alist is a list of pairs; a key is a symbol or a string (rule 8) and
    /// any other key is a named error rather than a silently skipped entry.
    pub fn alist(&self, value: &Root) -> Result<Vec<(String, Root)>, Error> {
        self.ensure_thread()?;

        let head = value.value();

        if self.is_nil(head) {
            return Ok(Vec::new());
        }

        if !sys::is_pair(head) {
            return Err(self.not_of_shape("an alist", head));
        }

        let mut entries = Vec::new();

        self.spine(head, "alist", |entry| {
            if !sys::is_pair(entry) {
                return Err(self.not_of_shape("a pair (an alist entry)", entry));
            }

            let key = self.name_of(sys::car(entry))?;

            entries.push((key, Root::new(sys::cdr(entry))));

            Ok(())
        })?;

        Ok(entries)
    }

    /// The elements of a vector.
    ///
    /// A vector is not a chain, so it cannot be circular; its length is still
    /// bounded, because it is user input like everything else here.
    pub fn vector(&self, value: &Root) -> Result<Vec<Root>, Error> {
        self.ensure_thread()?;

        let raw = value.value();

        if !sys::is_vector(raw) {
            return Err(self.not_of_shape("a vector", raw));
        }

        let length = sys::vector_length(raw);

        if length > MAX_ELEMENTS {
            return Err(Error::CapExceeded {
                what: "vector",
                cap: MAX_ELEMENTS,
            });
        }

        let mut items = Vec::with_capacity(length);

        for index in 0..length {
            items.push(Root::new(sys::vector_ref(raw, index)));
        }

        Ok(items)
    }

    /// Resolve a module by name, e.g. `"anansi config"`.
    ///
    /// The module has to have been loaded already: `scm_c_resolve_module` looks
    /// in the interpreter's module table, it does not read a file.
    pub fn module(&self, name: &str) -> Result<Module<'_>, Error> {
        Module::resolve(self, name)
    }

    /// Run the collector now.
    ///
    /// Nothing in the boundary needs this -- Guile collects when it wants to --
    /// but a caller measuring what a conversion costs needs a defined point to
    /// measure at, and a test that asserts memory behaviour needs one too.
    pub fn collect_garbage(&self) -> Result<(), Error> {
        self.ensure_thread()?;

        sys::collect();

        Ok(())
    }

    /// A description of a value's shape, for an error message.
    fn not_of_shape(&self, expected: &'static str, value: Scm) -> Error {
        Error::NotOfShape {
            expected,
            found: self.shape(value),
        }
    }

    /// What a value is, in words.
    ///
    /// The cheap predicates come first; a symbol can only be recognised by
    /// asking the interpreter, so that question is last and its own failure is
    /// reported as an unsupported value rather than becoming the error.
    fn shape(&self, value: Scm) -> &'static str {
        if self.is_false(value) {
            "the boolean #f"
        } else if sys::is_bool(value) {
            "the boolean #t"
        } else if self.is_nil(value) {
            "the empty list"
        } else if self.is_unspecified(value) {
            "the unspecified value"
        } else if sys::is_string(value) {
            "a string"
        } else if sys::is_pair(value) {
            "a pair"
        } else if sys::is_vector(value) {
            "a vector"
        } else if sys::is_exact_integer(value) {
            "an exact integer"
        } else if sys::is_number(value) {
            "a number"
        } else if sys::is_keyword(value) {
            "a keyword"
        } else if matches!(self.is_symbol(value), Ok(true)) {
            "a symbol"
        } else {
            "a value this crate does not convert"
        }
    }

    /// Whether a value is a symbol, asked of the interpreter.
    fn is_symbol(&self, value: Scm) -> Result<bool, Error> {
        let symbol_p = self.symbol_p.value();
        let answer = self.catch(
            "(symbol? value)",
            sys::Call::CallN {
                procedure: symbol_p,
                // The element is a stack local of this call, so the collector
                // sees it; nothing else keeps it alive, and nothing else needs
                // to, because the array is only read here.
                arguments: vec![value],
            },
        )?;

        Ok(self.is_true(answer))
    }

    /// A name as text, from a raw value inside the boundary.
    fn name_of(&self, value: Scm) -> Result<String, Error> {
        if sys::is_string(value) {
            return self.text_of(value);
        }

        if self.is_symbol(value)? {
            return self.text_of(sys::symbol_to_string(value));
        }

        Err(self.not_of_shape("a symbol or a string", value))
    }

    /// Walk a list's spine, bounded in width and refusing a cycle.
    ///
    /// The visit closure runs while `head` and the cursor are live stack locals,
    /// which is what keeps every element the walk has not reached yet alive: the
    /// collector scans the stack.  The set of visited addresses is a set of
    /// `usize`, not of values, because nothing here may hold a value the walk
    /// has finished with.
    fn spine(
        &self,
        head: Scm,
        what: &'static str,
        mut visit: impl FnMut(Scm) -> Result<(), Error>,
    ) -> Result<(), Error> {
        let mut cursor = head;
        let mut visited: HashSet<usize> = HashSet::new();
        let mut count = 0usize;

        loop {
            if self.is_nil(cursor) {
                return Ok(());
            }

            if !sys::is_pair(cursor) {
                return Err(self.not_of_shape("a proper list", cursor));
            }

            if count >= MAX_ELEMENTS {
                return Err(Error::CapExceeded {
                    what,
                    cap: MAX_ELEMENTS,
                });
            }

            if !visited.insert(cursor.bits()) {
                return Err(Error::Circular { what });
            }

            visit(sys::car(cursor))?;

            cursor = sys::cdr(cursor);
            count += 1;
        }
    }

    /// Convert one Scheme value, at `depth` levels into a structure.
    fn value_of(&self, value: Scm, depth: usize) -> Result<Value, Error> {
        if depth > MAX_DEPTH {
            return Err(Error::TooDeep { cap: MAX_DEPTH });
        }

        if self.is_false(value) {
            return Ok(Value::Bool(false));
        }

        if sys::is_bool(value) {
            return Ok(Value::Bool(true));
        }

        if sys::is_string(value) {
            return self.text_of(value).map(Value::Text);
        }

        // Exact integers are read only when they fit: `scm_to_int64` raises for
        // one that does not, and a raise here would be outside a catch.  An
        // exact integer that does not fit is refused rather than rounded into a
        // real, because a silent 2^200 -> 1.6e60 is a wrong answer that looks
        // like a right one.
        if sys::is_exact_integer(value) {
            if sys::is_signed_integer(value, i64::MIN, i64::MAX) {
                return Ok(Value::Integer(sys::to_int64(value)));
            }

            return Ok(Value::Other("an exact integer too large for 64 bits"));
        }

        // An inexact real is a double already; an exact rational is not, and
        // rounding 1/3 to 0.333 is the same silent loss the line above refuses.
        if sys::is_number(value) && sys::is_real(value) {
            if sys::is_exact(value) {
                return Ok(Value::Other("an exact rational number"));
            }

            return Ok(Value::Real(sys::to_double(value)));
        }

        if self.is_symbol(value)? {
            return self
                .text_of(sys::symbol_to_string(value))
                .map(Value::Symbol);
        }

        if self.is_nil(value) {
            return Ok(Value::List(Vec::new()));
        }

        if sys::is_vector(value) {
            let length = sys::vector_length(value);

            if length > MAX_ELEMENTS {
                return Err(Error::CapExceeded {
                    what: "vector",
                    cap: MAX_ELEMENTS,
                });
            }

            let mut items = Vec::with_capacity(length);

            for index in 0..length {
                items.push(self.value_of(sys::vector_ref(value, index), depth + 1)?);
            }

            return Ok(Value::Vector(items));
        }

        if sys::is_pair(value) {
            let mut items = Vec::new();

            self.spine(value, "list", |element| {
                items.push(self.value_of(element, depth + 1)?);

                Ok(())
            })?;

            return Ok(Value::List(items));
        }

        if self.is_unspecified(value) {
            return Ok(Value::Other("the unspecified value"));
        }

        if sys::is_number(value) {
            return Ok(Value::Other("a complex number"));
        }

        if sys::is_keyword(value) {
            return Ok(Value::Other("a keyword"));
        }

        Ok(Value::Other(self.shape(value)))
    }

    /// Build one Scheme value from owned Rust data, at `depth` levels in.
    fn scheme_of(&self, value: &Value, depth: usize) -> Result<Root, Error> {
        if depth > MAX_DEPTH {
            return Err(Error::TooDeep { cap: MAX_DEPTH });
        }

        match value {
            Value::Bool(true) => Ok(Root::new(self.truth.value())),
            Value::Bool(false) => Ok(Root::new(self.falsity.value())),
            Value::Integer(number) => Ok(Root::new(sys::from_int64(*number))),
            Value::Real(number) => Ok(Root::new(sys::from_double(*number))),
            Value::Text(text) => self.string(text),
            Value::Symbol(name) => self.symbol(name),
            Value::List(items) => {
                if items.len() > MAX_ELEMENTS {
                    return Err(Error::CapExceeded {
                        what: "list",
                        cap: MAX_ELEMENTS,
                    });
                }

                // Built backwards, and each new pair is protected *before* the
                // tail it points at is unprotected, so the tail can never be
                // collected in between: a root that is reachable from another
                // root is what keeps this loop honest.
                let mut list = Root::new(self.nil.value());

                for item in items.iter().rev() {
                    let element = self.scheme_of(item, depth + 1)?;

                    list = Root::new(sys::cons(element.value(), list.value()));
                }

                Ok(list)
            }
            Value::Vector(items) => {
                if items.len() > MAX_ELEMENTS {
                    return Err(Error::CapExceeded {
                        what: "vector",
                        cap: MAX_ELEMENTS,
                    });
                }

                let vector = Root::new(sys::make_vector(items.len(), self.unspecified.value()));

                for (index, item) in items.iter().enumerate() {
                    let element = self.scheme_of(item, depth + 1)?;

                    // The index is below the length the vector was made with, so
                    // this cannot raise and does not need a catch.
                    sys::vector_set(vector.value(), index, element.value());
                }

                Ok(vector)
            }
            Value::Other(shape) => Err(Error::NotOfShape {
                expected: "a Scheme value this crate can build",
                found: shape,
            }),
        }
    }
}

/// One line of at most [`MAX_FORM_CHARS`] characters, naming a form for an
/// error message.
///
/// Whitespace is flattened so that a multi-line settings file does not turn one
/// error into twenty lines of log, and a long file is cut with an ellipsis: the
/// point of naming the form is that a reader can find it, not that the message
/// reproduces it.
pub(crate) fn form_of(source: &str) -> String {
    let flattened = source.split_whitespace().collect::<Vec<_>>().join(" ");

    if flattened.chars().count() <= MAX_FORM_CHARS {
        return flattened;
    }

    let mut cut: String = flattened.chars().take(MAX_FORM_CHARS).collect();

    cut.push_str("...");

    cut
}

#[cfg(test)]
mod tests {
    use super::form_of;
    use crate::error::MAX_FORM_CHARS;

    // No interpreter is touched here: these are string cases, so libtest's
    // worker threads are fine.
    #[test]
    fn a_form_is_one_short_line() {
        assert_eq!(form_of("  (error\n   \"boom\")  "), "(error \"boom\")");
    }

    #[test]
    fn a_long_form_is_cut() {
        let source = format!("(display \"{}\")", "x".repeat(1000));
        let form = form_of(&source);

        assert!(form.ends_with("..."));
        assert_eq!(form.chars().count(), MAX_FORM_CHARS + 3);
    }
}
