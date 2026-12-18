// anansi-guile-safe -- the one audited libguile boundary
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! One Scheme value, as owned Rust data.
//!
//! Nothing outside this crate ever holds a Guile value (README.md, the guile-safe rules,
//! rule 2): a value that crosses the boundary in the Scheme-to-Rust direction
//! becomes a [`Value`] before the call returns, and one that crosses in the
//! other direction is built from a [`Value`].  The conversion is bounded, so a
//! settings file cannot ask for more memory than [`MAX_ELEMENTS`] worth of
//! structure and cannot ask the boundary to loop forever.
//!
//! [`MAX_ELEMENTS`]: crate::MAX_ELEMENTS
//!
//! Two of the decisions here are worth the words:
//!
//! - `#f` is a value, not an absence.  It is [`Value::Bool`]`(false)` and
//!   nothing else is: not `0`, not `'()`, not a missing key.  A bridge that maps
//!   `#f` onto `None` cannot tell `(key . #f)` from a file that never set `key`,
//!   which is exactly the bug README.md, the guile-safe rules, rule 7 names.
//! - Symbols and strings are different values that may name the same thing.
//!   Both survive conversion as themselves, and a caller that wants a *name*
//!   asks for one ([`Runtime::name`](crate::Runtime::name)), which normalises
//!   either to a `String` (README.md, the guile-safe rules, rule 8).

/// A Scheme value converted to owned Rust data.
///
/// The set of variants is deliberately small: every one of them is a shape a
/// configuration file can carry and the host can act on.  Anything else -- a
/// procedure, a port, a character -- arrives as [`Value::Other`] carrying a
/// description, because dropping it silently would lose the reason a file
/// meant something the host could not use.
#[derive(Debug, Clone, PartialEq)]
#[non_exhaustive]
pub enum Value {
    /// `#t` or `#f`, and nothing that merely looks false.
    Bool(bool),
    /// An exact Scheme integer that fits in an `i64`.
    ///
    /// Integers that do not fit are refused as [`Value::Other`] rather than
    /// truncated or rounded: a silent wrap is a bug that surfaces in a
    /// configuration value, which is the worst place to find one.
    Integer(i64),
    /// An inexact real number, as itself.
    ///
    /// An exact rational, like `1/3`, is refused as [`Value::Other`] rather than
    /// rounded to the nearest double: it would be the same silent wrong answer an
    /// oversized integer would be.
    Real(f64),
    /// A Scheme string, as UTF-8.
    Text(String),
    /// A Scheme symbol, as its name.
    ///
    /// Symbols are interned in Scheme, so two reads of the same name are the
    /// same value there; here the name is the whole content.
    Symbol(String),
    /// A proper list, including the empty list as an empty vector of values.
    List(Vec<Value>),
    /// A vector.
    Vector(Vec<Value>),
    /// A value this crate does not convert, described in words ("a procedure").
    ///
    /// The description is what an error message about it will say, and it is
    /// the difference between "expected an alist, found an unsupported value"
    /// and "expected an alist, found a procedure".
    Other(&'static str),
}

impl Value {
    /// The boolean, when this value is `#t` or `#f`.
    ///
    /// This is the only way to ask whether something is `#f`; `Option::None`
    /// means "not a boolean", never "false".
    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Value::Bool(flag) => Some(*flag),
            _ => None,
        }
    }

    /// The integer, when this value is one.
    pub fn as_integer(&self) -> Option<i64> {
        match self {
            Value::Integer(number) => Some(*number),
            _ => None,
        }
    }

    /// The text, when this value is a string.
    ///
    /// A symbol's name is not returned here: a string and a symbol are
    /// different values, and a caller that wants either one as a name asks for
    /// [`Value::as_name`].
    pub fn as_text(&self) -> Option<&str> {
        match self {
            Value::Text(text) => Some(text.as_str()),
            _ => None,
        }
    }

    /// The name, when this value is a string or a symbol.
    ///
    /// The two are interchangeable where Scheme expects a name, which is why
    /// configuration accepts `'mode` and `"mode"` alike (README.md, the guile-safe rules,
    /// rule 8).
    pub fn as_name(&self) -> Option<&str> {
        match self {
            Value::Text(text) | Value::Symbol(text) => Some(text.as_str()),
            _ => None,
        }
    }

    /// The elements, when this value is a list or a vector.
    pub fn as_elements(&self) -> Option<&[Value]> {
        match self {
            Value::List(items) | Value::Vector(items) => Some(items.as_slice()),
            _ => None,
        }
    }

    /// This value's shape, in words, for an error message.
    pub fn shape(&self) -> &'static str {
        match self {
            Value::Bool(_) => "a boolean",
            Value::Integer(_) => "an exact integer",
            Value::Real(_) => "a number",
            Value::Text(_) => "a string",
            Value::Symbol(_) => "a symbol",
            Value::List(items) if items.is_empty() => "the empty list",
            Value::List(_) => "a list",
            Value::Vector(_) => "a vector",
            Value::Other(shape) => shape,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Value;

    #[test]
    fn false_is_not_the_absence_of_a_value() {
        assert_eq!(Value::Bool(false).as_bool(), Some(false));
        assert_eq!(Value::Integer(0).as_bool(), None);
        assert_eq!(Value::List(Vec::new()).as_bool(), None);
        assert_eq!(Value::Text(String::new()).as_bool(), None);
    }

    #[test]
    fn a_name_is_a_string_or_a_symbol() {
        assert_eq!(Value::Symbol("mode".to_owned()).as_name(), Some("mode"));
        assert_eq!(Value::Text("mode".to_owned()).as_name(), Some("mode"));
        assert_eq!(Value::Integer(1).as_name(), None);
        assert_eq!(Value::Symbol("mode".to_owned()).as_text(), None);
    }
}
