// anansi-store -- which of the three trees a question is about.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The three trees of `docs/core.org` Section 4.5, as one closed name.
//!
//! The protocol speaks about a tree by name -- `"visit"`, `"bookmark"`,
//! `"outline"` -- and the index keys its tables by the same three names.  The
//! enum exists so a call site cannot misspell one, and so the mapping from the
//! protocol's name to this crate's table is stated once, here, instead of in
//! every SQL string.

use std::fmt;

/// One of the browser's trees.
///
/// The order is the order of `docs/core.org` Section 4.5 and of the protocol's
/// `tree` enum, so a reader can compare the three lists side by side.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Tree {
    /// The visit tree: one row per navigation (history).
    Visit,
    /// The bookmark tree: one row per bookmark, keyed by its path.
    Bookmark,
    /// The outline tree: one row per page a crawl found, keyed by `(store, node)`.
    Outline,
}

impl Tree {
    /// Every tree, in the order the schema lists them.
    pub const ALL: [Self; 3] = [Self::Visit, Self::Bookmark, Self::Outline];

    /// The tree's name on the wire, exactly as the schema spells it.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Visit => "visit",
            Self::Bookmark => "bookmark",
            Self::Outline => "outline",
        }
    }

    /// The tree a name means, or [`None`] for a name this build does not have.
    ///
    /// A caller that gets `None` has a request it must refuse, not a fourth tree:
    /// the schema's list is closed for the same reason the method list is.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|tree| tree.as_str() == name)
    }
}

impl fmt::Display for Tree {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

#[cfg(test)]
mod tests {
    use super::Tree;

    #[test]
    fn every_tree_is_its_own_name() {
        for tree in Tree::ALL {
            assert_eq!(Tree::from_name(tree.as_str()), Some(tree));
        }
    }

    #[test]
    fn a_name_outside_the_three_trees_is_not_a_tree() {
        assert_eq!(Tree::from_name("download"), None);
        assert_eq!(Tree::from_name("Visit"), None);
    }
}
