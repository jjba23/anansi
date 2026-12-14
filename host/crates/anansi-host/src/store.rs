// anansi-host -- the derived index, and the messages that read and write it.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The host's half of the derived index (README.org, Section 4.5; task M4-03).
//!
//! The core owns the trees; the host owns the SQLite index derived from them.
//! `docs/core.org` Section 4.5 rule 3 makes the division precise: the core writes
//! the s-expression, the host applies the node deltas it is sent over IPC, and a
//! rebuild is the only path that writes the index from a file.  This module is the
//! host's side of all three: it opens the database lazily, decodes the five
//! messages that touch it, and turns the store's answers into the protocol's.
//!
//! # Why the store is opened lazily
//!
//! A session that never visits a page and never searches must not create an index
//! file, and a host that opened the database at start-up would fail to serve a
//! browser because a directory was not writable.  The path is therefore resolved
//! once -- `ANANSI_INDEX`, or `index.sqlite` in the runtime directory every other
//! session file lives in -- and the database itself is opened by the first message
//! that needs it.  A store that fails to open is not remembered as failed: the next
//! message tries again, so a directory that appears late is still usable.
//!
//! # Refusals
//!
//! Two kinds, and the difference matters to the core:
//!
//! - `malformed` when the params are not the shape `protocol/schema.json` declares:
//!   a tree this version does not have, a node tuple of the wrong length, an id
//!   that is not a whole number.  The `reason` names the field.
//! - `store-failed` when the index itself refused: it could not be opened, a
//!   rebuild's file is not the canonical shape, or SQLite said no.  The message is
//!   the store's own sentence, so the line and column of a refused file reaches the
//!   core instead of being flattened into "the index failed".
//!
//! A query about a tree this build does not index -- a bookmark's subtree, an
//! outline's search -- is `capability-missing` rather than either of those: the tree
//! exists and its rows are written, and the question has no answer in terms of one
//! integer id.  Naming it is what keeps the refusal a fact about this build instead
//! of a lie about the request.

use std::cell::RefCell;
use std::path::{Path, PathBuf};

use anansi_ipc::{ErrorBody, ErrorKind};
use anansi_platform::Platform as _;
use anansi_platform_linux::LinuxPlatform;
use anansi_store::{Bookmark, OutlineNode, Row, Store, StoreError, Tree, Visit};
use serde_json::{Map, Value, json};

/// The variable that names the index's database file.
///
/// It exists so a test, a diagnostic and a user can put the index somewhere else
/// without moving the runtime directory; a launcher sets it for its children when
/// it wants one file to outlive a session.
pub const INDEX_VARIABLE: &str = "ANANSI_INDEX";

/// The file name the index takes in the runtime directory.
pub const INDEX_FILE: &str = "index.sqlite";

/// The most nodes one `tree.append` may carry.
///
/// The one-mebibyte line is the real bound on what can arrive; this is the second,
/// explicit count bound, so a peer cannot ask the host to apply an unbounded batch
/// placed in a line that is otherwise legal.  A history large enough to need more
/// is rebuilt with `tree.rebuild`, not appended.
pub const MAX_NODES: usize = 4_096;

/// The most rows one `tree.search` may answer.
pub const MAX_LIMIT: u64 = 1_000;

/// The longest search query the method accepts, in Unicode scalar values.
pub const MAX_QUERY_CHARS: usize = 4_096;

/// The deepest subtree walk a caller may ask for.
///
/// It is the store's own guard, restated here because the *wire* must refuse a
/// depth the index would silently clamp: a caller that asked for a million levels
/// asked for something this build does not do, and answering a smaller walk without
/// saying so is the silent approximation this project refuses.
pub const MAX_DEPTH: u32 = 512;

/// The host's handle to the derived index: a path and, once something needs it, an
/// open store.
///
/// It is one handle for one session, shared by the request handler and the event
/// handler, which is why the open store sits behind a [`RefCell`]: the serving loop
/// is one thread that either answers a request or applies an event, and a mutex
/// would be a lock nothing contends for.
#[derive(Debug)]
pub struct Index {
    path: PathBuf,
    store: RefCell<Option<Store>>,
}

impl Index {
    /// A handle for the index at `path`, opened by the first message that needs it.
    #[must_use]
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            store: RefCell::new(None),
        }
    }

    /// A handle for the index the environment names, or the session's own.
    ///
    /// `ANANSI_INDEX` wins when it names a file; otherwise the platform crate's
    /// runtime directory holds `index.sqlite`, which is the same directory the
    /// socket and the session's other files live in.  A machine with no resolvable
    /// runtime directory falls back to the temporary directory, because an index is
    /// derived and a path someone else owns is worse than a private one.
    #[must_use]
    pub fn from_env() -> Self {
        Self::new(default_path())
    }

    /// The database path this handle names, whether or not it exists yet.
    #[must_use]
    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The open store, opening it if this is the first message that needs it.
    fn with_store<T>(
        &self,
        operation: &'static str,
        work: impl FnOnce(&mut Store) -> Result<T, StoreError>,
    ) -> Result<T, ErrorBody> {
        let mut slot = self.store.borrow_mut();
        let store = match slot.as_mut() {
            Some(store) => store,
            None => {
                let opened = Store::open(&self.path).map_err(|error| failed(operation, error))?;
                slot.insert(opened)
            }
        };
        work(store).map_err(|error| failed(operation, error))
    }

    /// Apply one `tree.append` event: write the nodes it carries into the index.
    ///
    /// The tree's own identity keys the write (a visit's id, a bookmark's path, an
    /// outline node's store and node), so a batch that arrives twice states the same
    /// rows.  Every node is decoded before the first one is written, so a batch with
    /// one bad tuple writes none of them; a *database* failure part way through a
    /// batch leaves the nodes before it applied, which is why every append is an
    /// upsert -- re-sending the batch is how a caller recovers, and it costs an
    /// update rather than a duplicate.
    ///
    /// # Errors
    ///
    /// `malformed` for params or nodes of the wrong shape, `store-failed` when the
    /// index refuses the rows.
    pub fn append(&self, payload: &Value) -> Result<(), ErrorBody> {
        let tree = tree_of(payload)?;
        let nodes = nodes_of(payload)?;
        match tree {
            Tree::Visit => {
                let visits = decode_each(nodes, visit_tuple)?;
                self.with_store("tree.append", |store| {
                    for visit in &visits {
                        store.append_visit(visit)?;
                    }
                    Ok(())
                })
            }
            Tree::Bookmark => {
                let bookmarks = decode_each(nodes, bookmark_tuple)?;
                self.with_store("tree.append", |store| {
                    for bookmark in &bookmarks {
                        store.append_bookmark(bookmark)?;
                    }
                    Ok(())
                })
            }
            Tree::Outline => {
                let outlines = decode_each(nodes, outline_tuple)?;
                self.with_store("tree.append", |store| {
                    for node in &outlines {
                        store.append_outline(node)?;
                    }
                    Ok(())
                })
            }
        }
    }

    /// Answer a `tree.subtree` request: the branch under one node, in pre-order.
    ///
    /// # Errors
    ///
    /// `malformed` for params of the wrong shape, `capability-missing` for a tree
    /// this build does not query, and `store-failed` when the index refuses.
    pub fn subtree(&self, params: &Value) -> Result<Value, ErrorBody> {
        let tree = tree_of(params)?;
        let id = id_of(params)?;
        let depth = depth_of(params)?;
        let visits = self.with_store("tree.subtree", |store| store.subtree(tree, id, depth))?;
        Ok(json!({ "nodes": visits.iter().map(visit_json).collect::<Vec<Value>>() }))
    }

    /// Answer a `tree.siblings` request: the other children of the node's parent.
    ///
    /// # Errors
    ///
    /// As [`Index::subtree`].
    pub fn siblings(&self, params: &Value) -> Result<Value, ErrorBody> {
        let tree = tree_of(params)?;
        let id = id_of(params)?;
        let visits = self.with_store("tree.siblings", |store| store.siblings(tree, id))?;
        Ok(json!({ "nodes": visits.iter().map(visit_json).collect::<Vec<Value>>() }))
    }

    /// Answer a `tree.search` request: the best matches, in ranking order.
    ///
    /// # Errors
    ///
    /// `malformed` for params of the wrong shape (including a query too long for the
    /// schema's bound), `capability-missing` for a tree with no search index in this
    /// build, and `store-failed` when the index refuses.
    pub fn search(&self, params: &Value) -> Result<Value, ErrorBody> {
        let tree = tree_of(params)?;
        let query = query_of(params)?;
        let limit = limit_of(params)?;
        let rows = self.with_store("tree.search", |store| store.search(tree, query, limit))?;
        Ok(json!({ "rows": rows.iter().map(row_json).collect::<Vec<Value>>() }))
    }

    /// Answer a `tree.rebuild` request: replace the visit tree with a file's.
    ///
    /// Only the visit tree has a canonical file this build can read: the bookmark
    /// tree's file is `lenkesamler`'s module and the outline's comes from a crawl
    /// (M4-02, M6).  Asking for either is `capability-missing` with the tree named,
    /// and answered before the file is touched, because a rebuild that read a visit
    /// file into the outline table would be a wrong answer rather than a refusal.
    ///
    /// # Errors
    ///
    /// `capability-missing` for a tree this build cannot rebuild, `malformed` for a
    /// request with no path, and `store-failed` when the file is not the canonical
    /// shape or SQLite refuses the transaction.
    pub fn rebuild(&self, params: &Value) -> Result<Value, ErrorBody> {
        let tree = tree_of(params)?;
        let path = path_of(params)?;
        if tree != Tree::Visit {
            return Err(ErrorBody::new(
                ErrorKind::CapabilityMissing,
                format!(
                    "the {tree} tree cannot be rebuilt in this build: only the visit tree has a canonical reader, an (anansi-history (version 1) (node ...)) form, and the bookmark and outline files arrive with the tasks that write them"
                ),
            )
            .with_reason("tree.rebuild"));
        }
        let nodes = self.with_store("tree.rebuild", |store| store.rebuild_from_file(&path))?;
        Ok(json!({ "nodes": nodes }))
    }
}

/// The index path the environment names, or the one a session owns.
#[must_use]
pub fn default_path() -> PathBuf {
    if let Some(named) = std::env::var_os(INDEX_VARIABLE).filter(|value| !value.is_empty()) {
        return PathBuf::from(named);
    }
    match LinuxPlatform::new().paths() {
        Ok(paths) => paths.runtime().join(INDEX_FILE),
        Err(_) => std::env::temp_dir().join(INDEX_FILE),
    }
}

/// Rebuild the index at `database` from `file`, answering how many nodes were
/// written.
///
/// It is [`Index::rebuild`] with no session around it: what `anansi-host
/// --rebuild-index` runs, and the same code path the method uses, so a file the
/// flag accepts is a file the method accepts.
///
/// # Errors
///
/// The store's own refusal, which the caller prints as its sentence.
pub fn rebuild(database: &Path, file: &Path) -> Result<usize, StoreError> {
    Store::open(database)?.rebuild_from_file(file)
}

/// A store refusal as the protocol's error body.
///
/// `Unindexed` becomes `capability-missing` and everything else `store-failed`:
/// the first is this build saying a question has no answer in terms of one integer
/// id, and the second is the index itself failing, which is a fault a person fixes
/// by deleting the database and rebuilding it.
fn failed(operation: &'static str, error: StoreError) -> ErrorBody {
    let kind = match error {
        StoreError::Unindexed { .. } => ErrorKind::CapabilityMissing,
        StoreError::Database(_) | StoreError::Read { .. } | StoreError::History { .. } => {
            ErrorKind::StoreFailed
        }
        StoreError::Version { .. } => ErrorKind::StoreFailed,
    };
    ErrorBody::new(kind, error.to_string()).with_reason(operation)
}

/// The `tree` a message names, or a malformed refusal naming it.
fn tree_of(params: &Value) -> Result<Tree, ErrorBody> {
    let object = object_of(params, "tree")?;
    let name = object.get("tree").and_then(Value::as_str).ok_or_else(|| {
        malformed(
            "tree",
            format!(
                "this message names no tree, and the protocol's are {}",
                names()
            ),
        )
    })?;
    Tree::from_name(name).ok_or_else(|| {
        malformed(
            "tree",
            format!(
                "{name:?} is not a tree this version has; the protocol's are {}",
                names()
            ),
        )
    })
}

/// The trees' names, for a refusal sentence.
fn names() -> String {
    Tree::ALL
        .iter()
        .map(|tree| tree.as_str())
        .collect::<Vec<&str>>()
        .join(", ")
}

/// The `nodes` array of a `tree.append` event.
fn nodes_of(payload: &Value) -> Result<&[Value], ErrorBody> {
    let object = object_of(payload, "nodes")?;
    let nodes = object
        .get("nodes")
        .and_then(Value::as_array)
        .ok_or_else(|| malformed("nodes", "tree.append's nodes are an array of node tuples"))?;
    if nodes.len() > MAX_NODES {
        return Err(malformed(
            "nodes",
            format!(
                "one tree.append carries at most {MAX_NODES} nodes, and this one carries {}; a whole history belongs to tree.rebuild",
                nodes.len()
            ),
        ));
    }
    Ok(nodes)
}

/// The `id` a query names.
fn id_of(params: &Value) -> Result<i64, ErrorBody> {
    let object = object_of(params, "id")?;
    match object.get("id").and_then(Value::as_i64) {
        Some(id) if id >= 1 => Ok(id),
        Some(id) => Err(malformed(
            "id",
            format!("a node's id is a whole number from 1, not {id}"),
        )),
        None => Err(malformed(
            "id",
            "the query names no node id, and every subtree and sibling question is about one",
        )),
    }
}

/// The optional `depth` a subtree query names.
fn depth_of(params: &Value) -> Result<Option<u32>, ErrorBody> {
    let object = object_of(params, "depth")?;
    match object.get("depth") {
        None | Some(Value::Null) => Ok(None),
        Some(value) => match value.as_u64() {
            Some(depth) if depth <= u64::from(MAX_DEPTH) => {
                Ok(Some(u32::try_from(depth).expect("the bound fits a u32")))
            }
            _ => Err(malformed(
                "depth",
                format!(
                    "a subtree walk is from 0 to {MAX_DEPTH} levels below the root, and this one names {value}"
                ),
            )),
        },
    }
}

/// The query a search carries.
fn query_of(params: &Value) -> Result<&str, ErrorBody> {
    let object = object_of(params, "query")?;
    let query = object
        .get("query")
        .and_then(Value::as_str)
        .ok_or_else(|| malformed("query", "a tree.search carries the text to search for"))?;
    if query.chars().count() > MAX_QUERY_CHARS {
        return Err(malformed(
            "query",
            format!(
                "a search query is at most {MAX_QUERY_CHARS} characters, and this one is longer"
            ),
        ));
    }
    Ok(query)
}

/// The top-N limit a search carries.
fn limit_of(params: &Value) -> Result<u32, ErrorBody> {
    let object = object_of(params, "limit")?;
    match object.get("limit").and_then(Value::as_u64) {
        Some(limit) if (1..=MAX_LIMIT).contains(&limit) => {
            Ok(u32::try_from(limit).expect("the bound fits a u32"))
        }
        Some(limit) => Err(malformed(
            "limit",
            format!("a search answers from 1 to {MAX_LIMIT} rows, not {limit}"),
        )),
        None => Err(malformed(
            "limit",
            "a tree.search names how many rows it wants, from 1 to 1000",
        )),
    }
}

/// The file a rebuild reads.
fn path_of(params: &Value) -> Result<String, ErrorBody> {
    let object = object_of(params, "path")?;
    let path = object
        .get("path")
        .and_then(Value::as_str)
        .filter(|path| !path.is_empty())
        .ok_or_else(|| {
            malformed(
                "path",
                "a tree.rebuild names the history file to read, and this request names none",
            )
        })?;
    Ok(path.to_owned())
}

/// `params` as an object, or a malformed refusal.
fn object_of<'a>(params: &'a Value, field: &str) -> Result<&'a Map<String, Value>, ErrorBody> {
    params.as_object().ok_or_else(|| {
        malformed(
            field,
            format!("this message's params are an object, not {params}"),
        )
    })
}

/// Decode every node of a batch, naming the one that is wrong.
fn decode_each<T>(
    nodes: &[Value],
    decode: impl Fn(&Value, usize) -> Result<T, ErrorBody>,
) -> Result<Vec<T>, ErrorBody> {
    nodes
        .iter()
        .enumerate()
        .map(|(index, node)| decode(node, index))
        .collect()
}

/// One visit tuple, in the column order of the visit table.
fn visit_tuple(node: &Value, index: usize) -> Result<Visit, ErrorBody> {
    let items = tuple(node, index, 8, "visit")?;
    let parent = match &items[1] {
        Value::Null => None,
        value => Some(integer(value, "parent", index)?),
    };
    Ok(Visit {
        id: integer(&items[0], "id", index)?,
        parent,
        url: text(&items[2], "url", index)?,
        canonical: match &items[3] {
            Value::Null => None,
            value => Some(text(value, "canonical", index)?),
        },
        title: text(&items[4], "title", index)?,
        visited_at: integer(&items[5], "visited_at", index)?,
        engine: text(&items[6], "engine", index)?,
        visits: integer(&items[7], "visits", index)?,
    })
}

/// One bookmark tuple, in the column order of the bookmark table.
fn bookmark_tuple(node: &Value, index: usize) -> Result<Bookmark, ErrorBody> {
    let items = tuple(node, index, 8, "bookmark")?;
    let tags = items[4]
        .as_array()
        .ok_or_else(|| {
            malformed(
                "nodes",
                format!("tree.append's bookmark {index} has tags that are not an array"),
            )
        })?
        .iter()
        .map(|tag| {
            tag.as_str().map(str::to_owned).ok_or_else(|| {
                malformed(
                    "nodes",
                    format!("tree.append's bookmark {index} has a tag that is not text"),
                )
            })
        })
        .collect::<Result<Vec<String>, ErrorBody>>()?;
    Ok(Bookmark {
        path: text(&items[0], "path", index)?,
        name: text(&items[1], "name", index)?,
        url: text(&items[2], "url", index)?,
        added: text(&items[3], "added", index)?,
        tags,
        checked_at: optional_integer(&items[5], "checked_at", index)?,
        status: optional_text(&items[6], "status", index)?,
        moved_to: optional_text(&items[7], "moved_to", index)?,
    })
}

/// One outline tuple, in the column order of the outline table.
fn outline_tuple(node: &Value, index: usize) -> Result<OutlineNode, ErrorBody> {
    let items = tuple(node, index, 6, "outline")?;
    Ok(OutlineNode {
        store: text(&items[0], "store", index)?,
        node: integer(&items[1], "node", index)?,
        parent: match &items[2] {
            Value::Null => None,
            value => Some(integer(value, "parent", index)?),
        },
        url: text(&items[3], "url", index)?,
        title: text(&items[4], "title", index)?,
        depth: integer(&items[5], "depth", index)?,
    })
}

/// One node as a tuple of at least `columns` values, or a refusal naming the tree.
fn tuple<'a>(
    node: &'a Value,
    index: usize,
    columns: usize,
    tree: &str,
) -> Result<&'a [Value], ErrorBody> {
    let items = node.as_array().ok_or_else(|| {
        malformed(
            "nodes",
            format!("tree.append's {tree} node {index} is a tuple, not {node}"),
        )
    })?;
    if items.len() < columns {
        return Err(malformed(
            "nodes",
            format!(
                "tree.append's {tree} node {index} has {} of the {columns} columns a {tree} has",
                items.len()
            ),
        ));
    }
    Ok(items)
}

/// One tuple column that must be a whole number.
fn integer(value: &Value, column: &str, index: usize) -> Result<i64, ErrorBody> {
    value.as_i64().ok_or_else(|| {
        malformed(
            "nodes",
            format!("tree.append's node {index} has a {column} that is not a whole number"),
        )
    })
}

/// One tuple column that must be text.
fn text(value: &Value, column: &str, index: usize) -> Result<String, ErrorBody> {
    value.as_str().map(str::to_owned).ok_or_else(|| {
        malformed(
            "nodes",
            format!("tree.append's node {index} has a {column} that is not text"),
        )
    })
}

/// One tuple column that may be absent.
fn optional_integer(value: &Value, column: &str, index: usize) -> Result<Option<i64>, ErrorBody> {
    match value {
        Value::Null => Ok(None),
        value => Ok(Some(integer(value, column, index)?)),
    }
}

/// One tuple column that may be absent and must otherwise be text.
fn optional_text(value: &Value, column: &str, index: usize) -> Result<Option<String>, ErrorBody> {
    match value {
        Value::Null => Ok(None),
        value => Ok(Some(text(value, column, index)?)),
    }
}

/// One visit as the tuple the protocol writes.
fn visit_json(visit: &Visit) -> Value {
    json!([
        visit.id,
        visit.parent,
        visit.url,
        visit.canonical,
        visit.title,
        visit.visited_at,
        visit.engine,
        visit.visits,
    ])
}

/// One search row as the protocol writes it.
fn row_json(row: &Row) -> Value {
    json!({
        "id": row.id,
        "score": row.score,
        "title": row.title,
        "url": row.url,
    })
}

/// A malformed-message refusal with the field in `reason`.
fn malformed(field: &str, message: impl Into<String>) -> ErrorBody {
    ErrorBody::new(ErrorKind::Malformed, message).with_reason(field)
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};
    use std::process::Command;

    use anansi_ipc::ErrorKind;
    use serde_json::{Value, json};

    use super::{Index, MAX_DEPTH, MAX_LIMIT, MAX_NODES, MAX_QUERY_CHARS};

    /// A file in the repository, from this crate's manifest directory.
    fn repository_file(relative: &str) -> String {
        let path = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../..")
            .join(relative);
        std::fs::read_to_string(&path)
            .unwrap_or_else(|error| panic!("cannot read {}: {error}", path.display()))
    }

    /// A directory of this test's own, removed when the test ends.
    struct Workspace(PathBuf);

    impl Workspace {
        fn new(label: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "anansi-index-{label}-{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .expect("the clock is after the epoch")
                    .as_nanos()
            ));
            std::fs::create_dir_all(&path).expect("a temporary directory");
            Self(path)
        }

        fn path(&self, name: &str) -> PathBuf {
            self.0.join(name)
        }

        fn database(&self) -> PathBuf {
            self.path("index.sqlite")
        }
    }

    impl Drop for Workspace {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// The canonical history fixture the store crate owns.
    ///
    /// It is the same file the store's own rebuild tests read, deliberately: a copy
    /// here would be a second fixture that can drift from the shape the reader
    /// accepts, and the point of this test is the host's half of that same file.
    fn history_fixture() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../store/tests/fixtures/history-small.sexp")
    }

    /// One visit tuple, as the core sends it.
    fn visit(id: i64, parent: Option<i64>, title: &str, at: i64) -> Value {
        json!([
            id,
            parent,
            format!("https://example.org/{id}"),
            null,
            title,
            at,
            "chromium",
            1
        ])
    }

    #[test]
    fn an_appended_visit_is_answered_by_the_queries_the_core_asks() {
        let workspace = Workspace::new("append");
        let index = Index::new(workspace.database());
        for node in [
            visit(1, None, "Example", 10),
            visit(2, Some(1), "A Lisp browser", 11),
            visit(3, Some(1), "Another page", 12),
        ] {
            index
                .append(&json!({"tree": "visit", "nodes": [node]}))
                .expect("a well-formed append is applied");
        }

        let subtree = index
            .subtree(&json!({"tree": "visit", "id": 1}))
            .expect("the subtree is answered");
        assert_eq!(
            subtree["nodes"]
                .as_array()
                .expect("nodes")
                .iter()
                .map(|node| node[0].as_i64().expect("an id"))
                .collect::<Vec<i64>>(),
            vec![1, 2, 3],
            "the answer is the branch in pre-order"
        );

        let siblings = index
            .siblings(&json!({"tree": "visit", "id": 2}))
            .expect("the siblings are answered");
        assert_eq!(siblings["nodes"][0][0], json!(3));

        let search = index
            .search(&json!({"tree": "visit", "query": "lisp", "limit": 10}))
            .expect("the search is answered");
        assert_eq!(search["rows"][0]["id"], json!(2));
        assert_eq!(search["rows"][0]["title"], json!("A Lisp browser"));
        assert!(
            search["rows"][0]["score"].is_number(),
            "a match carries the score it ranked with: {search}"
        );

        assert!(
            workspace.database().is_file(),
            "the first message that needed the index created it"
        );
    }

    #[test]
    fn an_append_is_idempotent_and_a_bad_node_writes_none_of_its_batch() {
        let workspace = Workspace::new("batch");
        let index = Index::new(workspace.database());
        let batch = json!({"tree": "visit", "nodes": [visit(1, None, "One", 10), visit(2, Some(1), "Two", 11)]});
        index.append(&batch).expect("the batch is applied");
        index
            .append(&batch)
            .expect("the same batch is applied again");
        assert_eq!(
            index
                .subtree(&json!({"tree": "visit", "id": 1}))
                .expect("the subtree is answered")["nodes"]
                .as_array()
                .map(Vec::len),
            Some(2),
            "a node sent twice states the same row"
        );

        // The second node of this batch is one column short, so the first must not be
        // written either: a half-applied batch is an index that matches neither what
        // was sent nor what it held.
        let broken = json!({"tree": "visit", "nodes": [visit(3, Some(1), "Three", 12), [4, 3]]});
        let refusal = index.append(&broken).expect_err("the batch is malformed");
        assert_eq!(refusal.kind, ErrorKind::Malformed);
        assert!(refusal.to_string().contains("node 1"), "{refusal}");
        assert_eq!(
            index
                .subtree(&json!({"tree": "visit", "id": 1}))
                .expect("the subtree is answered")["nodes"]
                .as_array()
                .map(Vec::len),
            Some(2),
            "the well-formed node of a refused batch was not written"
        );
    }

    #[test]
    fn a_rebuild_replaces_the_visits_and_answers_the_count() {
        let workspace = Workspace::new("rebuild");
        let index = Index::new(workspace.database());
        index
            .append(&json!({"tree": "visit", "nodes": [visit(99, None, "Stale", 1)]}))
            .expect("the stale visit is applied");
        let answer = index
            .rebuild(&json!({"tree": "visit", "path": history_fixture()}))
            .expect("the fixture is the canonical shape");
        assert_eq!(answer, json!({"nodes": 3}));
        assert!(
            index
                .search(&json!({"tree": "visit", "query": "stale", "limit": 10}))
                .expect("the search is answered")["rows"]
                .as_array()
                .is_some_and(Vec::is_empty),
            "a rebuild replaces the tree: the visit it did not carry is gone"
        );
    }

    #[test]
    fn the_other_two_trees_are_written_and_refused_by_name() {
        let workspace = Workspace::new("trees");
        let index = Index::new(workspace.database());
        index
            .append(&json!({
                "tree": "bookmark",
                "nodes": [["Work/Lisp", "Lisp", "https://example.org/lisp", "2026-02-11",
                           ["lisp", "web"], null, null, null]]
            }))
            .expect("a bookmark is applied");
        index
            .append(&json!({
                "tree": "outline",
                "nodes": [["example.org", 1, null, "https://example.org/", "Example", 0]]
            }))
            .expect("an outline node is applied");

        // The rows are written; the questions are refused, each by the name of the
        // tree it is about, because those nodes are not keyed by one integer id.
        for tree in ["bookmark", "outline"] {
            let answers = vec![
                index.subtree(&json!({"tree": tree, "id": 1})),
                index.siblings(&json!({"tree": tree, "id": 1})),
                index.search(&json!({"tree": tree, "query": "lisp", "limit": 10})),
                index.rebuild(&json!({"tree": tree, "path": history_fixture()})),
            ];
            for answer in answers {
                let refusal = answer.expect_err("a question about this tree is refused");
                assert_eq!(
                    refusal.kind,
                    ErrorKind::CapabilityMissing,
                    "{tree} is refused by name, got {refusal}"
                );
                assert!(
                    refusal.to_string().contains(tree),
                    "the refusal names the tree: {refusal}"
                );
            }
        }
    }

    #[test]
    fn malformed_params_name_the_field() {
        let workspace = Workspace::new("malformed");
        let index = Index::new(workspace.database());
        for (answer, field) in [
            (index.subtree(&json!({})), "tree"),
            (index.subtree(&json!({"tree": "download", "id": 1})), "tree"),
            (index.subtree(&json!({"tree": "visit", "id": "one"})), "id"),
            (index.subtree(&json!({"tree": "visit", "id": 0})), "id"),
            (
                index.subtree(&json!({"tree": "visit", "id": 1, "depth": MAX_DEPTH + 1})),
                "depth",
            ),
            (
                index.search(&json!({"tree": "visit", "query": "x", "limit": 0})),
                "limit",
            ),
            (
                index.search(&json!({"tree": "visit", "query": 7, "limit": 1})),
                "query",
            ),
            (index.search(&json!({"tree": "visit", "limit": 1})), "query"),
            (index.rebuild(&json!({"tree": "visit"})), "path"),
            (
                index
                    .append(&json!({"tree": "visit", "nodes": {}}))
                    .map(|()| Value::Null),
                "nodes",
            ),
            (
                index.append(&json!({"nodes": []})).map(|()| Value::Null),
                "tree",
            ),
        ] {
            let refusal = answer.expect_err("these params are malformed");
            assert_eq!(refusal.kind, ErrorKind::Malformed, "{refusal}");
            assert_eq!(
                refusal.reason.as_deref(),
                Some(field),
                "the refusal names the field: {refusal}"
            );
        }
    }

    #[test]
    fn a_store_that_cannot_open_is_one_named_failure_and_not_a_panic() {
        // A directory is not a database: SQLite refuses to open it, and that refusal
        // has to reach the core as `store-failed` with a sentence, because a panic
        // here would take the whole browser down for a bad path.
        let workspace = Workspace::new("failure");
        let index = Index::new(workspace.path("not-a-database"));
        std::fs::create_dir_all(index.path()).expect("the path is a directory");
        let refusal = index
            .search(&json!({"tree": "visit", "query": "lisp", "limit": 10}))
            .expect_err("a directory cannot be opened as an index");
        assert_eq!(refusal.kind, ErrorKind::StoreFailed);
        assert_eq!(refusal.reason.as_deref(), Some("tree.search"));
        assert!(
            !refusal.to_string().is_empty(),
            "the failure carries the store's sentence"
        );
    }

    #[test]
    fn a_refused_rebuild_carries_the_stores_sentence() {
        let workspace = Workspace::new("refused");
        let index = Index::new(workspace.database());
        let broken = workspace.path("broken.sexp");
        std::fs::write(&broken, "(anansi-history (version 1)").expect("the file is writable");
        let refusal = index
            .rebuild(&json!({"tree": "visit", "path": broken}))
            .expect_err("a truncated form is refused");
        assert_eq!(refusal.kind, ErrorKind::StoreFailed);
        let sentence = refusal.to_string();
        assert!(
            sentence.contains("line 1") && sentence.contains("column"),
            "the file's position reaches the core: {sentence}"
        );
    }

    #[test]
    fn the_schema_bounds_are_the_handler_bounds() {
        let schema: Value = serde_json::from_str(&repository_file("protocol/schema.json"))
            .expect("the protocol schema is JSON");
        let methods = &schema["$defs"]["methods"];
        assert_eq!(
            methods["tree.search"]["params"]["properties"]["limit"]["maximum"].as_u64(),
            Some(MAX_LIMIT),
            "the answer's row bound is stated twice; a drift test keeps the copies equal"
        );
        assert_eq!(
            methods["tree.search"]["params"]["properties"]["query"]["maxLength"].as_u64(),
            Some(MAX_QUERY_CHARS as u64),
            "the query bound is stated twice; a drift test keeps the copies equal"
        );
        assert_eq!(
            methods["tree.subtree"]["params"]["properties"]["depth"]["maximum"].as_u64(),
            Some(u64::from(MAX_DEPTH)),
            "the walk bound is stated twice; a drift test keeps the copies equal"
        );
        assert_eq!(
            methods["tree.rebuild"]["params"]["properties"]["path"]["minLength"].as_u64(),
            Some(1),
            "a rebuild always names a file"
        );
        assert_eq!(
            methods["tree.rebuild"]["result"]["properties"]["nodes"]["minimum"].as_u64(),
            Some(0),
            "a rebuild of an empty history writes no nodes and is not an error"
        );
        assert_eq!(
            schema["$defs"]["events"]["tree.append"]["properties"]["nodes"]["maxItems"].as_u64(),
            Some(MAX_NODES as u64),
            "the batch bound is stated twice; a drift test keeps the copies equal"
        );
    }

    #[test]
    fn the_fixture_shows_what_the_handler_answers() {
        // The protocol's own corpus, replayed through this handler: every request of
        // valid-m4.jsonl is answered with exactly the value (or the refusal kind) the
        // fixture shows, so the corpus cannot drift into fiction.  It is the same test
        // M2-02's ranker has, and it is the reason the fixture's score is a recorded
        // number rather than a placeholder.
        let fixture = repository_file("protocol/fixtures/valid-m4.jsonl");
        let workspace = Workspace::new("fixture");
        let index = Index::new(workspace.database());
        let messages: Vec<Value> = fixture
            .lines()
            .map(|line| serde_json::from_str(line).expect("the fixture is JSON"))
            .collect();
        // The fixture's rebuilds name the session's own files, which do not exist in a
        // test.  The one it accepts is answered from the store's three-node fixture and
        // the one it refuses from a file that is not the canonical shape, so the counts
        // and the kinds the corpus shows are the ones this handler produces.
        let history = history_fixture();
        assert!(
            history.is_file(),
            "the store's fixture is beside this test: {}",
            history.display()
        );
        let broken = workspace.path("broken.sexp");
        std::fs::write(&broken, "(anansi-history (version 1)").expect("a broken history");

        for message in &messages {
            if message.get("event").is_some() {
                // The events come first, and applying them is what makes the queries
                // below answer what the fixture says they answer.  Only a tree.append
                // is this module's: the corpus also carries the download table's
                // traffic (M4-09), which belongs to the browser and never reaches the
                // derived index.
                if message["event"] != json!("tree.append") {
                    continue;
                }
                index
                    .append(message)
                    .unwrap_or_else(|error| panic!("the fixture event is applied: {error}"));
                continue;
            }
            let Some(method) = message.get("method").and_then(Value::as_str) else {
                // An answer line; it is what the request above it is compared with.
                continue;
            };
            if !matches!(
                method,
                "tree.subtree" | "tree.siblings" | "tree.search" | "tree.rebuild"
            ) {
                // The corpus also carries the download methods, whose answers are the
                // browser's and not this handler's (M4-09).
                continue;
            }
            let shown = messages
                .iter()
                .find(|candidate| candidate["id"] == message["id"] && candidate.get("ok").is_some())
                .expect("the fixture answers every request");
            let params = message["params"].clone();
            let answer = match method {
                "tree.subtree" => index.subtree(&params),
                "tree.siblings" => index.siblings(&params),
                "tree.search" => index.search(&params),
                "tree.rebuild" => {
                    let path = if shown["ok"] == json!(true) {
                        &history
                    } else {
                        &broken
                    };
                    index.rebuild(&json!({"tree": params["tree"], "path": path}))
                }
                other => panic!("{other} is not one of this module's methods"),
            };
            match answer {
                Ok(value) if shown["ok"] == json!(true) => assert_eq!(
                    value, shown["value"],
                    "the fixture's answer and the handler's must be the same value for {params}"
                ),
                Ok(value) => panic!("the handler answered {value} where the fixture refuses"),
                Err(error) => {
                    assert_eq!(
                        shown["ok"],
                        json!(false),
                        "the fixture answered {params} and the handler refused it: {error}"
                    );
                    assert_eq!(
                        shown["error"]["kind"],
                        json!(error.kind.as_str()),
                        "the fixture's refusal kind and the handler's must agree"
                    );
                }
            }
        }
    }

    /// The `anansi-host` binary, beside the test executable cargo built.
    fn host_binary() -> PathBuf {
        let mut path = std::env::current_exe().expect("the test executable has a path");
        path.pop();
        if path.file_name().is_some_and(|name| name == "deps") {
            path.pop();
        }
        let binary = path.join(format!("anansi-host{}", std::env::consts::EXE_SUFFIX));
        assert!(
            binary.is_file(),
            "{} is missing: cargo builds the package's binaries for its tests",
            binary.display()
        );
        binary
    }

    #[test]
    fn the_cli_rebuilds_the_same_search_after_the_database_is_deleted() {
        // The task's own exit criterion, through the real program: `anansi-host
        // --rebuild-index FILE` twice, with the database deleted in between, and the
        // same search answered from the store's own API both times.
        let workspace = Workspace::new("cli");
        let database = workspace.database();
        let mut answers = Vec::new();
        for run in 0..2 {
            let output = Command::new(host_binary())
                .arg("--rebuild-index")
                .arg(history_fixture())
                .arg("--database")
                .arg(&database)
                .env_remove("ANANSI_IPC_SOCKET")
                .env_remove("ANANSI_IPC_TOKEN")
                .output()
                .expect("the host binary runs");
            assert!(
                output.status.success(),
                "run {run} must exit 0: {}",
                String::from_utf8_lossy(&output.stderr)
            );
            let printed = String::from_utf8(output.stdout).expect("the count is UTF-8");
            let count = printed
                .split_whitespace()
                .nth(1)
                .expect("the program prints its count as the second word");
            assert_eq!(count, "3", "the fixture holds three nodes: {printed}");

            let store = anansi_store::Store::open(&database).expect("the rebuilt index opens");
            let rows = store
                .search(anansi_store::Tree::Visit, "lisp", 10)
                .expect("the search answers");
            answers.push(
                rows.iter()
                    .map(|row| (row.id, row.score.to_bits(), row.title.clone()))
                    .collect::<Vec<_>>(),
            );

            std::fs::remove_file(&database).expect("the database is deleted between runs");
            assert!(
                !database.exists(),
                "run {run} must delete the index it wrote"
            );
        }
        assert_eq!(
            answers[0], answers[1],
            "the same file rebuilt into a deleted database answers the same search"
        );
        assert!(
            !answers[0].is_empty(),
            "the search found the fixture's pages: {answers:?}"
        );
    }
}
