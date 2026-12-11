// anansi-store -- the derived SQLite index of the browser's trees.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The derived index: anansi's trees, written to SQLite so they can be searched
//! (README.org, Section 4.5; task M4-03).
//!
//! # What this crate is, and what it is not
//!
//! The *core* owns the trees.  A visit, a bookmark and an outline are Scheme
//! values the Guile process holds, serialises and writes to disk; the canonical
//! form of each is a versioned s-expression, and that file is the truth.  This
//! crate is the other side of invariant 4: a *derived* copy, and it knows it.
//! Deleting the database loses nothing, because
//! [`Store::rebuild_from_file`] can put every visit back from the file the core
//! wrote, and the pair -- delete the file, open, rebuild -- is the whole
//! procedure.  There is no `delete_database` function for the same reason there
//! is no `restore_database` one: opening a path that is not there creates an
//! empty index, and a rebuild fills it.
//!
//! The index therefore holds no state the core does not have, answers no
//! question the core cannot answer without it, and is never the place a
//! decision is made.  It exists so that the questions that need an index -- what
//! did I visit that mentions this word, what is under this node, which pages
//! came from here -- are answered by SQLite and not by scanning a Scheme list.
//!
//! # The shape
//!
//! One table per tree, exactly the columns `docs/core.org` Section 4.5 names,
//! plus one FTS5 table over the titles and URLs of the visits:
//!
//! ```sql
//! visit        (id, parent, url, canonical, title, visited_at, engine, visits)
//! bookmark     (path, name, url, added, tags, checked_at, status, moved_to)
//! outline_node (store, node, parent, url, title, depth)
//! visit_fts    (title, url)      -- FTS5, one row per visit, keyed by its id
//! ```
//!
//! The visit tree is the one this build *queries*.  Its identity is an integer,
//! which is what the protocol's `tree.subtree`, `tree.siblings` and `tree.search`
//! carry, and it is the tree M4-03's task is about.  A bookmark's identity is its
//! path and an outline node's is `(store, node)`, so a query that named one of
//! them by one integer would be answering a different question than it was
//! asked; [`Store::subtree`], [`Store::siblings`] and [`Store::search`] refuse
//! those two trees by name ([`StoreError::Unindexed`]) rather than guess.  Their
//! rows are still written, because `tree.append` is the delta path for all three
//! trees and the bookmark and outline readers arrive with the tasks that produce
//! their files (M4-02, M6).
//!
//! # Migrations
//!
//! The schema's version is SQLite's own `PRAGMA user_version`, and the migrations
//! are a list of SQL batches in [`store`]: opening a store applies the ones it has
//! not applied yet, each inside a transaction that also moves the version, so a
//! half-applied migration cannot exist and opening the same file twice does
//! nothing the second time.  The list is forward-only: there is no down
//! migration, because a derived index never has to be downgraded -- it is
//! rebuilt.  A file written by a *newer* build is refused by name
//! ([`StoreError::Version`]) rather than read as if it were this one, since the
//! newer schema's columns would silently be missing here.
//!
//! # Refusals
//!
//! Every failure is a sentence a person can read, in [`StoreError`]: the
//! database could not be opened, migrated or read; the file could not be read;
//! the s-expression is not the canonical history shape, *named* by the form, the
//! field or the value that was wrong, with the line and column it was found at;
//! the tree asked about is not one this build indexes; or the index is newer than
//! this build.  Nothing in this crate panics on data it did not build itself.

#![deny(missing_docs)]
#![forbid(unsafe_code)]

pub mod error;
pub mod history;
pub mod node;
pub mod store;
pub mod tree;

pub use error::StoreError;
pub use history::History;
pub use node::{Bookmark, OutlineNode, Row, Visit};
pub use store::{SCHEMA_VERSION, Store};
pub use tree::Tree;
