# ADR-110 — the configuration reads as clauses, and `anansi!` takes an alist

- Status: accepted
- Date: 2027-01-01
- Milestone: the configuration language (v1.1.42; after ADR-079 and ADR-106)
- Related: ADR-079 (the configuration language is an allow-list with a clock),
  ADR-106 (user modes load from the config directory), ADR-071 (appearance and
  interface are Scheme values)

## Context

A configuration file is the part of anansi a person reads and edits most often.
It started as one `anansi!` call per setting, each repeating the quoted setting
name and a value:

```scheme
(anansi! 'key-scheme 'cua)
(anansi! 'tab-unload-idle 900)
(anansi! 'open-new-tab-policy "sibling")
```

`anansi!` already accepts several pairs in one call and keywords
(`#:key-scheme`), so the language was not limited -- but the default starter
file, the demo configuration and every example in the manual used the repeated
call, and a settings page of repeated calls reads like a list of instructions
rather than one configuration.  The inventory in `config/key-specs.scm` is
already grouped data; the spelling a person writes should show that grouping.

The configuration language is a positive allow-list with a wall-clock bound
(ADR-079).  A new form must not widen what a file can reach, must not add a
second source of defaults, and must keep every file that loads today loading
unchanged.

## Options

1. **Keep the repeated `anansi!` calls and document the multi-pair call.**

   Rejected as the only answer: `(anansi! 'key-scheme 'cua 'tab-unload-idle 900)`
   is shorter, but a long line hides which value belongs to which name, and the
   quoted name still repeats on every row.

2. **A configuration file that is a plain association list, read by the core.**

   Rejected: the file is already Scheme and people use `define`, `map`,
   `format` and `getenv` in it.  Replacing that with a data format would take
   away the ordinary Scheme the language deliberately keeps.

3. **A macro `anansi-config` with one `(name value)` clause per setting, and
   `anansi!` accepting a single alist as its other spelling.**

   Chosen.  The clause form is grouped, each clause is still an ordinary Scheme
   expression, and the older forms stay valid so no existing file changes.

4. **A settings DSL with its own parser and setting-specific keywords.**

   Rejected: that is a second language and a second place a default or a type
   could live.  `(anansi-config (strip-width 24))` is a call whose clauses the
   existing validator checks, nothing more.

## Decision

**`anansi-config` groups clauses.**  Each clause is `(name value)` and the
clauses are applied in order:

```scheme
(anansi-config
  (key-scheme 'cua)
  (tab-unload-idle 900)
  (modes '(dark zoom)))
```

The form is a `syntax-rules` macro installed in every configuration file's fresh
module beside `anansi!` and `anansi-include`.  It expands to the same
`anansi!` calls the file would have written, so every validation rule, finding,
overlay and `#:allow-other-keys` behaviour is unchanged.  A list-valued setting
writes its list as one value.

**`anansi!` also takes a single alist.**  The older pair-at-a-time spelling and
keywords stay; in addition, one alist argument is accepted:

```scheme
(anansi!
  '((key-scheme . cua)
    (tab-unload-idle . 900)
    (modes dark zoom)))
```

An entry may be a dotted pair or a clause, and a list-valued row may write its
items directly (as `(modes dark zoom)`) or as one list (as
`(modes (dark zoom))`).  The existing call shapes are recognised first, and a
single list of clauses cannot be confused with a setting name because a setting
name is a symbol or a keyword.

**The starter file and the examples use the grouped form.**  `--dump-default-config`
renders one `anansi-config` whose clauses carry the key table's documentation
and defaults, so the file a person starts from shows the grouping the manual
teaches.  The demo configuration and the manual's examples use it too.

**The allow-list now includes the auxiliary syntax a macro needs.**  Installing
`anansi-config` into an allow-list module exposed a subtlety: the copied
`syntax-rules` compares a bare `...` with `(guile)`'s binding, and an
allow-list module has copies rather than imports, so a bare ellipsis is read as
a pattern variable.  The form therefore uses a custom ellipsis (`:::`) and the
language list carries `...`, `_`, `else` and `=>` as auxiliary syntax, which
also lets a configuration author write an ordinary `syntax-rules` macro with a
custom ellipsis.  No procedure outside the allow-list becomes reachable, and
the sandbox's refusals are unchanged.

## Consequences

A configuration reads as one block of named clauses, and the alist form gives a
programmatically built configuration the same shape.  Every existing file,
including a file mixing `anansi!` calls with `anansi-config`, keeps loading with
the same findings and the same resolved values.

`--dump-default-config` changes its text (one `anansi-config` instead of one
`anansi!` per row), and the starter-file test reads the grouped form.  The
`(anansi config)` module exports `anansi-config` beside `anansi!` and
`anansi-include`.
