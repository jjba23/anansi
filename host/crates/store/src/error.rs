// anansi-store -- every way the index can refuse, as one sentence each.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! Why a store call failed, and what to tell a person about it.
//!
//! One error type for the whole crate, because every caller -- the host's request
//! handler, `--rebuild-index`, a test -- wants the same thing from a failure: a
//! sentence it can show.  The variants are what a caller has to *decide* on, and
//! there are five: the database refused; the file could not be read; the file is
//! not the canonical shape (with where and what); this build does not answer that
//! question; the index is newer than this build.
//!
//! A `rusqlite` error is kept as the source of [`StoreError::Database`] rather
//! than flattened into its text, so a caller that logs can walk to SQLite's own
//! message while the sentence a person reads stays this crate's English.

use std::fmt;
use std::path::PathBuf;

use crate::tree::Tree;

/// Why an index call failed.
#[derive(Debug)]
pub enum StoreError {
    /// The database could not be opened, migrated or read.
    Database(rusqlite::Error),
    /// The s-expression could not be read from disk.
    Read {
        /// The file that could not be read.
        path: PathBuf,
        /// Why not: a missing file, a permission, invalid UTF-8.
        source: std::io::Error,
    },
    /// The file is not the canonical history shape.
    ///
    /// The line and column are 1-based and point at what was refused, and the
    /// message names it -- the form, the field or the value -- because "syntax
    /// error" in a file a person may be editing by hand is not a diagnosis.
    History {
        /// The 1-based line the refusal was found on.
        line: usize,
        /// The 1-based column, in characters, on that line.
        column: usize,
        /// What was wrong, naming the form, field or value.
        message: String,
    },
    /// This build does not index that tree for that question.
    ///
    /// Not a fault and not a malformed request: the tree exists, its rows are in
    /// the index, and the question does not have an answer in terms of one integer
    /// id.  The `why` sentence is the one a person should read.
    Unindexed {
        /// The tree that was asked about.
        tree: Tree,
        /// Why this build cannot answer for it.
        why: &'static str,
    },
    /// The index was written by a newer build than this one.
    Version {
        /// The schema version the file declares.
        found: i64,
        /// The schema version this build writes.
        supported: i64,
    },
}

impl fmt::Display for StoreError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Database(error) => write!(formatter, "the index refused: {error}"),
            Self::Read { path, source } => write!(
                formatter,
                "the history file {} could not be read: {source}",
                path.display()
            ),
            Self::History {
                line,
                column,
                message,
            } => write!(formatter, "line {line}, column {column}: {message}"),
            Self::Unindexed { tree, why } => {
                write!(
                    formatter,
                    "the {tree} tree is not queried by this index: {why}"
                )
            }
            Self::Version { found, supported } => write!(
                formatter,
                "the index is version {found} and this build writes version {supported}, so it must be deleted and rebuilt"
            ),
        }
    }
}

impl std::error::Error for StoreError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Database(error) => Some(error),
            Self::Read { source, .. } => Some(source),
            Self::History { .. } | Self::Unindexed { .. } | Self::Version { .. } => None,
        }
    }
}

impl From<rusqlite::Error> for StoreError {
    /// SQLite's failure is this crate's database failure.
    ///
    /// The conversion exists so the SQL in [`crate::store`] can use `?` without
    /// wrapping every statement in a `map_err`, which would be the same sentence
    /// written twenty times.
    fn from(error: rusqlite::Error) -> Self {
        Self::Database(error)
    }
}

#[cfg(test)]
mod tests {
    use std::error::Error as _;

    use super::StoreError;
    use crate::tree::Tree;

    #[test]
    fn a_history_refusal_says_where_and_what() {
        let error = StoreError::History {
            line: 4,
            column: 12,
            message: "the node has no (id N) field".to_owned(),
        };
        assert_eq!(
            error.to_string(),
            "line 4, column 12: the node has no (id N) field"
        );
    }

    #[test]
    fn an_unindexed_tree_is_named_with_the_reason() {
        let error = StoreError::Unindexed {
            tree: Tree::Bookmark,
            why: "a bookmark's identity is its path",
        };
        assert_eq!(
            error.to_string(),
            "the bookmark tree is not queried by this index: a bookmark's identity is its path"
        );
    }

    #[test]
    fn a_newer_index_says_both_versions_and_the_way_out() {
        let error = StoreError::Version {
            found: 7,
            supported: 1,
        };
        assert!(error.to_string().contains("version 7"));
        assert!(error.to_string().contains("deleted and rebuilt"));
    }

    #[test]
    fn a_read_failure_keeps_the_operating_systems_reason() {
        let error = StoreError::Read {
            path: std::path::PathBuf::from("/nonexistent/history.sexp"),
            source: std::io::Error::from(std::io::ErrorKind::NotFound),
        };
        assert!(error.to_string().contains("/nonexistent/history.sexp"));
        assert!(
            error.source().is_some(),
            "the operating system's sentence is still reachable"
        );
    }
}
