// anansi-store -- M4-03's "done when", as tests against a real database file.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The derived index's contract, proved the way the task states it: delete the
//! database, rebuild it from a fixture s-expression, and the same search answers the
//! same ids, the same scores, in the same order.
//!
//! Every test here works on a real file in the temporary directory rather than on
//! an in-memory database, because "delete the database and rebuild it" is a
//! statement about a file: an in-memory store cannot be deleted, and a test that
//! never deletes anything proves a rebuild on a database nobody would ever need to
//! rebuild.

use std::path::{Path, PathBuf};
use std::time::Instant;

use anansi_store::{History, Row, Store, StoreError, Tree, Visit};

/// A path in the temporary directory that no other test of this binary uses.
///
/// The name carries the process id and the label, so two tests running side by side
/// cannot delete each other's database, and the file is removed by the guard
/// whichever way the test ends.
fn temporary(label: &str, extension: &str) -> TempFile {
    let path = std::env::temp_dir().join(format!(
        "anansi-store-{label}-{}-{}.{extension}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("the clock is after the epoch")
            .as_nanos()
    ));
    let _ = std::fs::remove_file(&path);
    TempFile(path)
}

/// A path that is deleted when the test ends, so a failing test leaves no database.
struct TempFile(PathBuf);

impl TempFile {
    /// The path itself.
    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
    }
}

/// A file committed beside this test.
fn fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name)
}

/// One search answer, as the values a rebuild must reproduce exactly.
///
/// The score is compared as its bits rather than as a float: two rebuilds of one
/// file must produce the *same* number, and a comparison that tolerated a rounding
/// difference would be a comparison that hides a changed index.
fn signature(rows: &[Row]) -> Vec<(i64, u64, String, String)> {
    rows.iter()
        .map(|row| {
            (
                row.id,
                row.score.to_bits(),
                row.title.clone(),
                row.url.clone(),
            )
        })
        .collect()
}

/// The ids of a walk, in the order it answered.
fn ids(visits: Vec<Visit>) -> Vec<i64> {
    visits.into_iter().map(|visit| visit.id).collect()
}

#[test]
fn a_rebuilt_index_answers_the_same_search() {
    // M4-03's own exit criterion: the index is derived, so losing it must cost
    // nothing.  The same fixture is rebuilt into a deleted database, and the search
    // the person would run answers the same ids, the same scores, in the same order.
    let database = temporary("same-search", "sqlite");
    let first = {
        let mut store = Store::open(database.path()).expect("a fresh index opens");
        assert_eq!(
            store
                .rebuild_from_file(fixture("history-branches.sexp"))
                .expect("the fixture is the canonical shape"),
            6,
            "the fixture holds six visits"
        );
        let rows = store
            .search(Tree::Visit, "browser", 10)
            .expect("the search answers");
        assert_eq!(rows.len(), 2, "two titles say browser: {rows:?}");
        signature(&rows)
    };

    // The whole point of a derived index: delete it.
    std::fs::remove_file(database.path()).expect("the database file is deleted");
    assert!(
        !database.path().exists(),
        "the test must actually delete the database"
    );

    let mut store = Store::open(database.path()).expect("opening the deleted path creates it");
    assert_eq!(
        ids(store
            .subtree(Tree::Visit, 1, None)
            .expect("the fresh index answers")),
        Vec::<i64>::new(),
        "an index rebuilt from nothing is empty before the rebuild"
    );
    assert_eq!(
        store
            .rebuild_from_file(fixture("history-branches.sexp"))
            .expect("the same file rebuilds"),
        6
    );
    let second = signature(
        &store
            .search(Tree::Visit, "browser", 10)
            .expect("the search answers after the rebuild"),
    );

    assert_eq!(
        first, second,
        "the same query must answer the same ids, scores and order after a rebuild"
    );
}

#[test]
fn a_rebuild_indexes_the_titles_and_urls_it_was_given() {
    let database = temporary("titles", "sqlite");
    let mut store = Store::open(database.path()).expect("a fresh index opens");
    store
        .rebuild_from_file(fixture("history-branches.sexp"))
        .expect("the fixture is the canonical shape");

    // A title with escaped quotes and one in another script survive the round trip
    // from the file, through SQLite, and back out of a search answer.
    let quoted = store
        .search(Tree::Visit, "lisp", 10)
        .expect("the search answers");
    assert_eq!(quoted.len(), 1, "one title says Lisp: {quoted:?}");
    assert_eq!(quoted[0].title, "A \"Lisp\" browser");

    let japanese = store
        .search(Tree::Visit, "日本語", 10)
        .expect("the search answers");
    assert_eq!(japanese.len(), 2, "two titles carry 日本語: {japanese:?}");

    // The URL is indexed too, so a page with an unremarkable title is still found
    // by its address.
    let by_url = store
        .search(Tree::Visit, "shared", 10)
        .expect("the search answers");
    assert_eq!(
        by_url.len(),
        2,
        "both visits of https://example.org/shared are indexed: {by_url:?}"
    );
}

#[test]
fn a_subtree_is_answered_in_pre_order() {
    let database = temporary("pre-order", "sqlite");
    let mut store = Store::open(database.path()).expect("a fresh index opens");
    store
        .rebuild_from_file(fixture("history-branches.sexp"))
        .expect("the fixture is the canonical shape");

    assert_eq!(
        ids(store
            .subtree(Tree::Visit, 1, None)
            .expect("the walk answers")),
        vec![1, 2, 3, 4, 5, 6],
        "pre-order is a node, then each child's whole subtree, children in visit order"
    );
    assert_eq!(
        ids(store
            .subtree(Tree::Visit, 4, None)
            .expect("the walk answers")),
        vec![4, 5, 6],
        "a subtree can start anywhere, not only at a root"
    );
    assert_eq!(
        ids(store
            .subtree(Tree::Visit, 1, Some(1))
            .expect("the walk answers")),
        vec![1, 2, 4],
        "a depth of one is the node and its children"
    );
    assert_eq!(
        ids(store.siblings(Tree::Visit, 2).expect("the siblings answer")),
        vec![4],
        "the left branch's sibling is the right branch"
    );

    // And the same walk is answered by a second index built from the same file,
    // which is what makes the order a property of the file rather than of one
    // database.
    let other = temporary("pre-order-again", "sqlite");
    let mut again = Store::open(other.path()).expect("a second fresh index opens");
    again
        .rebuild_from_file(fixture("history-branches.sexp"))
        .expect("the same file rebuilds");
    assert_eq!(
        ids(again
            .subtree(Tree::Visit, 1, None)
            .expect("the walk answers")),
        vec![1, 2, 3, 4, 5, 6]
    );
}

#[test]
fn ten_thousand_nodes_rebuild_and_search() {
    // M4-03's scale check: a real history is not three nodes, and a rebuild that
    // needed a second per node is a rebuild nobody runs.  The tree is a binary one --
    // node `n` hangs under `n / 2` -- so it is ten thousand nodes, deep enough to be
    // a tree and shallow enough to be a plausible session.
    const NODES: i64 = 10_000;
    let history = temporary("ten-thousand", "sexp");
    let mut text = String::from("(anansi-history\n (version 1)\n");
    for id in 1..=NODES {
        let parent = if id == 1 {
            "#f".to_owned()
        } else {
            (id / 2).to_string()
        };
        // Every hundredth page mentions Lisp, so a search has an answer whose size a
        // test can state instead of "some rows".
        let title = if id % 100 == 0 {
            format!("Page {id} — lisp notes")
        } else {
            format!("Page {id}")
        };
        text.push_str(&format!(
            " (node (id {id}) (parent {parent}) (url \"https://example.org/page/{id}\") (title \"{title}\") (at {}) (engine chromium) (visits 1))\n",
            1_769_000_000_i64 + id
        ));
    }
    text.push_str(")\n");
    std::fs::write(history.path(), text).expect("the generated history is writable");

    let database = temporary("ten-thousand", "sqlite");
    let mut store = Store::open(database.path()).expect("a fresh index opens");
    let started = Instant::now();
    let written = store
        .rebuild_from_file(history.path())
        .expect("ten thousand nodes rebuild");
    let rebuild = started.elapsed();
    assert_eq!(
        written,
        usize::try_from(NODES).expect("the count fits a usize")
    );

    let started = Instant::now();
    let rows = store
        .search(Tree::Visit, "lisp", 10)
        .expect("the search answers");
    let search = started.elapsed();
    assert_eq!(rows.len(), 10, "the limit bounds the answer: {rows:?}");
    assert_eq!(
        rows[0].id, NODES,
        "equal scores are broken by recency, so the newest matching page is first"
    );
    assert!(
        rows.windows(2).all(|pair| pair[0].score >= pair[1].score),
        "the answer is ordered by score: {rows:?}"
    );

    // A word nobody wrote is not found, and a walk over the whole tree is one query
    // rather than ten thousand.
    assert!(
        store
            .search(Tree::Visit, "nonexistent", 10)
            .expect("the search answers")
            .is_empty()
    );
    let matches = store
        .search(Tree::Visit, "lisp", 1_000)
        .expect("the search answers the whole match set");
    let started = Instant::now();
    let all = store
        .subtree(Tree::Visit, 1, None)
        .expect("the walk answers");
    let walk = started.elapsed();
    assert_eq!(
        all.len(),
        usize::try_from(NODES).expect("the count fits a usize"),
        "the root's subtree is every node of a binary tree"
    );

    eprintln!(
        "ten thousand nodes: {written} written in {rebuild:?}; {} matching rows with a limit of 1000 ({search:?} for the first 10); {} walked in {walk:?} of pre-order subtree",
        matches.len(),
        all.len()
    );
}

#[test]
fn a_malformed_s_expression_is_refused_naming_what_was_wrong() {
    let database = temporary("refusal", "sqlite");
    let mut store = Store::open(database.path()).expect("a fresh index opens");
    let refusal = store
        .rebuild_from_file(fixture("history-malformed.sexp"))
        .expect_err("the fixture writes a field version 1 does not have");
    let sentence = refusal.to_string();
    assert!(
        sentence.contains("canonical"),
        "the refusal names the field: {sentence}"
    );
    assert!(
        sentence.contains("line") && sentence.contains("column"),
        "the refusal says where it was found: {sentence}"
    );

    // Each of these is a file a person could hand-edit into being, and each is
    // refused for a different reason, named.
    for (text, needle) in [
        ("", "empty"),
        ("(anansi-outline (version 1))", "anansi-history"),
        ("(anansi-history (node (id 1)))", "version 1"),
        ("(anansi-history (version 2))", "version 2"),
        (
            "(anansi-history (version 1)) (anansi-history (version 1))",
            "more than one form",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent #f) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1) (depth 0)))",
            "depth",
        ),
        (
            "(anansi-history (version 1) (node (id x) (parent #f) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1)))",
            "whole number",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent #f) (url u) (title \"t\") (at 1) (engine chromium) (visits 1)))",
            "double quotes",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent #f) (url \"u",
            "not closed",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent #f) (url \"u\") (title \"t\") (at 1) (engine chromium)))",
            "visits",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent #f) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1)) (node (id 1) (parent #f) (url \"v\") (title \"t\") (at 2) (engine chromium) (visits 1)))",
            "share the id 1",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent 7) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1)))",
            "no node 7",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent 1) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1)))",
            "own parent",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent 2) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1)) (node (id 2) (parent 1) (url \"v\") (title \"t\") (at 2) (engine chromium) (visits 1)))",
            "own ancestor",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent #f) (parent #f) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1)))",
            "twice",
        ),
        (
            "(anansi-history (version 1) (node (id 1) (parent true) (url \"u\") (title \"t\") (at 1) (engine chromium) (visits 1)))",
            "#f",
        ),
        ("(anansi-history (version 1)", "closing paren"),
    ] {
        let refusal =
            History::parse(text).expect_err(&format!("this file must be refused: {text}"));
        assert!(
            matches!(refusal, StoreError::History { .. }),
            "{text:?} is refused as a file: {refusal}"
        );
        let sentence = refusal.to_string();
        assert!(
            sentence.contains(needle),
            "the refusal for {text:?} names {needle:?}: {sentence}"
        );
    }
}

#[test]
fn a_missing_history_file_is_a_sentence_and_not_a_panic() {
    let database = temporary("missing", "sqlite");
    let mut store = Store::open(database.path()).expect("a fresh index opens");
    let refusal = store
        .rebuild_from_file("/nonexistent/anansi-history.sexp")
        .expect_err("a file that is not there cannot be read");
    assert!(matches!(refusal, StoreError::Read { .. }));
    assert!(refusal.to_string().contains("anansi-history.sexp"));
    assert_eq!(
        ids(store
            .subtree(Tree::Visit, 1, None)
            .expect("the index still answers")),
        Vec::<i64>::new(),
        "a refused rebuild is an empty index, not a broken one"
    );
}
