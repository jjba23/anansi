# ADR-052 — the completion stack is the core's

- Status: accepted
- Date: 2026-12-12
- Milestone: M5 (before permissions, because every later prompt uses it)
- Related: ADR-043 (the window is a process), ADR-051 (the mode line is the
  core's), M2-01 (the prompt buffer), M2-02 (host-side ranking), M2-03 (prompt
  commands), invariant 4 (one writer per state), invariant 11 (policy is
  compiled, not interpreted per event)

## Context

The prompt buffer (M2-01) was a vertical list with a case-insensitive substring
filter over a row's title and detail, and the commands built on it were single
purpose: `open` for a location, `switch-buffer` for a buffer, `history-search`
for a visit, `bookmark-jump` for a bookmark, `M-x` for a command.

Each asked its own question well, and none of them answered the question a
person actually has in front of a browser: *where is the thing I half remember?*

Emacs solved that question with a stack of four packages — Vertico for a
vertical list with a live count, Orderless for words in any order, Marginalia
for a fact beside each candidate, and Consult for one prompt that searches
several sources — and the users of anansi are the same people.

They expect that stack, not a browser's autocomplete.

The host already had a ranker (M2-02): a port of `hittir`'s fuzzy scorer behind
`prompt.rank`, for a source too large to scan in Scheme.

It scores the characters of a query in order, which is a different question from
"every word, in any order", and it is an IPC round trip, which is the wrong cost
for the prompts a keystroke edits.  The core already owned the prompt's rows,
selection, marks, actions and previews.

The missing part was a style, a margin and a composition, not a second engine.

## Options

1. **Port the four Emacs packages literally.**  They are Emacs Lisp bound to the
   minibuffer, overlays and a completion table with a hundred hooks.

   The shapes do not survive the copy: anansi's chrome draws one snapshot the
   core sends, and a mode is a Scheme file, not a package with a global minor
   mode.  A literal port would put Emacs's UI model inside a browser that has
   its own.
2. **Put the matching in the host, next to `prompt.rank`.**  The host has the
   ranker and the user's keystroke already crosses the wire.

   But the ranker is for one large source, not every prompt, and a prompt's
   rows, annotations and count are core state.

   A host-side style would make the host a second writer of what a row means
   (invariant 4), and every typed character would wait for a request rather than
   update the value the core already holds.
3. **Build the equivalent in the core: one matcher, one annotation field, one
   count, one command that composes sources.**

   The prompt stays the value the chrome draws; the matcher is a pure module a
   mode can use; `consult` is an ordinary command whose prompt has more sources.
   The host draws two new fields it is sent and decides nothing.

## Decision

Option 3.

**Orderless (`anansi orderless`).**  A query is split on whitespace into terms.
Every positive term must match at least one field, in any order; a negated term
(`!word`) must match none.

The syntax is `^` for a prefix, `$` for a suffix, `=` for the whole field, `~`
for a flexible subsequence, `'` for the initials of a field's words, and a
backslash for a literal next character.  Matching is case-insensitive.

A field match scores its base (exact 60, prefix 38, initialism 32, substring 24,
suffix 18, flex 8), plus its field's weight, plus a bonus for an early match and
a word start.

**Marginalia (`anansi marginalia`).**  A prompt row gains `annotation`, a string
the command knows and the title does not say: a command's keys, a visit's site
and visit count, a bookmark's site, a download's site, a face's kind.

The prompt searches it at weight 100, below the detail's 200 and the title's
300. The gaps are wider than the largest match-quality bonus, so the field order
is strict: a title substring beats a detail exact match.

The vocabulary module formats annotations (join, truncate, bytes, counts,
domain, keys); a command decides what its rows mean.

**Vertico's count.**  The prompt counts every match before its limit and
publishes `total` with the snapshot.  The chrome draws the selected position
over the total, `3/17`, and nothing else about the list.

The core already owned the selection and the limit; the count was the one fact
the list knew and never said.

**Consult.**  `consult` composes the session's buffers, bookmarks, history,
commands and finished downloads into one prompt.

Each source's row ids are prefixed with the source's name — a prompt's id is
identity across a refresh and a mark — and its annotation names the source in
front of the fact that source knows.

Choosing a row runs the action the dedicated command would have run:
`switch-to-buffer`, `open-url`, `call-interactively`, `download-open`.

The wire changes by two optional fields: a row's `annotation` and the prompt's
`total`. An older host ignores them; an older core sends neither, and the newer
host draws the plain rows and title it always drew.

## Consequences

- A prompt command no longer chooses a filter: the same orderless style serves
  every source, and typing two words in either order is enough to find a row.

  The cost is that a query is no longer one substring; a person who wants a
  literal space is a term separator: split the phrase into its words, or anchor
  the parts you know with `^` and `$`.
- Ranking moved from source order to score order for a non-empty query.  Ties
  keep source order, an empty query keeps source order, and the tests pin both.

  The old substring filter's results are a subset of the new style's, at the
  same order when the scores tie.
- The host ranker remains for a source too large to send inline.

  The two matchers answer different questions and are not kept equal: orderless
  is the core's style for what a person types into a prompt, `prompt.rank` is
  the host's scorer for a source the core does not want to scan.

## Update (v1.1.23): `prompt.rank` is retired

ADR-098 retires `prompt.rank` from the wire: the core's prompt never called it,
its matcher is not orderless, and it answered only a top-N list where the prompt
needs its whole match list.

The core ranks in Scheme over the rows its sources answer; a source larger than
one line belongs to the host index (`tree.search`). The `anansi-prompt-rank`
crate remains as the host's internal, benchmarked scorer for a future index path
and is not a protocol method.
- `consult` is one command, not five aliases.

  Its sources are the commands the session already had, with their actions and
  previews; a new source is one `cons` in its list, and a mode can build its own
  prompt with the same re-exported rows and matcher.
- A row's annotation is searchable, which is what makes a command's key a way
  to find the command: typing `M-x` into `M-x` finds `execute-extended-command`
  by its annotation even though its name does not contain it.
