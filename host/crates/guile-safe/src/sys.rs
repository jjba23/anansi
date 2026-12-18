// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The complete audited libguile boundary.
//!
//! Every `unsafe` block in this crate -- and therefore every `unsafe` block in
//! anansi's Guile direction -- is in this file, with one exception: the
//! `unsafe { sys::init() }` call in `runtime.rs`, which is the call whose
//! precondition (once, on the owning thread) the `AtomicBool` right above it
//! establishes.  That is the whole point of the crate: the other nine copies of
//! this bridge spread their `unsafe` through a launcher, a lock screen and a bar,
//! and the differences between those copies are exactly where the bugs live.  One
//! file is one review.
//!
//! # What is promised here, and by whom
//!
//! - *The ABI.*  An `SCM` is one word: `scm_unused_struct *` in Guile 3, the
//!   same size as `scm_t_bits` (`uintptr_t`).  [`Scm`] is `#[repr(transparent)]`
//!   over a pointer for that reason, and [`SCM_BYTES`] publishes the size so a
//!   test can pin it rather than trusting a comment.
//! - *The lifetime.*  Guile is started once, on one thread, by
//!   [`crate::init`].  Every function below assumes that has happened; nothing
//!   in this file is reachable before a [`Runtime`](crate::Runtime) exists, and
//!   a `Runtime` only exists after the interpreter started on its own thread.
//! - *The provenance.*  An [`Scm`] can only be made by a libguile call, because
//!   the type is `pub(crate)` with no public constructor and no public field.
//!   A caller can hold one across calls only inside a [`Root`](crate::Root),
//!   which protects it.
//! - *The allocators.*  Guile copies a Rust string in with
//!   `scm_from_utf8_stringn` (Guile's collector frees its copy) and copies a
//!   Scheme string out with `scm_to_utf8_stringn` (the C library's `free` frees
//!   that buffer).  [`Buffer`] is the type that makes the second half
//!   impossible to forget, and `free` is declared here rather than pulled in
//!   from the `libc` crate because it is the only C function this crate needs
//!   (README.md, the guile-safe rules, rule 5).
//! - *The exceptions.*  A libguile call that can raise is run through
//!   `scm_internal_catch` by [`guarded`], so a Scheme exception becomes an
//!   [`Error::Raised`] and never unwinds through Rust (README.md, the guile-safe rules,
//!   rule 3).
//!
//! # Why the raising calls are an enum and not a closure
//!
//! `throw` is a `longjmp` back to `scm_internal_catch`.  Every Rust frame
//! between the two is skipped, and its destructors do not run: a `String`, a
//! `Vec` or a `Root` created inside the body leaks on every exception.  So the
//! body is [`Call`], which owns its data and lives in the frame that installed
//! the catch, and the two `extern "C"` trampolines only borrow it.  That is also
//! why the argument array of a call is a `Vec` in `Call` and not a temporary
//! built in a helper.
//!
//! [`Call`], [`Body`], [`Handler`] and [`Answer`] are the only structs in this
//! crate that hold an `Scm` besides the guard, and none of them is storage: they
//! are one call's frame, alive from the `scm_internal_catch` that installs them
//! until it returns, holding values borrowed from a [`Root`](crate::Root) (or from
//! a live stack local of the caller) for exactly that long.  The rule that
//! nothing in anansi stores a Guile value in a Rust struct (README.md,
//! The guile-safe rules, rule 2) is about values that outlive the call that produced them,
//! and the guard in `runtime.rs` is the only type that does that.

use std::ffi::{c_char, c_void};
use std::ptr::NonNull;
use std::str;

use crate::error::Error;

/// One Guile `SCM` value, as the C ABI hands it over.
///
/// The field is private and the constructor does not exist outside this module,
/// so safe code cannot manufacture one: every value comes back from a libguile
/// call, and the only type that keeps one is [`crate::Root`].
#[repr(transparent)]
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct Scm(*mut c_void);

/// The size of one Guile value in bytes, as this build compiled it.
///
/// libguile passes an `SCM` in one register, which is why the whole bridge can
/// live in a `#[repr(transparent)]` newtype.  Publishing the number is what lets
/// the ABI test assert the assumption instead of trusting it.
pub const SCM_BYTES: usize = std::mem::size_of::<Scm>();

impl Scm {
    /// The value as the word Guile compares.
    ///
    /// Guile's own identity test (`scm_is_eq`) compares these words, which is
    /// how `#t`, `#f` and the empty list are recognised: by the word the
    /// interpreter handed back, never by a C zero (README.md, the guile-safe rules,
    /// rule 7).
    pub(crate) fn bits(self) -> usize {
        self.0 as usize
    }
}

/// The shape of a catch body, exactly as `scm_t_catch_body`.
type CatchBody = unsafe extern "C" fn(*mut c_void) -> Scm;

/// The shape of a catch handler, exactly as `scm_t_catch_handler`.
type CatchHandler = unsafe extern "C" fn(*mut c_void, Scm, Scm) -> Scm;

/// The declarations, and nothing else.
///
/// Every line here is a promise about a C signature.  A wrong one is not caught
/// by Rust and not caught by the linker: it is caught, if at all, by the tests
/// in `tests/abi.rs`.
mod raw {
    use std::ffi::{c_char, c_int, c_void};

    use super::{CatchBody, CatchHandler, Scm};

    unsafe extern "C" {
        // -- the runtime -------------------------------------------------
        pub(crate) fn scm_init_guile();
        pub(crate) fn scm_gc();

        // -- evaluation --------------------------------------------------
        //
        // `scm_eval_string` and not `scm_c_eval_string`: the latter decodes its
        // `const char *` argument in the *locale's* encoding, so the same source
        // reads as three characters under a UTF-8 locale and as nine under
        // `LC_ALL=C`.  The string form is reached through
        // `scm_from_utf8_stringn`, which is the UTF-8 API with a length, so
        // evaluation is UTF-8 whatever the process's locale says (README.md,
        // The guile-safe rules, rule 9).  The ABI test's Japanese case is what caught
        // this.
        pub(crate) fn scm_eval_string(source: Scm) -> Scm;
        pub(crate) fn scm_call_n(procedure: Scm, arguments: *mut Scm, count: usize) -> Scm;

        // -- modules and procedures --------------------------------------
        //
        // Both of these take Scheme values, not C strings.  A module name is a
        // list of symbols to Scheme (`'(ice-9 popen)`), so passing it as a
        // `const char *` would mean spelling it back out and hoping the
        // interpreter re-reads it the same way; passing the list says what the
        // caller means, carries any character a name can hold, and gives a
        // false answer -- `#f` -- for a module the interpreter does not have,
        // which is the sentinel rule 4 says to check instead of trusting.
        pub(crate) fn scm_maybe_resolve_module(name: Scm) -> Scm;
        pub(crate) fn scm_public_ref(module_name: Scm, name: Scm) -> Scm;
        pub(crate) fn scm_procedure_p(value: Scm) -> Scm;

        // -- exceptions --------------------------------------------------
        pub(crate) fn scm_internal_catch(
            tag: Scm,
            body: CatchBody,
            body_data: *mut c_void,
            handler: CatchHandler,
            handler_data: *mut c_void,
        ) -> Scm;

        // -- text --------------------------------------------------------
        pub(crate) fn scm_from_utf8_stringn(text: *const c_char, length: usize) -> Scm;
        pub(crate) fn scm_from_utf8_symboln(text: *const c_char, length: usize) -> Scm;
        pub(crate) fn scm_symbol_to_string(symbol: Scm) -> Scm;
        pub(crate) fn scm_to_utf8_stringn(text: Scm, length: *mut usize) -> *mut c_char;

        // -- numbers -----------------------------------------------------
        pub(crate) fn scm_from_int64(value: i64) -> Scm;
        pub(crate) fn scm_to_int64(value: Scm) -> i64;
        pub(crate) fn scm_from_double(value: f64) -> Scm;
        pub(crate) fn scm_to_double(value: Scm) -> f64;
        pub(crate) fn scm_is_exact_integer(value: Scm) -> c_int;
        pub(crate) fn scm_is_exact(value: Scm) -> c_int;
        pub(crate) fn scm_is_signed_integer(value: Scm, minimum: i64, maximum: i64) -> c_int;
        pub(crate) fn scm_is_number(value: Scm) -> c_int;
        pub(crate) fn scm_is_real(value: Scm) -> c_int;

        // -- shapes ------------------------------------------------------
        pub(crate) fn scm_is_bool(value: Scm) -> c_int;
        pub(crate) fn scm_is_pair(value: Scm) -> c_int;
        pub(crate) fn scm_is_string(value: Scm) -> c_int;
        pub(crate) fn scm_is_vector(value: Scm) -> c_int;
        pub(crate) fn scm_is_keyword(value: Scm) -> c_int;

        // -- pairs and vectors -------------------------------------------
        pub(crate) fn scm_cons(first: Scm, rest: Scm) -> Scm;
        pub(crate) fn scm_car(pair: Scm) -> Scm;
        pub(crate) fn scm_cdr(pair: Scm) -> Scm;
        pub(crate) fn scm_make_vector(length: Scm, fill: Scm) -> Scm;
        pub(crate) fn scm_c_vector_length(vector: Scm) -> usize;
        pub(crate) fn scm_c_vector_ref(vector: Scm, index: usize) -> Scm;
        pub(crate) fn scm_c_vector_set_x(vector: Scm, index: usize, value: Scm);

        // -- the root set ------------------------------------------------
        pub(crate) fn scm_gc_protect_object(value: Scm) -> Scm;
        pub(crate) fn scm_gc_unprotect_object(value: Scm) -> Scm;

        // -- the other allocator -----------------------------------------
        //
        // `scm_to_utf8_stringn` answers a buffer from `scm_malloc`, and
        // `scm_malloc` is the C library's `malloc` in Guile 3 (`scm_realloc`,
        // asserted by reading the disassembly of the interpreter this crate was
        // built against).  Its complement is the C library's `free`, and there
        // is no Guile function that is the right one for a plain `malloc`
        // buffer.  Declared here, not taken from the `libc` crate: one symbol
        // is the whole need, and a dependency that declares a thousand is a
        // larger surface to audit than this line.
        pub(crate) fn free(pointer: *mut c_void);
    }
}

/// Start Guile on the calling thread.
///
/// # Safety
///
/// `scm_init_guile` must run exactly once per process, on the thread that will
/// own the interpreter, before any other function in this file.  Running it
/// twice corrupts Guile; running it off the owning thread makes every later
/// call undefined.  [`crate::init`]'s `AtomicBool` is what makes that promise,
/// and this function is not reachable from anywhere else.
pub(crate) unsafe fn init() {
    // SAFETY: the caller guarantees "once, on the owning thread, before
    // anything else"; `scm_init_guile` takes no arguments and has no other
    // precondition.
    unsafe { raw::scm_init_guile() }
}

/// Run the collector now.
pub(crate) fn collect() {
    // SAFETY: `scm_gc` allocates nothing and inspects only the heap it owns;
    // the caller is on the owning thread with the interpreter started.
    unsafe {
        raw::scm_gc();
    }
}

/// Evaluate Scheme source, held as UTF-8.
///
/// The source becomes a Scheme string first, and the interpreter's reader reads
/// that string.  Passing the bytes straight to libguile's own entry point would
/// decode them in the process's locale, which is the wrong answer for a `&str`
/// that is already UTF-8 by type; going through the string keeps evaluation
/// locale-independent (README.md, the guile-safe rules, rule 9).
pub(crate) fn eval(source: &str) -> Scm {
    let source = from_utf8(source);

    // SAFETY: `source` is a Scheme string made by `from_utf8` a moment ago and
    // kept alive by this stack local, which the collector scans.  This can
    // raise -- source is user input -- so callers run it inside `guarded`.
    unsafe { raw::scm_eval_string(source) }
}

/// Resolve a module by name, answering `#f` for one the interpreter does not
/// have.
///
/// `name` is the module name as Scheme spells it: a list of symbols.  The
/// interpreter is asked to *maybe* resolve, so a name it has never seen is a
/// false answer and not a silently created empty module.
pub(crate) fn maybe_resolve_module(name: Scm) -> Scm {
    // SAFETY: `name` comes from this interpreter and is kept alive by its
    // caller.  Resolving may load a module file, and that can raise, so callers
    // run it inside `guarded`.
    unsafe { raw::scm_maybe_resolve_module(name) }
}

/// Read a public binding of a module.
///
/// `module` is the module name as a list of symbols and `name` is the binding as
/// a symbol.  A binding that is not there raises; a binding that is there and is
/// not a procedure answers a value `scm_procedure_p` refuses.  Both are answers
/// to check, never a crash.
pub(crate) fn public_ref(module: Scm, name: Scm) -> Scm {
    // SAFETY: both values come from this interpreter and are kept alive by the
    // caller; the lookup can raise, so it runs inside `guarded`.
    unsafe { raw::scm_public_ref(module, name) }
}

/// Whether a value is a procedure, as the interpreter's `#t`/`#f`.
///
/// A public reference can answer a sentinel -- Guile's undefined value -- for a
/// binding that has none, and passing that to `scm_call_n` would be a crash on
/// whatever thread asked.  Checking with this instead of assuming the reference
/// worked is README.md, the guile-safe rules, rule 4.
pub(crate) fn procedure_p(value: Scm) -> Scm {
    // SAFETY: `scm_procedure_p` inspects any value and has no side effects.
    unsafe { raw::scm_procedure_p(value) }
}

/// Call a procedure with `arguments`.
///
/// Every element of `arguments` must be alive for the call: the array is Rust
/// memory, which Guile's collector does not scan, so each element must be
/// reachable from a [`crate::Root`] the caller still holds.
pub(crate) fn call_n(procedure: Scm, arguments: &mut [Scm]) -> Scm {
    // SAFETY: `procedure` is a value from this interpreter, `arguments` is a
    // live slice of the declared length, and every element is kept alive by the
    // caller's requirement above.
    unsafe { raw::scm_call_n(procedure, arguments.as_mut_ptr(), arguments.len()) }
}

/// A Rust string as a Scheme string.
///
/// Guile copies the bytes into a fresh Scheme string, so the borrow ends here
/// and the copy belongs to Guile's collector.  The length is passed explicitly,
/// so a string with an interior NUL survives (README.md, the guile-safe rules, rule 9).
pub(crate) fn from_utf8(text: &str) -> Scm {
    // SAFETY: `text`'s bytes are valid UTF-8 for `text.len()` bytes and outlive
    // the call; libguile copies them before returning.
    unsafe { raw::scm_from_utf8_stringn(text.as_ptr().cast::<c_char>(), text.len()) }
}

/// A Rust string as an interned Scheme symbol.
pub(crate) fn from_utf8_symbol(name: &str) -> Scm {
    // SAFETY: as `from_utf8`: valid UTF-8 of a known length, copied by Guile.
    unsafe { raw::scm_from_utf8_symboln(name.as_ptr().cast::<c_char>(), name.len()) }
}

/// A symbol's name as a Scheme string.
///
/// The caller checks that the value is a symbol first: `scm_symbol_to_string`
/// raises `wrong-type-arg` for anything else, and this is not run inside a
/// catch.
pub(crate) fn symbol_to_string(symbol: Scm) -> Scm {
    // SAFETY: `symbol` came from this interpreter; `scm_symbol_to_string`
    // allocates a new string and has no other effect.
    unsafe { raw::scm_symbol_to_string(symbol) }
}

/// A buffer Guile allocated, freed with the C library's `free`.
///
/// This type exists so that ownership is in the type system and not in a
/// comment: the buffer cannot be dropped without being freed, cannot be freed
/// twice (there is no `free` method to call), and cannot be turned into a
/// `String` without copying out of it.
pub(crate) struct Buffer {
    pointer: NonNull<c_char>,
    length: usize,
}

impl Buffer {
    /// The bytes, which Guile guarantees are encoded UTF-8.
    fn bytes(&self) -> &[u8] {
        // SAFETY: the pointer came from `scm_to_utf8_stringn`, which answers a
        // buffer of exactly `length` initialised bytes, and this borrow cannot
        // outlive `self`.
        unsafe { std::slice::from_raw_parts(self.pointer.as_ptr().cast::<u8>(), self.length) }
    }
}

impl Drop for Buffer {
    fn drop(&mut self) {
        // SAFETY: the pointer came from `scm_malloc`'s family (through
        // `scm_to_utf8_stringn`), which is the C library's `malloc`, so the C
        // library's `free` is its complement.  `Drop` runs once, so it is freed
        // exactly once.
        unsafe {
            raw::free(self.pointer.as_ptr().cast::<c_void>());
        }
    }
}

/// A Scheme string as an owned Rust `String`.
///
/// The caller checks that the value is a string first.  The UTF-8 API with an
/// explicit length is used, never the locale API: a configuration file is
/// UTF-8 whatever the process's locale says (README.md, the guile-safe rules, rule 9).
pub(crate) fn text(value: Scm) -> Result<String, Error> {
    let mut length = 0usize;

    // SAFETY: `value` is a Scheme string, checked by the caller.  The call
    // answers a `scm_malloc` buffer of `length` bytes, or a null pointer if the
    // string cannot be encoded, which is refused rather than dereferenced.
    let pointer = NonNull::new(unsafe { raw::scm_to_utf8_stringn(value, &mut length) })
        .ok_or(Error::NotUtf8)?;

    let buffer = Buffer { pointer, length };

    str::from_utf8(buffer.bytes())
        .map(str::to_owned)
        .map_err(|_| Error::NotUtf8)
}

/// An integer as a Scheme exact integer.
pub(crate) fn from_int64(number: i64) -> Scm {
    // SAFETY: `scm_from_int64` boxes an exact integer and has no precondition.
    unsafe { raw::scm_from_int64(number) }
}

/// An exact integer that is known to be in range, read as `i64`.
///
/// The caller checks with [`is_signed_integer`] first: `scm_to_int64` raises for
/// a value that does not fit, and this is not run inside a catch.
pub(crate) fn to_int64(number: Scm) -> i64 {
    // SAFETY: `scm_to_int64` reads an exact integer; the caller established it
    // fits in 64 bits, so it cannot raise.
    unsafe { raw::scm_to_int64(number) }
}

/// A double as a Scheme inexact real.
pub(crate) fn from_double(number: f64) -> Scm {
    // SAFETY: `scm_from_double` boxes an inexact real and has no precondition.
    unsafe { raw::scm_from_double(number) }
}

/// A real number as a double.
///
/// The caller checks [`is_real`] first: `scm_to_double` raises for a complex
/// number with a non-zero imaginary part.
pub(crate) fn to_double(number: Scm) -> f64 {
    // SAFETY: `scm_to_double` reads a real; the caller checked it is one.
    unsafe { raw::scm_to_double(number) }
}

/// Whether a value is an exact integer of any size.
pub(crate) fn is_exact_integer(value: Scm) -> bool {
    // SAFETY: a predicate: it inspects its argument and has no other effect.
    unsafe { raw::scm_is_exact_integer(value) != 0 }
}

/// Whether a number is exact -- an integer, a rational, or any other exact
/// number -- rather than an inexact one.
pub(crate) fn is_exact(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_exact(value) != 0 }
}

/// Whether an exact integer fits between `minimum` and `maximum`.
pub(crate) fn is_signed_integer(value: Scm, minimum: i64, maximum: i64) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_signed_integer(value, minimum, maximum) != 0 }
}

/// Whether a value is a number of any kind, exact or inexact, real or complex.
pub(crate) fn is_number(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_number(value) != 0 }
}

/// Whether a value is a real number.
pub(crate) fn is_real(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_real(value) != 0 }
}

/// Whether a value is `#t` or `#f`.
pub(crate) fn is_bool(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_bool(value) != 0 }
}

/// Whether a value is a pair.
pub(crate) fn is_pair(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_pair(value) != 0 }
}

/// Whether a value is a string.
pub(crate) fn is_string(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_string(value) != 0 }
}

/// Whether a value is a vector.
pub(crate) fn is_vector(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_vector(value) != 0 }
}

/// Whether a value is a keyword (`#:name`).
///
/// Keywords are symbols of a kind, and a configuration file may write one where
/// a name is expected; the boundary reports them as keywords rather than
/// quietly accepting or rejecting them as symbols.
pub(crate) fn is_keyword(value: Scm) -> bool {
    // SAFETY: a predicate, as above.
    unsafe { raw::scm_is_keyword(value) != 0 }
}

/// A new pair.
pub(crate) fn cons(first: Scm, rest: Scm) -> Scm {
    // SAFETY: both values are from this interpreter; `scm_cons` allocates a
    // pair.  Both are live stack locals of the caller, which the collector
    // scans, so the collection a `cons` may trigger cannot free them.
    unsafe { raw::scm_cons(first, rest) }
}

/// The first element of a pair.
pub(crate) fn car(pair: Scm) -> Scm {
    // SAFETY: the caller checks `is_pair` first.
    unsafe { raw::scm_car(pair) }
}

/// The rest of a pair.
pub(crate) fn cdr(pair: Scm) -> Scm {
    // SAFETY: the caller checks `is_pair` first.
    unsafe { raw::scm_cdr(pair) }
}

/// A new vector of `length` elements, each `fill`.
pub(crate) fn make_vector(length: usize, fill: Scm) -> Scm {
    // SAFETY: `scm_make_vector` takes the length as a Scheme integer; `length`
    // is a `usize` the caller has already bounded, and `fill` comes from this
    // interpreter.
    unsafe { raw::scm_make_vector(from_int64(length as i64), fill) }
}

/// The length of a vector.
pub(crate) fn vector_length(vector: Scm) -> usize {
    // SAFETY: the caller checks `is_vector` first.
    unsafe { raw::scm_c_vector_length(vector) }
}

/// One element of a vector.
pub(crate) fn vector_ref(vector: Scm, index: usize) -> Scm {
    // SAFETY: the caller checks `is_vector` and keeps `index` below
    // `vector_length`.
    unsafe { raw::scm_c_vector_ref(vector, index) }
}

/// Set one element of a vector.
///
/// The caller checks that `index` is below `vector_length`, which is the only
/// way this can raise, so it is not run inside a catch.
pub(crate) fn vector_set(vector: Scm, index: usize, value: Scm) {
    // SAFETY: the caller bounds `index` against a length it read from the same
    // vector, and the vector is kept alive by a `Root` for the loop.
    unsafe { raw::scm_c_vector_set_x(vector, index, value) }
}

/// Enter `value` in Guile's root set.
pub(crate) fn protect(value: Scm) -> Scm {
    // SAFETY: `value` came from this interpreter.  Protection is what keeps a
    // value alive across calls, and it must be undone exactly once, which is
    // `Root`'s `Drop`.
    unsafe { raw::scm_gc_protect_object(value) }
}

/// Remove `value` from Guile's root set.
pub(crate) fn unprotect(value: Scm) -> Scm {
    // SAFETY: the caller unprotects exactly what it protected, once.
    unsafe { raw::scm_gc_unprotect_object(value) }
}

/// One libguile call that can raise, and the data it needs.
///
/// See the module documentation for why this is an enum and not a closure: a
/// `throw` skips Rust frames, so the data a call needs must live in the frame
/// that installed the catch, not between the two.
pub(crate) enum Call {
    /// Evaluate source, held as UTF-8.
    Eval(String),
    /// Resolve a module, by its name as a Scheme list of symbols.
    MaybeResolveModule(Scm),
    /// Read a public binding: the module name list, and the binding's symbol.
    PublicRef {
        /// The module name, as Scheme spells it.
        module: Scm,
        /// The binding name.
        name: Scm,
    },
    /// Convert a Scheme string to owned Rust text.
    ///
    /// `scm_to_utf8_stringn` can raise for a string it cannot encode, so the
    /// conversion runs inside the catch with everything else that raises, and
    /// its answer comes back through [`Answer::text`] rather than as a Guile
    /// value.
    ToText(Scm),
    /// Call a procedure.
    CallN {
        /// The procedure.
        procedure: Scm,
        /// The arguments; each must be kept alive by a `Root` the caller holds.
        arguments: Vec<Scm>,
    },
}

impl Call {
    /// Run the call and let anything it raises travel to the installed handler.
    ///
    /// `text` is where a conversion that answers Rust data puts its answer: the
    /// frame that installed the catch owns it, so an exception cannot skip it.
    fn run(&mut self, converted: &mut Option<String>) -> Scm {
        match self {
            Call::Eval(source) => eval(source),
            Call::MaybeResolveModule(name) => maybe_resolve_module(*name),
            Call::PublicRef { module, name } => public_ref(*module, *name),
            Call::ToText(value) => {
                *converted = text(*value).ok();

                *value
            }
            Call::CallN {
                procedure,
                arguments,
            } => call_n(*procedure, arguments),
        }
    }
}

/// What a guarded call answered.
pub(crate) struct Answer {
    /// Guile's value.
    pub(crate) value: Scm,
    /// The text a [`Call::ToText`] converted, or `None` when the conversion was
    /// refused: a string the interpreter could not encode, or no buffer at all.
    pub(crate) text: Option<String>,
}

/// The body a `guarded` call runs, in the frame that installed the catch.
struct Body {
    call: Call,
    /// Where a conversion for Rust puts its answer.
    text: Option<String>,
}

/// What a caught exception is recorded as.
struct Handler {
    /// The interpreter's exception describer, when the runtime has one.
    describe: Option<Scm>,
    /// The interpreter's `#f`, which a handler must return.
    falsity: Scm,
    /// The key and report of the exception that was caught.
    raised: Option<(String, String)>,
}

/// The body trampoline: Guile calls this once, inside the catch.
///
/// # Safety
///
/// `data` must be the `&raw mut Body` of the `guarded` call that installed this
/// callback, and that call must not have returned.
unsafe extern "C" fn body_entry(data: *mut c_void) -> Scm {
    // SAFETY: the caller guarantees `data` is the live `Body` of the enclosing
    // `guarded` call, and nothing else aliases it: `guarded` creates it, hands
    // its address to exactly one `scm_internal_catch`, and does not touch it
    // again until the call returns.
    let body = unsafe { &mut *data.cast::<Body>() };

    body.call.run(&mut body.text)
}

/// The handler trampoline: Guile calls this once, when the body raised.
///
/// # Safety
///
/// `data` must be the `&raw mut Handler` of the `guarded` call that installed
/// this callback, and that call must not have returned.
unsafe extern "C" fn handler_entry(data: *mut c_void, key: Scm, arguments: Scm) -> Scm {
    // SAFETY: as `body_entry`, for the `Handler` of the same `guarded` call.
    let handler = unsafe { &mut *data.cast::<Handler>() };

    handler.raised = Some(match handler.describe {
        Some(describe) => describe_exception(describe, key, arguments),
        None => (
            "unknown".to_owned(),
            "an exception that could not be described".to_owned(),
        ),
    });

    handler.falsity
}

/// The key and report of one exception, written by the interpreter's own
/// describer.
///
/// This runs inside the handler, where an exception would have nowhere to go:
/// the describer is a Scheme procedure whose own `catch` is what keeps that
/// from happening, and a value that is not the pair it promises is reported as
/// undescribable rather than dereferenced.
fn describe_exception(describe: Scm, key: Scm, arguments: Scm) -> (String, String) {
    let mut call_arguments = [key, arguments];
    let described = call_n(describe, &mut call_arguments);

    let undescribable = || {
        (
            "unknown".to_owned(),
            "an exception that could not be described".to_owned(),
        )
    };

    if !is_pair(described) {
        return undescribable();
    }

    let key = car(described);
    let report = cdr(described);

    match (is_string(key), is_string(report)) {
        (true, true) => match (text(key), text(report)) {
            (Ok(key), Ok(report)) => (key, report),
            _ => undescribable(),
        },
        _ => undescribable(),
    }
}

/// Run `call` with a catch installed around it, turning a Scheme exception into
/// an [`Error::Raised`].
///
/// `truth` is the interpreter's `#t`, which as a catch tag means "every
/// exception" (README.md, the guile-safe rules, rule 3); `falsity` is its `#f`, which a
/// handler has to answer with; `describe` is the procedure that turns a key and
/// its arguments into text, or `None` while the runtime is still being built and
/// that procedure does not exist yet.
pub(crate) fn guarded(
    form: &str,
    call: Call,
    truth: Scm,
    falsity: Scm,
    describe: Option<Scm>,
) -> Result<Answer, Error> {
    let mut body = Body { call, text: None };
    let mut handler = Handler {
        describe,
        falsity,
        raised: None,
    };

    // SAFETY: `body_entry` and `handler_entry` are `extern "C"` functions of
    // exactly the declared shape, and both data pointers are the live locals
    // above, which outlive the call and are never aliased: each callback gets a
    // different one, and the callbacks run inside this call.
    let value = unsafe {
        raw::scm_internal_catch(
            truth,
            body_entry,
            (&raw mut body).cast::<c_void>(),
            handler_entry,
            (&raw mut handler).cast::<c_void>(),
        )
    };

    match handler.raised {
        Some((key, report)) => Err(Error::Raised {
            form: form.to_owned(),
            key,
            report,
        }),
        None => Ok(Answer {
            value,
            text: body.text,
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::SCM_BYTES;
    use std::mem::size_of;

    // This case touches no interpreter: it is a size, not a value, so libtest's
    // worker threads are fine here.  The Guile-touching cases are the five
    // `harness = false` binaries.
    #[test]
    fn a_value_is_one_word() {
        // The ABI claim: an `SCM` is `scm_t_bits` (`uintptr_t`), which is one
        // machine word, so a `#[repr(transparent)]` newtype over a pointer is
        // the C ABI and can be passed in a register.
        assert_eq!(SCM_BYTES, size_of::<usize>());
        assert_eq!(SCM_BYTES, size_of::<*mut std::ffi::c_void>());
    }
}
