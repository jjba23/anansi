// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Resolving a module, checking a public reference, calling a procedure.
//!
//! This is the half of the boundary the future config tooling needs: the core is
//! a separate process (README.md, the processes), so nothing in the host reads
//! Scheme today, but `--check-config`, `--dump-default-config` and a test that
//! drives a real module all do the same three things -- resolve a module, find a
//! public binding in it, call it -- and doing them on top of the audited
//! boundary is what keeps a fourth copy of this code from being written
//! somewhere else.
//!
//! Three rules shape the API:
//!
//! - A module name is a *Scheme* name.  `(ice-9 popen)` is a list of symbols to
//!   the interpreter, so it is carried as one: a `String` split on whitespace
//!   and built into a list of interned symbols, kept in a [`Root`] for as long
//!   as the module is held.  That way a name carries any character a name can
//!   hold, and nothing has to be re-read as source.
//! - A missing module is `#f`, not an empty module.  The interpreter is asked to
//!   *maybe* resolve, so a name it does not have comes back false and becomes
//!   [`Error::NoSuchModule`] instead of a module that answers every lookup with
//!   a confusing error (README.md, the guile-safe rules, rule 4).
//! - A public reference is *checked*, not assumed.  A binding that is not a
//!   procedure is [`Error::NoPublicProcedure`] -- verified with
//!   `scm_procedure_p`, because calling a sentinel is a crash on whatever thread
//!   asked.
//!
//! A call has a bounded argument list, because an argument list is user input in
//! the same way a list is.  [`MAX_ARGUMENTS`] is the cap; going over it is an
//! error and not a truncated call.

use crate::error::{Error, MAX_ARGUMENTS};
use crate::runtime::{Root, Runtime};
use crate::sys;
use crate::value::Value;

/// A module the interpreter resolved.
///
/// It borrows the runtime it came from, so it cannot outlive the interpreter
/// that answered for it, and it holds the module's name as a rooted list of
/// symbols, so every later lookup passes the same name the resolution did.
///
/// Resolving does not load a file: the module has to be on the interpreter's
/// load path, or already loaded, for this to find it.
pub struct Module<'rt> {
    runtime: &'rt Runtime,
    name: String,
    selector: Root,
}

impl<'rt> Module<'rt> {
    /// Resolve `name`, e.g. `"anansi config"`.  [`Runtime::module`] is the
    /// way in.
    pub(crate) fn resolve(runtime: &'rt Runtime, name: &str) -> Result<Self, Error> {
        runtime.ensure_thread()?;

        // The module name as Scheme spells it: one symbol per word.
        let selector = runtime.to_scheme(&name_value(name))?;
        let form = format!("(resolve-module '{name} #:ensure #f)");
        let module = runtime.catch(&form, sys::Call::MaybeResolveModule(selector.value()))?;

        if runtime.is_false(module) {
            return Err(Error::NoSuchModule {
                name: name.to_owned(),
            });
        }

        Ok(Self {
            runtime,
            name: name.to_owned(),
            selector,
        })
    }

    /// The module's name, as it was resolved.
    pub fn name(&self) -> &str {
        self.name.as_str()
    }

    /// A public procedure of this module.
    ///
    /// The reference is verified, not trusted: a name the module does not export
    /// (or exports as something other than a procedure) is an error a caller can
    /// act on instead of a sentinel that crashes when it is called.
    pub fn procedure(&self, name: &str) -> Result<Procedure<'rt>, Error> {
        let root = self.public_ref(name)?;

        if !self.runtime.is_true(sys::procedure_p(root.value())) {
            return Err(Error::NoPublicProcedure {
                module: self.name.clone(),
                name: name.to_owned(),
            });
        }

        Ok(Procedure {
            runtime: self.runtime,
            module: self.name.clone(),
            name: name.to_owned(),
            root,
        })
    }

    /// A public binding of this module, converted to owned Rust data.
    ///
    /// For the values a module exports that are not procedures -- a version
    /// string, an alist of defaults -- with the same bounded walk as every other
    /// conversion.
    pub fn value(&self, name: &str) -> Result<Value, Error> {
        let root = self.public_ref(name)?;

        self.runtime.to_value(&root)
    }

    /// The public binding under `name`, whatever it is.
    fn public_ref(&self, name: &str) -> Result<Root, Error> {
        self.runtime.ensure_thread()?;

        let binding = self.runtime.symbol(name)?;
        let form = format!("(module-ref (resolve-module '{}) '{name})", self.name);
        let value = self.runtime.catch(
            &form,
            sys::Call::PublicRef {
                module: self.selector.value(),
                name: binding.value(),
            },
        )?;

        Ok(Root::new(value))
    }
}

impl std::fmt::Debug for Module<'_> {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_tuple("Module").field(&self.name).finish()
    }
}

/// A public procedure of a module, verified and kept alive.
///
/// The procedure is protected in Guile's root set for as long as this value
/// lives (it holds a [`Root`]), so a caller may resolve once and call many
/// times, which is the shape a configuration reload wants.
pub struct Procedure<'rt> {
    runtime: &'rt Runtime,
    module: String,
    name: String,
    root: Root,
}

impl<'rt> Procedure<'rt> {
    /// The procedure's name, as the module exports it.
    pub fn name(&self) -> &str {
        self.name.as_str()
    }

    /// The module it was resolved from.
    pub fn module(&self) -> &str {
        self.module.as_str()
    }

    /// Call the procedure with arguments the caller already holds as roots.
    ///
    /// This is the general form and the one to prefer when a value is being
    /// passed through unchanged: nothing is converted, so nothing is copied.
    /// The answer is a [`Root`], because a call answers a value and a value
    /// outlives the call.
    ///
    /// # Errors
    ///
    /// [`Error::TooManyArguments`] past [`MAX_ARGUMENTS`], and
    /// [`Error::Raised`] when the procedure raises -- naming this call rather
    /// than the procedure's own source, which is all the boundary can know.
    pub fn call(&self, arguments: &[&Root]) -> Result<Root, Error> {
        self.runtime.ensure_thread()?;

        if arguments.len() > MAX_ARGUMENTS {
            return Err(Error::TooManyArguments { cap: MAX_ARGUMENTS });
        }

        // The array is Rust memory, which Guile's collector does not scan; every
        // element is protected by the `Root` the caller passed, which is what
        // keeps the values alive for the duration of the call.
        let arguments: Vec<sys::Scm> = arguments.iter().map(|root| root.value()).collect();
        let form = format!("({} {})", self.module, self.name);
        let value = self.runtime.catch(
            &form,
            sys::Call::CallN {
                procedure: self.root.value(),
                arguments,
            },
        )?;

        Ok(Root::new(value))
    }

    /// Call the procedure with owned Rust arguments and convert the answer.
    ///
    /// The convenience form: values go in, a value comes out, and everything in
    /// between is converted, bounded and caught.  Use [`Procedure::call`] when
    /// the argument is already a root.
    pub fn call_values(&self, arguments: &[Value]) -> Result<Value, Error> {
        let mut roots = Vec::with_capacity(arguments.len());

        for argument in arguments {
            roots.push(self.runtime.to_scheme(argument)?);
        }

        let borrowed: Vec<&Root> = roots.iter().collect();
        let answer = self.call(&borrowed)?;

        self.runtime.to_value(&answer)
    }

    /// Call the procedure with no arguments.
    pub fn call0(&self) -> Result<Value, Error> {
        self.call_values(&[])
    }
}

impl std::fmt::Debug for Procedure<'_> {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_tuple("Procedure")
            .field(&self.module)
            .field(&self.name)
            .finish()
    }
}

/// A module name as Scheme spells it: one interned symbol per word.
///
/// `"ice-9 popen"` becomes `(ice-9 popen)`, which is the value
/// `resolve-module` and `module-ref` take.  An empty name becomes `'()`,
/// which names no module and is refused by the resolution rather than
/// guessed at.
fn name_value(name: &str) -> Value {
    Value::List(
        name.split_whitespace()
            .map(|word| Value::Symbol(word.to_owned()))
            .collect(),
    )
}
