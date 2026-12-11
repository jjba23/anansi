// anansi-store -- the rows of the index, as Rust values.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The three node shapes and one search row.
//!
//! Each struct is the column list of one table in `docs/core.org` Section 4.5,
//! field for field and in the same order, because that is the tuple the protocol
//! carries: a reader comparing the table, the struct and a wire message should be
//! able to do it line by line.  The structs are plain data -- public fields, no
//! builder, no validation -- because the values are the *core's* facts; the only
//! shape rule the index enforces is the one SQLite enforces (an id is an
//! integer, a url is text).

/// One navigation: a row of the visit tree.
///
/// `canonical` is the URL used for sibling merging (Section 4.5 rule 5) and is
/// `None` in this build, because the canonicaliser arrives with M4-04; the column
/// exists now so that adding it later is not a migration of the index but a value
/// in a row.
///
/// `visits` is how many times that page was visited through that node: M1-08 kept
/// it at 1 and M4-04's merge is what raises it, so the index stores what the core
/// says rather than counting navigations itself.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Visit {
    /// The node's id, unique in the visit tree: the identity a query names.
    pub id: i64,
    /// The parent node's id, or `None` for a root (a navigation with nothing before
    /// it, which is every session's first page).
    pub parent: Option<i64>,
    /// The URL that was actually visited, verbatim.
    pub url: String,
    /// The canonical URL used to merge siblings, when the core has one.
    pub canonical: Option<String>,
    /// The page's title, as the core recorded it; it may be empty.
    pub title: String,
    /// When the visit happened, in seconds since the Unix epoch, on the core's clock.
    pub visited_at: i64,
    /// The engine that rendered it, named as `docs/core.org` writes it ("chromium").
    pub engine: String,
    /// The visit count of this node, as the core's merge decided it.
    pub visits: i64,
}

/// One bookmark: a row of the bookmark tree.
///
/// A bookmark's identity is its `path` -- the folder chain and the node's own name
/// -- because that is what a bookmark tree uses for identity and what a move
/// rewrites.  It is one string rather than a parent id, which is also why this
/// tree takes no `subtree` query: see the crate documentation.
///
/// `tags` is the sequence of tag names.  It is stored as the comma-joined list the
/// bookmarks file itself writes, so a tag cannot contain a comma; that is the
/// `lenkesamler` file's own rule, not an invention of the index.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bookmark {
    /// The bookmark's path: its folders and name, and its identity in the tree.
    pub path: String,
    /// The name the person sees.
    pub name: String,
    /// The address it opens.
    pub url: String,
    /// When it was added, as the bookmarks file writes dates ("2026-02-11").
    pub added: String,
    /// Its tags, in the order the file lists them.
    pub tags: Vec<String>,
    /// When its link was last checked, in seconds since the Unix epoch, if it was.
    pub checked_at: Option<i64>,
    /// What the check found, if it ran: the status the bookmarks file records.
    pub status: Option<String>,
    /// Where the bookmark moved to, when the core recorded a move.
    pub moved_to: Option<String>,
}

/// One page a crawl found: a row of the outline tree.
///
/// The key is `(store, node)`, because two crawls are two outlines and a node id
/// only means something inside the store it was minted in.  That composite key is
/// why this tree takes no query by integer id: see the crate documentation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OutlineNode {
    /// The crawl's name: which outline the node belongs to.
    pub store: String,
    /// The node's id inside its store.
    pub node: i64,
    /// The node it was discovered from, or `None` for the crawl's root.
    pub parent: Option<i64>,
    /// The page's address.
    pub url: String,
    /// The page's title, as the crawl recorded it.
    pub title: String,
    /// How far from the root the crawl found it: 0 for the start page.
    pub depth: i64,
}

/// One row of a search answer: the visit, and how well it matched.
///
/// Only the id, the score, the title and the URL travel, because that is what a
/// prompt needs to draw a row and what the core needs to jump to it; the rest of
/// the visit is one `tree.subtree` away if the core wants it.
#[derive(Clone, Debug, PartialEq)]
pub struct Row {
    /// The id of the visit that matched.
    pub id: i64,
    /// The match's strength: `-bm25`, so a bigger number is a better match, and the
    /// values are comparable only within one answer.
    pub score: f64,
    /// The matching page's title.
    pub title: String,
    /// The matching page's URL.
    pub url: String,
}

/// A bookmark's tags as the one text column the index stores.
///
/// Joining with a comma is the bookmarks file's own spelling of a tag list, so an
/// index row and a line of `lenkesamler`'s file agree without a translation step;
/// it does mean a tag cannot contain a comma, which is the file's rule and not one
/// this index invents.
pub(crate) fn joined_tags(tags: &[String]) -> String {
    tags.join(",")
}

#[cfg(test)]
mod tests {
    use super::joined_tags;

    #[test]
    fn tags_become_the_commas_the_bookmarks_file_writes() {
        let tags = vec!["lisp".to_owned(), "web".to_owned()];
        assert_eq!(joined_tags(&tags), "lisp,web");
    }

    #[test]
    fn no_tags_is_an_empty_column_and_not_a_comma() {
        assert_eq!(joined_tags(&[]), "");
    }
}
