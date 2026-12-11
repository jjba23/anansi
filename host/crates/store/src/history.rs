// anansi-store -- the canonical history file, read.
//
// SPDX-License-Identifier: MIT
// Copyright © Josep Bigorra <jjbigorra@gmail.com>

//! The reader for the one file shape a rebuild accepts: `anansi-history`.
//!
//! `docs/core.org` Section 4.5 rule 1 makes an s-expression the canonical form of
//! the visit tree, and rule 3 makes a rebuild the only path that writes the index
//! from a file.  That path starts here: this module reads the file the core wrote,
//! and it reads *exactly* that shape and nothing else, because a permissive reader
//! is how a derived index quietly starts disagreeing with the file it claims to
//! derive from.
//!
//! ```text
//! (anansi-history
//!  (version 1)
//!  (node (id 12) (parent #f) (url "https://example.org/") (title "Example")
//!        (at 1769260323) (engine chromium) (visits 1))
//!  (node (id 13) (parent 12) (url "https://example.org/a") (title "A")
//!        (at 1769260331) (engine chromium) (visits 3)))
//! ```
//!
//! # The grammar, in full
//!
//! A file is one `(anansi-history ...)` form and nothing else: whitespace and
//! `;` comments before and after it, and a second form after its closing paren is
//! a refusal, not a second tree.  Inside it there is exactly one `(version 1)`
//! header and then any number of `(node ...)` forms.  A node carries exactly the
//! seven fields of Section 4.5's v0 tuple -- `id`, `parent`, `url`, `title`, `at`,
//! `engine`, `visits` -- each once, each with a value of the type the shape says:
//! `id`, `at` and `visits` whole numbers, `parent` a whole number or `#f`, `url`
//! and `title` strings, `engine` a bare symbol.  `canonical` is deliberately *not*
//! accepted: it is M4-04's field, and a reader that took it would be indexing a
//! column the core does not yet write.
//!
//! # Why the refusals are this fussy
//!
//! A rebuild *replaces* the visit table, so anything this reader silently skips is
//! history a person loses with no error to explain it.  Every refusal therefore
//! names what was wrong -- `(canonical ...)` is not a field, `(id ...)` is not a
//! whole number, node 13 names a parent the file does not have -- and says where,
//! by line and column, because the file is diffable and hand-editable and the
//! person reading the sentence is looking at it in an editor.

use std::collections::HashSet;
use std::path::{Path, PathBuf};

use crate::error::StoreError;
use crate::node::Visit;

/// The only `anansi-history` version this reader knows.
///
/// The number is the file's own, not the index's: a version 2 file is refused by
/// name rather than read as version 1, for the same reason a newer index is.
pub const HISTORY_VERSION: i64 = 1;

/// The node fields of `anansi-history` version 1, in the order the file writes
/// them.
///
/// It is a constant rather than a sentence built at each refusal so that the
/// error a person reads lists exactly the fields this reader accepts -- the two
/// cannot drift.
const FIELDS: [&str; 7] = ["id", "parent", "url", "title", "at", "engine", "visits"];

/// A parsed canonical history file: the version it declared and its visits.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct History {
    version: i64,
    visits: Vec<Visit>,
}

impl History {
    /// Read and parse the file at `path`.
    ///
    /// # Errors
    ///
    /// [`StoreError::Read`] when the file cannot be read as UTF-8 text (a missing
    /// file included), and [`StoreError::History`] when it is not the shape this
    /// module documents.
    pub fn read(path: impl AsRef<Path>) -> Result<Self, StoreError> {
        let path = path.as_ref();
        let text = std::fs::read_to_string(path).map_err(|source| StoreError::Read {
            path: PathBuf::from(path),
            source,
        })?;
        Self::parse(&text)
    }

    /// Parse a canonical history file already in memory.
    ///
    /// # Errors
    ///
    /// [`StoreError::History`] with the line, the column and a sentence naming what
    /// was refused.
    pub fn parse(text: &str) -> Result<Self, StoreError> {
        Reader::new(text).document()
    }

    /// The version the file declared.  It is [`HISTORY_VERSION`] whenever this
    /// reader returned a [`History`], because any other number is a refusal.
    #[must_use]
    pub fn version(&self) -> i64 {
        self.version
    }

    /// The file's visits, in the order it listed them.
    ///
    /// The order is the file's and not a traversal's: a rebuild writes the rows in
    /// it, and the traversal order of a query is decided by
    /// [`Store::subtree`](crate::Store::subtree), not by the file.
    #[must_use]
    pub fn visits(&self) -> &[Visit] {
        &self.visits
    }

    /// How many visits the file holds.
    #[must_use]
    pub fn len(&self) -> usize {
        self.visits.len()
    }

    /// Whether the file holds no visits at all.
    ///
    /// An empty file is legitimate -- a session that visited nothing still has a
    /// tree -- so it is a question, not a refusal.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.visits.is_empty()
    }
}

/// The node fields as they are read, before the seven are known to be there.
///
/// Every field is an `Option` because "the file did not write it" and "the file
/// wrote `#f`" are different answers that both have to be representable; the
/// assembly at the end is what turns the first into a refusal.
#[derive(Default)]
struct Fields {
    id: Option<i64>,
    parent: Option<Option<i64>>,
    url: Option<String>,
    title: Option<String>,
    at: Option<i64>,
    engine: Option<String>,
    visits: Option<i64>,
}

/// A 1-based line and column, as a refusal reports it.
type At = (usize, usize);

/// The reader: characters, a position, and the one refusal builder.
struct Reader<'a> {
    source: std::iter::Peekable<std::str::Chars<'a>>,
    line: usize,
    column: usize,
}

impl<'a> Reader<'a> {
    /// A reader at the start of `text`: line 1, column 1, nothing read.
    fn new(text: &'a str) -> Self {
        Self {
            source: text.chars().peekable(),
            line: 1,
            column: 1,
        }
    }

    /// The current position, for a refusal about something read later.
    fn at(&self) -> At {
        (self.line, self.column)
    }

    /// The next character, and advance past it.
    fn bump(&mut self) -> Option<char> {
        let character = self.source.next();
        if let Some(character) = character {
            if character == '\n' {
                self.line += 1;
                self.column = 1;
            } else {
                self.column += 1;
            }
        }
        character
    }

    /// The next character, without consuming it.
    fn peek(&mut self) -> Option<char> {
        self.source.peek().copied()
    }

    /// A refusal at the current position.
    fn fail<T>(&self, message: impl Into<String>) -> Result<T, StoreError> {
        fail_at(self.at(), message)
    }

    /// Skip whitespace and `;` comments, which is all the file has between its
    /// forms.
    fn skip_blanks(&mut self) {
        loop {
            match self.peek() {
                Some(character) if character.is_whitespace() => {
                    self.bump();
                }
                Some(';') => {
                    while let Some(character) = self.peek() {
                        if character == '\n' {
                            break;
                        }
                        self.bump();
                    }
                }
                _ => return,
            }
        }
    }

    /// Consume `expected` or refuse, naming what was found instead.
    fn expect(&mut self, expected: char, context: &str) -> Result<(), StoreError> {
        self.skip_blanks();
        match self.bump() {
            Some(character) if character == expected => Ok(()),
            Some(character) => self.fail(format!(
                "expected {expected:?} {context} and found {character:?}"
            )),
            None => self.fail(format!("the file ends before the {expected:?} {context}")),
        }
    }

    /// A bare name: a form's head, a field's name, a symbol value.
    fn read_name(&mut self, context: &str) -> Result<String, StoreError> {
        self.skip_blanks();
        let mut name = String::new();
        while let Some(character) = self.peek() {
            if character.is_whitespace() || matches!(character, '(' | ')' | ';') {
                break;
            }
            name.push(character);
            self.bump();
        }
        if name.is_empty() {
            return self.fail(format!("expected {context} and found no name"));
        }
        Ok(name)
    }

    /// A whole number, with its position, so a refusal can point at it.
    fn read_integer(&mut self, what: &str) -> Result<i64, StoreError> {
        let at = self.at();
        let mut text = String::new();
        self.skip_blanks();
        while let Some(character) = self.peek() {
            if character.is_whitespace() || matches!(character, '(' | ')') {
                break;
            }
            text.push(character);
            self.bump();
        }
        match text.parse::<i64>() {
            Ok(number) => Ok(number),
            Err(_) => fail_at(
                at,
                format!("({what} ...) is a whole number, and the file writes {text:?}"),
            ),
        }
    }

    /// A string literal, with the escapes the core's writer uses.
    fn read_string(&mut self, what: &str) -> Result<String, StoreError> {
        self.skip_blanks();
        match self.bump() {
            Some('"') => {}
            Some(character) => {
                return self.fail(format!(
                    "({what} ...) is a string in double quotes, and the file writes {character:?}"
                ));
            }
            None => return self.fail(format!("the file ends where ({what} ...) belongs")),
        }
        let mut text = String::new();
        loop {
            match self.bump() {
                Some('"') => return Ok(text),
                Some('\\') => match self.bump() {
                    Some('"') => text.push('"'),
                    Some('\\') => text.push('\\'),
                    Some('n') => text.push('\n'),
                    Some('t') => text.push('\t'),
                    Some('r') => text.push('\r'),
                    Some(character) => {
                        return self.fail(format!(
                            "\\{character} is not an escape this reader knows; a string may use \\\", \\\\, \\n, \\t and \\r"
                        ));
                    }
                    None => return self.fail("the file ends inside a string's escape"),
                },
                Some(character) => text.push(character),
                None => {
                    return self.fail(format!(
                        "the ({what} ...) string is not closed before the end of the file"
                    ));
                }
            }
        }
    }

    /// The whole file: one `anansi-history` form and nothing after it.
    fn document(&mut self) -> Result<History, StoreError> {
        self.skip_blanks();
        if self.peek().is_none() {
            return self.fail(
                "the file is empty; a rebuild reads one (anansi-history (version 1) (node ...)) form",
            );
        }
        self.expect('(', "before the form's head")?;
        let head = self.read_name("the file's form head")?;
        if head != "anansi-history" {
            return self.fail(format!(
                "the file's form is ({head} ...) and a rebuild reads (anansi-history ...)"
            ));
        }

        let mut version = None;
        let mut first = true;
        let mut nodes: Vec<(At, Visit)> = Vec::new();
        loop {
            self.skip_blanks();
            match self.peek() {
                Some(')') => {
                    self.bump();
                    break;
                }
                Some('(') => {
                    self.bump();
                    let head_at = self.at();
                    let name = self.read_name("a form's head")?;
                    // The header comes first in the shape `docs/core.org` writes, so a
                    // file that starts with a node is refused here rather than after
                    // its nodes have been read and the missing header found at the end:
                    // the sentence a person gets should point at the top of the file.
                    if first && name != "version" {
                        return fail_at(
                            head_at,
                            format!(
                                "the form starts with ({name} ...) and anansi-history version {HISTORY_VERSION} starts with its (version {HISTORY_VERSION}) header"
                            ),
                        );
                    }
                    first = false;
                    match name.as_str() {
                        "version" => {
                            if version.is_some() {
                                return fail_at(
                                    head_at,
                                    "the form declares (version N) twice; one header is enough",
                                );
                            }
                            let declared = self.read_integer("version")?;
                            self.expect(')', "after the version number")?;
                            if declared != HISTORY_VERSION {
                                return fail_at(
                                    head_at,
                                    format!(
                                        "the file declares anansi-history version {declared}, and this build reads version {HISTORY_VERSION}"
                                    ),
                                );
                            }
                            version = Some(declared);
                        }
                        "node" => nodes.push(self.node(head_at)?),
                        other => {
                            return self.fail(format!(
                                "({other} ...) is not a form anansi-history holds; it holds one (version N) and then a (node ...) per visit"
                            ));
                        }
                    }
                }
                Some(character) => {
                    return self.fail(format!(
                        "expected (version N) or (node ...) inside anansi-history and found {character:?}"
                    ));
                }
                None => {
                    return self.fail(
                        "the form ends before its closing paren; every (node ...) belongs inside (anansi-history ...)",
                    );
                }
            }
        }
        if version.is_none() {
            return self.fail(format!(
                "the form has no (version {HISTORY_VERSION}) header, which is how a file says what shape it is"
            ));
        }

        self.skip_blanks();
        if let Some(character) = self.peek() {
            return self.fail(format!(
                "the file holds more than one form: a rebuild reads one (anansi-history ...) and this one is followed by {character:?}"
            ));
        }

        check_adjacency(&nodes)?;
        Ok(History {
            version: HISTORY_VERSION,
            visits: nodes.into_iter().map(|(_, visit)| visit).collect(),
        })
    }

    /// One `(node ...)` form, whose `(` and head have been read.
    ///
    /// The position of the form's head travels back with the visit so that a
    /// refusal about the *file* -- a duplicate id, a parent that is not there --
    /// points at the node it is about instead of at line 1.
    fn node(&mut self, at: At) -> Result<(At, Visit), StoreError> {
        let mut fields = Fields::default();
        loop {
            self.skip_blanks();
            match self.peek() {
                Some(')') => {
                    self.bump();
                    break;
                }
                Some('(') => {
                    self.bump();
                    let field_at = self.at();
                    let name = self.read_name("a node field's name")?;
                    if !FIELDS.contains(&name.as_str()) {
                        return fail_at(
                            field_at,
                            format!(
                                "({name} ...) is not a field anansi-history version {HISTORY_VERSION} has; a node has {FIELDS:?}"
                            ),
                        );
                    }
                    self.set(&mut fields, &name, field_at)?;
                    self.expect(')', &format!("after ({name} ...)"))?;
                }
                Some(character) => {
                    return self.fail(format!(
                        "expected a (field value) inside (node ...) and found {character:?}"
                    ));
                }
                None => return self.fail("the (node ...) form ends before its closing paren"),
            }
        }
        Ok((at, assemble(fields, at)?))
    }

    /// Read one field's value into `fields`, refusing a second value for it.
    fn set(&mut self, fields: &mut Fields, name: &str, at: At) -> Result<(), StoreError> {
        match name {
            "id" => {
                let value = self.read_integer("id")?;
                duplicate(fields.id.is_some(), at, "id")?;
                fields.id = Some(value);
            }
            "parent" => {
                let value = self.parent()?;
                duplicate(fields.parent.is_some(), at, "parent")?;
                fields.parent = Some(value);
            }
            "url" => {
                let value = self.read_string("url")?;
                duplicate(fields.url.is_some(), at, "url")?;
                fields.url = Some(value);
            }
            "title" => {
                let value = self.read_string("title")?;
                duplicate(fields.title.is_some(), at, "title")?;
                fields.title = Some(value);
            }
            "at" => {
                let value = self.read_integer("at")?;
                duplicate(fields.at.is_some(), at, "at")?;
                fields.at = Some(value);
            }
            "engine" => {
                let value = self.read_name("(engine chromium)")?;
                duplicate(fields.engine.is_some(), at, "engine")?;
                fields.engine = Some(value);
            }
            "visits" => {
                let value = self.read_integer("visits")?;
                duplicate(fields.visits.is_some(), at, "visits")?;
                fields.visits = Some(value);
            }
            other => {
                return fail_at(
                    at,
                    format!("({other} ...) is not a node field this reader knows"),
                );
            }
        }
        Ok(())
    }

    /// A parent: a node id, or `#f` for a root.
    fn parent(&mut self) -> Result<Option<i64>, StoreError> {
        let at = self.at();
        let name = self.read_name("(parent N) or (parent #f)")?;
        if name == "#f" {
            return Ok(None);
        }
        match name.parse::<i64>() {
            Ok(id) => Ok(Some(id)),
            Err(_) => fail_at(
                at,
                format!("(parent ...) is a node's id or #f, and the file writes {name:?}"),
            ),
        }
    }
}

/// Refuse a field the same node wrote once already.
fn duplicate(taken: bool, at: At, name: &str) -> Result<(), StoreError> {
    if taken {
        return fail_at(at, format!("the node writes ({name} ...) twice"));
    }
    Ok(())
}

/// Turn seven read fields into a [`Visit`], refusing a missing one.
fn assemble(fields: Fields, at: At) -> Result<Visit, StoreError> {
    let missing = |name: &str| StoreError::History {
        line: at.0,
        column: at.1,
        message: format!("the node has no ({name} ...) field; a node has {FIELDS:?}"),
    };
    Ok(Visit {
        id: fields.id.ok_or_else(|| missing("id"))?,
        parent: fields.parent.ok_or_else(|| missing("parent"))?,
        url: fields.url.ok_or_else(|| missing("url"))?,
        canonical: None,
        title: fields.title.ok_or_else(|| missing("title"))?,
        visited_at: fields.at.ok_or_else(|| missing("at"))?,
        engine: fields.engine.ok_or_else(|| missing("engine"))?,
        visits: fields.visits.ok_or_else(|| missing("visits"))?,
    })
}

/// Check that the file is an adjacency list a tree can be walked from.
///
/// Four things are checked, and each is a file that would otherwise index into a
/// tree nobody can use: an id that is not a node (`0` and below are not node ids),
/// an id that two nodes share (the identity rule of an adjacency list broken), a
/// parent the file does not have (a truncated or hand-merged file), and a parent
/// chain that loops (a file whose nodes are each other's ancestors, which no
/// traversal can read).  The cycle check walks each chain once and remembers the
/// nodes it has already proved reach a root, so the whole pass is linear rather
/// than one walk per node.
fn check_adjacency(nodes: &[(At, Visit)]) -> Result<(), StoreError> {
    let mut ids: HashSet<i64> = HashSet::with_capacity(nodes.len());
    for (at, visit) in nodes {
        if visit.id < 1 {
            return fail_at(
                *at,
                format!(
                    "({} ...) is not an id: a node's id is a whole number from 1",
                    visit.id
                ),
            );
        }
        if !ids.insert(visit.id) {
            return fail_at(
                *at,
                format!(
                    "two nodes share the id {}; a file's ids are its nodes' identity",
                    visit.id
                ),
            );
        }
    }

    let by_id: std::collections::HashMap<i64, &Visit> =
        nodes.iter().map(|(_, visit)| (visit.id, visit)).collect();
    let mut reaches_a_root: HashSet<i64> = HashSet::with_capacity(nodes.len());
    for (at, visit) in nodes {
        if reaches_a_root.contains(&visit.id) {
            continue;
        }
        let mut walked: Vec<i64> = Vec::new();
        let mut seen: HashSet<i64> = HashSet::new();
        let mut current = visit;
        loop {
            if reaches_a_root.contains(&current.id) {
                break;
            }
            if !seen.insert(current.id) {
                return fail_at(
                    *at,
                    format!(
                        "node {} is its own ancestor: its parent chain loops ({})",
                        visit.id,
                        walked
                            .iter()
                            .map(i64::to_string)
                            .collect::<Vec<_>>()
                            .join(" -> ")
                    ),
                );
            }
            walked.push(current.id);
            let Some(parent) = current.parent else {
                break;
            };
            if parent == current.id {
                return fail_at(*at, format!("node {} is its own parent", current.id));
            }
            let Some(next) = by_id.get(&parent) else {
                return fail_at(
                    *at,
                    format!(
                        "node {} names {parent} as its parent, and the file has no node {parent}",
                        current.id
                    ),
                );
            };
            current = next;
        }
        reaches_a_root.extend(walked);
    }
    Ok(())
}

/// A refusal at a known position.
fn fail_at<T>(at: At, message: impl Into<String>) -> Result<T, StoreError> {
    Err(StoreError::History {
        line: at.0,
        column: at.1,
        message: message.into(),
    })
}
