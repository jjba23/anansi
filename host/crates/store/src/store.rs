// anansi-store -- the index itself: migrations, appends, queries and a rebuild.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! [`Store`]: one SQLite database file, its schema, and every statement this
//! crate runs against it.
//!
//! Every SQL string in the workspace lives in this module (and its constants), so
//! that the host has no query to get wrong and the schema has exactly one author.
//! The three appends are the delta path the core drives one navigation at a time;
//! the three queries are what a prompt asks; the rebuild is the one path that
//! writes from a file (`docs/core.org` Section 4.5, rule 3).
//!
//! # Why the write statements are upserts
//!
//! `tree.append` is delta-first, which means the host applies the nodes it is
//! given and cannot assume it has never seen one: a core that restarted, a batch
//! that was retried, a title that changed after a load all re-send a node with an
//! id the index already has.  Each append therefore states the row it wants rather
//! than inserting a second copy, keyed by the tree's own identity -- a visit's
//! `id`, a bookmark's `path`, an outline node's `(store, node)` -- which is also
//! what makes a rebuild's result and an append's result the same index.
//!
//! # Why the traversal is ordered by a key, not by a scan
//!
//! `tree.subtree` must answer pre-order -- a node, then each of its children's
//! subtrees -- because that is the order a person reads a history branch in, and
//! because a test that compares two rebuilds has to compare an order and not a
//! set.  SQL has no pre-order walk built in, so the recursive query builds one: it
//! carries a zero-padded key path (`visited_at`, then `id`, joined per level) and
//! sorts by it.  Children are therefore ordered by when they were visited -- the
//! natural reading of a history tree -- and an id breaks a tie.

use std::path::Path;

use rusqlite::{Connection, OptionalExtension, params};

use crate::error::StoreError;
use crate::history::History;
use crate::node::{Bookmark, OutlineNode, Row, Visit, joined_tags};
use crate::tree::Tree;

/// The schema version this build writes, as SQLite's `PRAGMA user_version` holds
/// it.
///
/// It is the number of migrations this module lists, and it is public because a
/// diagnostic and a test both want to name it: a file whose `user_version` is
/// lower is migrated forward on open, and one whose version is higher is refused
/// ([`StoreError::Version`]).
pub const SCHEMA_VERSION: i64 = MIGRATIONS.len() as i64;

/// How deep a traversal may go before it is treated as a cycle.
///
/// A session branch that is 512 navigations deep is already longer than anything a
/// person browses in one sitting, and the recursive walk's ordering key grows with
/// the depth (it is the path, which is what makes the walk pre-order), so the
/// guard is deliberately a depth a real tree never reaches.  It exists for the one
/// shape the reader cannot always refuse -- an index someone filled by hand -- where
/// an unbounded recursive query would not stop.  A file with a looping parent chain
/// is refused by the reader outright; this is the second line.
pub const MAX_DEPTH: u32 = 512;

/// The migrations, oldest first, each an idempotent batch.
///
/// Index `n` belongs to `user_version` `n + 1`, and a batch is applied only when
/// the file's version is below that number, so a store created by this build and a
/// store created by a later one both open without re-running anything.  The SQL
/// uses `IF NOT EXISTS` as well, because a database someone deleted a migration
/// record from is better repaired than refused.
const MIGRATIONS: [&str; 1] = [r"
-- The visit tree: one row per navigation, exactly `docs/core.org' Section 4.5's
-- columns.  `parent` is deliberately not a foreign key: a rebuild may be handed a
-- tree whose nodes arrive in any order, and the adjacency check belongs to the
-- reader that read the whole file, not to each insert.
CREATE TABLE IF NOT EXISTS visit (
    id         INTEGER PRIMARY KEY,
    parent     INTEGER,
    url        TEXT    NOT NULL,
    canonical  TEXT,
    title      TEXT    NOT NULL,
    visited_at INTEGER NOT NULL,
    engine     TEXT    NOT NULL,
    visits     INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS visit_by_parent ON visit (parent);
CREATE INDEX IF NOT EXISTS visit_by_recency ON visit (visited_at);

-- The FTS5 index over a visit's title and URL.  Its rowid is the visit's id, so a
-- match is one join away from the row it names and a re-append replaces the
-- indexed text rather than adding a second copy.  `tree.append' and the rebuild
-- are its only writers, which is what keeps the two tables the same tree.
CREATE VIRTUAL TABLE IF NOT EXISTS visit_fts USING fts5 (title, url);

-- The bookmark tree: `path' is the bookmark's identity (its folders and name), so
-- it is the primary key a re-append upserts on.
CREATE TABLE IF NOT EXISTS bookmark (
    path       TEXT    PRIMARY KEY,
    name       TEXT    NOT NULL,
    url        TEXT    NOT NULL,
    added      TEXT    NOT NULL,
    tags       TEXT    NOT NULL,
    checked_at INTEGER,
    status     TEXT,
    moved_to   TEXT
);

-- The outline tree: a crawl's pages, keyed by (store, node) because a node id only
-- means something inside the store that minted it.
CREATE TABLE IF NOT EXISTS outline_node (
    store  TEXT    NOT NULL,
    node   INTEGER NOT NULL,
    parent INTEGER,
    url    TEXT    NOT NULL,
    title  TEXT    NOT NULL,
    depth  INTEGER NOT NULL,
    PRIMARY KEY (store, node)
);
CREATE INDEX IF NOT EXISTS outline_by_parent ON outline_node (store, parent);
"];

/// The append for one visit: state the row, keyed by its id.
const APPEND_VISIT: &str = "\
INSERT INTO visit (id, parent, url, canonical, title, visited_at, engine, visits)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
ON CONFLICT (id) DO UPDATE SET
    parent     = excluded.parent,
    url        = excluded.url,
    canonical  = excluded.canonical,
    title      = excluded.title,
    visited_at = excluded.visited_at,
    engine     = excluded.engine,
    visits     = excluded.visits";

/// The same visit in the FTS5 index, keyed by the same id.
const INDEX_VISIT: &str =
    "INSERT OR REPLACE INTO visit_fts (rowid, title, url) VALUES (?1, ?2, ?3)";

/// The append for one bookmark: state the row, keyed by its path.
const APPEND_BOOKMARK: &str = "\
INSERT INTO bookmark (path, name, url, added, tags, checked_at, status, moved_to)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
ON CONFLICT (path) DO UPDATE SET
    name       = excluded.name,
    url        = excluded.url,
    added      = excluded.added,
    tags       = excluded.tags,
    checked_at = excluded.checked_at,
    status     = excluded.status,
    moved_to   = excluded.moved_to";

/// The append for one outline node: state the row, keyed by `(store, node)`.
const APPEND_OUTLINE: &str = "\
INSERT INTO outline_node (store, node, parent, url, title, depth)
VALUES (?1, ?2, ?3, ?4, ?5, ?6)
ON CONFLICT (store, node) DO UPDATE SET
    parent = excluded.parent,
    url    = excluded.url,
    title  = excluded.title,
    depth  = excluded.depth";

/// The pre-order walk under one visit.
///
/// `?1` is the id the walk starts at and `?2` the deepest level it may reach: the
/// root is level 0, so a bound of 1 answers the node and its children.  The key is
/// the sort, and the `level < ?2` clause is both the depth bound and the cycle
/// guard (see [`MAX_DEPTH`]).
const SUBTREE: &str = "\
WITH RECURSIVE walk (id, parent, url, canonical, title, visited_at, engine, visits, level, key) AS (
    SELECT id, parent, url, canonical, title, visited_at, engine, visits, 0,
           printf('%020d.%020d', visited_at, id)
      FROM visit
     WHERE id = ?1
    UNION ALL
    SELECT v.id, v.parent, v.url, v.canonical, v.title, v.visited_at, v.engine, v.visits,
           walk.level + 1,
           walk.key || '/' || printf('%020d.%020d', v.visited_at, v.id)
      FROM visit v
      JOIN walk ON v.parent = walk.id
     WHERE walk.level < ?2
)
SELECT id, parent, url, canonical, title, visited_at, engine, visits
  FROM walk
 ORDER BY key";

/// The other children of one visit's parent, in visit order.
///
/// `parent IS ?1` rather than `parent = ?1`, because a root's parent is NULL: with
/// `=` the query would answer no siblings for the first page of a session, which is
/// exactly the branch a person is most likely to be looking at.
const SIBLINGS: &str = "\
SELECT id, parent, url, canonical, title, visited_at, engine, visits
  FROM visit
 WHERE parent IS ?1 AND id <> ?2
 ORDER BY visited_at, id";

/// The FTS5 match, ordered by its own rank and then by the tree's own facts.
///
/// `bm25` is FTS5's rank function, and it is *smaller* for a better match; the
/// answer negates it so that a bigger score is a better match everywhere in this
/// protocol (`prompt.rank`'s scores read the same way).  `visits` and then the
/// visit time break a tie, and the id breaks what is left: two rebuilds of one file
/// must answer in one order, so no part of the order may be SQLite's choice.
const SEARCH: &str = "\
SELECT v.id, v.title, v.url, bm25(visit_fts) AS bm
  FROM visit_fts
  JOIN visit v ON v.id = visit_fts.rowid
 WHERE visit_fts MATCH ?1
 ORDER BY bm, v.visits DESC, v.visited_at DESC, v.id
 LIMIT ?2";

/// One open index.
///
/// The connection is SQLite's, owned by this struct: a store is one file and one
/// writer (the host), which is the whole concurrency story v0 has.  Opening the
/// same path twice is two connections to one file and is not what this type is for.
#[derive(Debug)]
pub struct Store {
    connection: Connection,
}

impl Store {
    /// Open the index at `path`, creating and migrating it if it is not there.
    ///
    /// Opening a path that does not exist is how a deleted index comes back: the
    /// file is created, migrated to [`SCHEMA_VERSION`] and left empty, ready for
    /// [`Store::rebuild_from_file`].  That pair -- delete the file, open, rebuild --
    /// is the whole "delete the database" procedure, which is why there is no
    /// function for it.
    ///
    /// # Errors
    ///
    /// [`StoreError::Database`] when SQLite cannot open the file or the migrations
    /// fail, and [`StoreError::Version`] when the file was written by a newer build.
    pub fn open(path: impl AsRef<Path>) -> Result<Self, StoreError> {
        Self::prepare(Connection::open(path)?)
    }

    /// Open an index in memory: the whole schema, and nothing that outlives it.
    ///
    /// It is what a test uses, and what a caller that wants to rebuild and ask one
    /// question without touching a file uses.  The migrations are the same ones, so
    /// a query that works here works on disk.
    ///
    /// # Errors
    ///
    /// [`StoreError::Database`] when the in-memory database or a migration fails.
    pub fn open_in_memory() -> Result<Self, StoreError> {
        Self::prepare(Connection::open_in_memory()?)
    }

    /// Migrate a fresh connection and hand back the store.
    fn prepare(connection: Connection) -> Result<Self, StoreError> {
        migrate(&connection)?;
        Ok(Self { connection })
    }

    /// The schema version the open file is at.
    ///
    /// # Errors
    ///
    /// [`StoreError::Database`] when the pragma cannot be read.
    pub fn version(&self) -> Result<i64, StoreError> {
        user_version(&self.connection)
    }

    /// Add one visit to the index, or update the visit with that id.
    ///
    /// Idempotent by id: applying the same node twice leaves one row, and applying a
    /// node whose title changed leaves the newer text in both the table and the
    /// search index.
    ///
    /// # Errors
    ///
    /// [`StoreError::Database`] when the index refuses the row.
    pub fn append_visit(&mut self, visit: &Visit) -> Result<(), StoreError> {
        let transaction = self.connection.transaction()?;
        apply_visit(&transaction, visit)?;
        transaction.commit()?;
        Ok(())
    }

    /// Add one bookmark to the index, or update the bookmark with that path.
    ///
    /// # Errors
    ///
    /// [`StoreError::Database`] when the index refuses the row.
    pub fn append_bookmark(&mut self, bookmark: &Bookmark) -> Result<(), StoreError> {
        self.connection.execute(
            APPEND_BOOKMARK,
            params![
                bookmark.path,
                bookmark.name,
                bookmark.url,
                bookmark.added,
                joined_tags(&bookmark.tags),
                bookmark.checked_at,
                bookmark.status,
                bookmark.moved_to,
            ],
        )?;
        Ok(())
    }

    /// Add one outline node to the index, or update the node with that key.
    ///
    /// # Errors
    ///
    /// [`StoreError::Database`] when the index refuses the row.
    pub fn append_outline(&mut self, node: &OutlineNode) -> Result<(), StoreError> {
        self.connection.execute(
            APPEND_OUTLINE,
            params![
                node.store,
                node.node,
                node.parent,
                node.url,
                node.title,
                node.depth,
            ],
        )?;
        Ok(())
    }

    /// The subtree rooted at visit `id`, in pre-order.
    ///
    /// `depth` is how many edges below the root to include: `Some(0)` answers the
    /// node alone, `Some(1)` the node and its children, and `None` the whole
    /// subtree.  The order is pre-order -- a node, then each child's subtree,
    /// children in visit order -- which is what makes the answer a branch a person
    /// can read top to bottom, and a rebuild comparable node by node.
    ///
    /// # Errors
    ///
    /// [`StoreError::Unindexed`] for a tree this build does not query by id, and
    /// [`StoreError::Database`] when the index cannot answer.  An id the index does
    /// not have is an empty answer, not an error: a node that is gone has no
    /// subtree.
    pub fn subtree(
        &self,
        tree: Tree,
        id: i64,
        depth: Option<u32>,
    ) -> Result<Vec<Visit>, StoreError> {
        require_visit_tree(tree)?;
        let bound = depth.map_or(MAX_DEPTH, |depth| depth.min(MAX_DEPTH));
        let mut statement = self.connection.prepare(SUBTREE)?;
        let visits = statement
            .query_map(params![id, i64::from(bound)], read_visit)?
            .collect::<Result<Vec<Visit>, rusqlite::Error>>()?;
        Ok(visits)
    }

    /// The visit's siblings: the other children of its parent, in visit order.
    ///
    /// The node itself is not in the answer -- a sibling is another node -- and a
    /// root's siblings are the session's other roots, which is the branch a person
    /// most often wants beside the page they are on.
    ///
    /// # Errors
    ///
    /// [`StoreError::Unindexed`] for a tree this build does not query by id, and
    /// [`StoreError::Database`] when the index cannot answer.
    pub fn siblings(&self, tree: Tree, id: i64) -> Result<Vec<Visit>, StoreError> {
        require_visit_tree(tree)?;
        let parent: Option<i64> = self
            .connection
            .query_row(
                "SELECT parent FROM visit WHERE id = ?1",
                params![id],
                |row| row.get(0),
            )
            .optional()?
            .flatten();
        let mut statement = self.connection.prepare(SIBLINGS)?;
        let visits = statement
            .query_map(params![parent, id], read_visit)?
            .collect::<Result<Vec<Visit>, rusqlite::Error>>()?;
        Ok(visits)
    }

    /// Search one tree's titles and URLs for `query`, best match first.
    ///
    /// The query is split into words and each word is a prefix match, joined with
    /// AND: typing `lis bro` finds "a lisp browser", and no user text can be an
    /// FTS5 syntax error because every word is quoted.  An empty query -- or one
    /// with no letters or digits in it -- is not a search and answers nothing, which
    /// is how a cancelled prompt refresh is told apart from a miss.
    ///
    /// # Errors
    ///
    /// [`StoreError::Unindexed`] for a tree with no search index in this build, and
    /// [`StoreError::Database`] when the index cannot answer.
    pub fn search(&self, tree: Tree, query: &str, limit: u32) -> Result<Vec<Row>, StoreError> {
        require_visit_tree(tree)?;
        let Some(expression) = match_expression(query) else {
            return Ok(Vec::new());
        };
        let mut statement = self.connection.prepare(SEARCH)?;
        let rows = statement
            .query_map(params![expression, i64::from(limit)], |row| {
                let rank: f64 = row.get(3)?;
                Ok(Row {
                    id: row.get(0)?,
                    title: row.get(1)?,
                    url: row.get(2)?,
                    // `bm25` is smaller for a better match; the answer is a score a
                    // caller can compare the way it compares `prompt.rank`'s.
                    score: -rank,
                })
            })?
            .collect::<Result<Vec<Row>, rusqlite::Error>>()?;
        Ok(rows)
    }

    /// Replace the visit tree with the one in the canonical history file at `path`.
    ///
    /// The file is read and validated entirely before anything is written, and the
    /// write itself is one transaction: a file that is refused for any reason --
    /// not there, not UTF-8, not the shape, an id twice -- leaves the index exactly
    /// as it was, and a file that is accepted leaves it holding exactly that file's
    /// visits and nothing else.  The answer is how many visits were written, which
    /// is the number `--rebuild-index` prints.
    ///
    /// # Errors
    ///
    /// [`StoreError::Read`] when the file cannot be read, [`StoreError::History`]
    /// when it is not the canonical shape, and [`StoreError::Database`] when the
    /// transaction fails.
    pub fn rebuild_from_file(&mut self, path: impl AsRef<Path>) -> Result<usize, StoreError> {
        let history = History::read(path)?;
        let transaction = self.connection.transaction()?;
        transaction.execute("DELETE FROM visit", [])?;
        transaction.execute("DELETE FROM visit_fts", [])?;
        {
            let mut statement = transaction.prepare_cached(APPEND_VISIT)?;
            for visit in history.visits() {
                statement.execute(visit_parameters(visit))?;
            }
            let mut index = transaction.prepare_cached(INDEX_VISIT)?;
            for visit in history.visits() {
                index.execute(params![visit.id, visit.title, visit.url])?;
            }
        }
        transaction.commit()?;
        Ok(history.len())
    }
}

/// Why a query named a tree this build does not index for that question.
const NOT_A_VISIT_TREE: &str = "its nodes are keyed by more than one integer -- a bookmark by its path, an outline node by its store and node -- and this build answers the visit tree's queries";

/// Refuse a query about a tree this build does not answer for.
///
/// The refusal is a value and not a panic: the tree exists, its rows are written,
/// and the question simply has no answer in terms of one integer id yet.
fn require_visit_tree(tree: Tree) -> Result<(), StoreError> {
    if tree == Tree::Visit {
        return Ok(());
    }
    Err(StoreError::Unindexed {
        tree,
        why: NOT_A_VISIT_TREE,
    })
}

/// Apply the migrations the file has not had, forward-only.
fn migrate(connection: &Connection) -> Result<(), StoreError> {
    let mut version = user_version(connection)?;
    if version > SCHEMA_VERSION {
        return Err(StoreError::Version {
            found: version,
            supported: SCHEMA_VERSION,
        });
    }
    while version < SCHEMA_VERSION {
        let next = version + 1;
        let Some(sql) = MIGRATIONS.get(usize::try_from(version).unwrap_or(usize::MAX)) else {
            // Unreachable while `SCHEMA_VERSION` is the length of the list; stated as
            // a refusal rather than a panic so a mistake in this file is a sentence.
            return Err(StoreError::Database(rusqlite::Error::InvalidQuery));
        };
        let transaction = connection.unchecked_transaction()?;
        transaction.execute_batch(sql)?;
        transaction.pragma_update(None, "user_version", next)?;
        transaction.commit()?;
        version = next;
    }
    Ok(())
}

/// The file's schema version, as SQLite records it.
fn user_version(connection: &Connection) -> Result<i64, StoreError> {
    Ok(connection.pragma_query_value(None, "user_version", |row| row.get(0))?)
}

/// Write one visit's row and its indexed text, on any connection.
///
/// It is one function for the append and the rebuild because the two must produce
/// the same index: a rebuild that wrote the table differently from an append would
/// be an index whose answers depend on how it was filled.
fn apply_visit(connection: &Connection, visit: &Visit) -> Result<(), StoreError> {
    connection.execute(APPEND_VISIT, visit_parameters(visit))?;
    connection.execute(INDEX_VISIT, params![visit.id, visit.title, visit.url])?;
    Ok(())
}

/// One visit as the eight parameters [`APPEND_VISIT`] takes.
fn visit_parameters(visit: &Visit) -> [&dyn rusqlite::ToSql; 8] {
    [
        &visit.id,
        &visit.parent,
        &visit.url,
        &visit.canonical,
        &visit.title,
        &visit.visited_at,
        &visit.engine,
        &visit.visits,
    ]
}

/// One visit out of a row of [`SUBTREE`] or [`SIBLINGS`], in their column order.
fn read_visit(row: &rusqlite::Row<'_>) -> rusqlite::Result<Visit> {
    Ok(Visit {
        id: row.get(0)?,
        parent: row.get(1)?,
        url: row.get(2)?,
        canonical: row.get(3)?,
        title: row.get(4)?,
        visited_at: row.get(5)?,
        engine: row.get(6)?,
        visits: row.get(7)?,
    })
}

/// The FTS5 expression for a person's typing, or `None` when there is nothing to
/// search for.
///
/// Every word is quoted and given a `*`, so the expression is `"lis"* AND "bro"*`:
/// a prefix search, matching what a history prompt feels like, and one no user text
/// can break, because a quoted FTS5 string treats its contents as words rather than
/// as syntax.
fn match_expression(query: &str) -> Option<String> {
    let words: Vec<String> = query
        .split(|character: char| !character.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .map(|word| format!("\"{word}\"*"))
        .collect();
    if words.is_empty() {
        return None;
    }
    Some(words.join(" AND "))
}

#[cfg(test)]
mod tests {
    use super::{MAX_DEPTH, SCHEMA_VERSION, Store, match_expression};
    use crate::node::{Bookmark, OutlineNode, Visit};
    use crate::tree::Tree;

    /// A visit with every field stated, so a test can vary one of them.
    fn visit(id: i64, parent: Option<i64>, title: &str, url: &str, at: i64) -> Visit {
        Visit {
            id,
            parent,
            url: url.to_owned(),
            canonical: None,
            title: title.to_owned(),
            visited_at: at,
            engine: "chromium".to_owned(),
            visits: 1,
        }
    }

    #[test]
    fn a_fresh_store_is_at_the_written_schema_version() {
        let store = Store::open_in_memory().expect("an in-memory index opens");
        assert_eq!(
            store.version().expect("the version is readable"),
            SCHEMA_VERSION
        );
    }

    #[test]
    fn opening_the_same_file_twice_migrates_it_once() {
        let path = std::env::temp_dir().join(format!(
            "anansi-store-migrate-{}.sqlite",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&path);
        {
            let mut store = Store::open(&path).expect("the first open creates the file");
            store
                .append_visit(&visit(1, None, "One", "https://example.org/", 10))
                .expect("the append writes");
        }
        {
            let store = Store::open(&path).expect("the second open finds the schema");
            assert_eq!(store.version().expect("a version"), SCHEMA_VERSION);
            assert_eq!(
                store
                    .subtree(Tree::Visit, 1, None)
                    .expect("the row survived"),
                vec![visit(1, None, "One", "https://example.org/", 10)],
                "a second open must not re-run a migration over the rows it holds"
            );
        }
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn fts5_is_compiled_into_this_sqlite() {
        // The index's search is FTS5 and nothing else, so the build flag that turns
        // it on is a build-time dependency this test states outright: a `bundled'
        // SQLite that lost `-DSQLITE_ENABLE_FTS5' fails here rather than in a
        // person's prompt.
        let store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .connection
            .execute_batch("CREATE VIRTUAL TABLE probe USING fts5(body)")
            .expect("FTS5 must be compiled in");
    }

    #[test]
    fn appending_the_same_visit_twice_leaves_one_row() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .append_visit(&visit(1, None, "One", "https://example.org/", 10))
            .expect("the first append writes");
        store
            .append_visit(&visit(1, None, "One, renamed", "https://example.org/", 10))
            .expect("the second append is an update");
        assert_eq!(
            store
                .subtree(Tree::Visit, 1, None)
                .expect("the subtree answers"),
            vec![visit(1, None, "One, renamed", "https://example.org/", 10)],
            "an id is the visit's identity, so a re-append states the row"
        );
        assert_eq!(
            store
                .search(Tree::Visit, "renamed", 10)
                .expect("the search answers")
                .len(),
            1,
            "the indexed text is replaced, not duplicated"
        );
    }

    #[test]
    fn a_subtree_is_pre_order_and_bounded_by_its_depth() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        // 1 -> (2 -> 4, 3): a branch with two levels below the root.
        for node in [
            visit(1, None, "Root", "https://example.org/", 10),
            visit(2, Some(1), "Left", "https://example.org/left", 11),
            visit(3, Some(1), "Right", "https://example.org/right", 12),
            visit(4, Some(2), "Left's child", "https://example.org/left/1", 13),
        ] {
            store.append_visit(&node).expect("the append writes");
        }
        let ids = |visits: Vec<Visit>| visits.into_iter().map(|visit| visit.id).collect::<Vec<_>>();
        assert_eq!(
            ids(store.subtree(Tree::Visit, 1, None).expect("the walk")),
            vec![1, 2, 4, 3],
            "a subtree is a node and then each child's whole subtree"
        );
        assert_eq!(
            ids(store.subtree(Tree::Visit, 1, Some(0)).expect("the walk")),
            vec![1],
            "depth 0 is the node alone"
        );
        assert_eq!(
            ids(store.subtree(Tree::Visit, 1, Some(1)).expect("the walk")),
            vec![1, 2, 3],
            "depth 1 is the node and its children"
        );
    }

    #[test]
    fn a_subtree_of_a_cycle_stops_at_the_depth_bound() {
        // The reader refuses the files that could carry this, but a query on a
        // hand-made index must still terminate: the walk is bounded by MAX_DEPTH.
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .append_visit(&visit(1, Some(2), "A", "https://example.org/a", 10))
            .expect("the append writes");
        store
            .append_visit(&visit(2, Some(1), "B", "https://example.org/b", 11))
            .expect("the append writes");
        let walks = store
            .subtree(Tree::Visit, 1, None)
            .expect("a cycle must not hang");
        assert_eq!(
            walks.len(),
            usize::try_from(MAX_DEPTH).expect("the bound fits a usize") + 1,
            "the walk stops at the guard instead of looping"
        );
    }

    #[test]
    fn siblings_are_the_other_children_of_the_same_parent() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        for node in [
            visit(1, None, "Root", "https://example.org/", 10),
            visit(2, Some(1), "Left", "https://example.org/left", 11),
            visit(3, Some(1), "Right", "https://example.org/right", 12),
            visit(4, None, "Another root", "https://example.org/2", 13),
        ] {
            store.append_visit(&node).expect("the append writes");
        }
        assert_eq!(
            store
                .siblings(Tree::Visit, 2)
                .expect("the siblings answer")
                .into_iter()
                .map(|visit| visit.id)
                .collect::<Vec<_>>(),
            vec![3],
            "a sibling is another child of the same parent"
        );
        assert_eq!(
            store
                .siblings(Tree::Visit, 1)
                .expect("the siblings answer")
                .into_iter()
                .map(|visit| visit.id)
                .collect::<Vec<_>>(),
            vec![4],
            "a root's siblings are the session's other roots"
        );
    }

    #[test]
    fn a_search_answers_by_rank_and_then_by_how_often_a_page_was_visited() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        let mut visited = visit(4, None, "browser", "https://example.org/often", 13);
        visited.visits = 5;
        for node in [
            visit(1, None, "a lisp browser", "https://example.org/lisp", 10),
            visit(2, None, "lisp lisp lisp", "https://example.org/lisp2", 11),
            visit(3, None, "browser", "https://example.org/once", 12),
            visited,
        ] {
            store.append_visit(&node).expect("the append writes");
        }
        let ids = |rows: Vec<crate::Row>| rows.into_iter().map(|row| row.id).collect::<Vec<_>>();
        let ranked = store.search(Tree::Visit, "lisp", 10).expect("the search");
        assert_eq!(
            ids(store.search(Tree::Visit, "lisp", 10).expect("the search")),
            vec![2, 1],
            "the visit whose title says the word more often ranks first"
        );
        assert!(
            ranked[0].score >= ranked[1].score,
            "a bigger score is a better match: {ranked:?}"
        );
        // Two visits with the same title match equally well, so the tie is broken by
        // how often the page was visited: the one visited five times comes first.
        assert_eq!(
            ids(store
                .search(Tree::Visit, "browser", 10)
                .expect("the search")),
            vec![4, 3, 1],
            "an equal rank is broken by visits and then by recency"
        );
    }

    #[test]
    fn a_search_is_a_prefix_match_of_every_word() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .append_visit(&visit(
                1,
                None,
                "A Lisp browser",
                "https://example.org/",
                10,
            ))
            .expect("the append writes");
        for query in ["lis", "lisp bro", "LISP"] {
            assert_eq!(
                store
                    .search(Tree::Visit, query, 10)
                    .expect("the search answers")
                    .len(),
                1,
                "{query} matches the title"
            );
        }
        assert!(
            store
                .search(Tree::Visit, "lis nope", 10)
                .expect("the search answers")
                .is_empty(),
            "every word must match"
        );
    }

    #[test]
    fn a_search_with_nothing_to_look_for_answers_nothing() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .append_visit(&visit(1, None, "A page", "https://example.org/", 10))
            .expect("the append writes");
        for query in ["", "   ", "\"", "*-("] {
            assert!(
                store
                    .search(Tree::Visit, query, 10)
                    .expect("an empty query is not an error")
                    .is_empty(),
                "{query:?} is not a search"
            );
        }
    }

    #[test]
    fn a_search_needs_no_escaped_syntax_to_be_safe() {
        // Every word is quoted, so punctuation a person types cannot be FTS5 syntax:
        // each of these is a query that would be a syntax error unquoted.
        for query in ["a AND b", "title:x", "-lisp", "lisp*", "NEAR(a b)"] {
            assert!(match_expression(query).is_some(), "{query} is quotable");
        }
        assert_eq!(
            match_expression("lis bro"),
            Some("\"lis\"* AND \"bro\"*".to_owned())
        );
    }

    #[test]
    fn the_other_two_trees_are_written_and_refused_by_name() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .append_bookmark(&Bookmark {
                path: "Work/Lisp".to_owned(),
                name: "Lisp".to_owned(),
                url: "https://example.org/lisp".to_owned(),
                added: "2026-02-11".to_owned(),
                tags: vec!["lisp".to_owned(), "web".to_owned()],
                checked_at: None,
                status: None,
                moved_to: None,
            })
            .expect("a bookmark is written");
        store
            .append_outline(&OutlineNode {
                store: "example.org".to_owned(),
                node: 1,
                parent: None,
                url: "https://example.org/".to_owned(),
                title: "Example".to_owned(),
                depth: 0,
            })
            .expect("an outline node is written");
        for tree in [Tree::Bookmark, Tree::Outline] {
            for error in [
                store
                    .subtree(tree, 1, None)
                    .map(|_| ())
                    .expect_err("refused"),
                store.siblings(tree, 1).map(|_| ()).expect_err("refused"),
                store
                    .search(tree, "lisp", 10)
                    .map(|_| ())
                    .expect_err("refused"),
            ] {
                assert!(
                    matches!(error, crate::StoreError::Unindexed { tree: refused, .. } if refused == tree),
                    "{tree} is refused by name, got {error}"
                );
            }
        }
    }

    #[test]
    fn a_rebuild_replaces_the_visits_it_finds() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .append_visit(&visit(99, None, "Stale", "https://example.org/stale", 1))
            .expect("the append writes");
        let fixture = fixture_path("history-small.sexp");
        let count = store
            .rebuild_from_file(&fixture)
            .expect("the fixture is the canonical shape");
        assert_eq!(count, 3, "the fixture holds three visits");
        assert!(
            store
                .subtree(Tree::Visit, 99, None)
                .expect("the walk answers")
                .is_empty(),
            "a rebuild replaces the tree: the stale visit is gone"
        );
        assert_eq!(
            store
                .search(Tree::Visit, "stale", 10)
                .expect("the search answers")
                .len(),
            0,
            "and it is gone from the search index too"
        );
    }

    #[test]
    fn a_refused_rebuild_leaves_the_index_as_it_was() {
        let mut store = Store::open_in_memory().expect("an in-memory index opens");
        store
            .append_visit(&visit(1, None, "Kept", "https://example.org/kept", 10))
            .expect("the append writes");
        let broken =
            std::env::temp_dir().join(format!("anansi-store-broken-{}.sexp", std::process::id()));
        std::fs::write(
            &broken,
            "(anansi-history (version 1) (node (id 1) (url \"https://example.org/\")))",
        )
        .expect("the temporary file is writable");
        store
            .rebuild_from_file(&broken)
            .expect_err("the file has no (parent #f) and is refused");
        assert_eq!(
            store
                .subtree(Tree::Visit, 1, None)
                .expect("the walk answers"),
            vec![visit(1, None, "Kept", "https://example.org/kept", 10)],
            "a refused file must not empty the index it was going to replace"
        );
        let _ = std::fs::remove_file(&broken);
    }

    /// A file in this crate's `tests/fixtures` directory.
    fn fixture_path(name: &str) -> std::path::PathBuf {
        std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fixtures")
            .join(name)
    }
}
