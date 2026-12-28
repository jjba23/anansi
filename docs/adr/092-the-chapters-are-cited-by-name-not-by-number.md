# ADR-092 — the chapters are cited by name, not by number

- Status: accepted
- Date: 2026-12-18
- Milestone: documentation (the docs tree; follows ADR-091)
- Related: ADR-091 (the documentation is Markdown), ADR-026 (the release ritual)

## Context

The chapters of `docs/` were numbered — `# 1. What we are building`,
`## 3.6 Engine capability matrix`, `## 7.5 Gates` — and the tree cited those
numbers everywhere: source comments, docstrings (which the API reference
renders), the ADRs, the README, `protocol/schema.json`'s descriptions and the
config tables.

About 950 "Section N.M" references in all, and some of them had already rotted:
"Section 11", "Section 16" and "Section 18" named chapters of an older spec that
no longer existed under those numbers.

On the rendered docs after the Markdown conversion (ADR-091) the numbering read
as noise: a table of contents full of `3.1`, `3.2`, `3.3`, and prose that said
"Section 3.6" where a reader wanted the name of the thing.

The docs-consistency gate also carried a rule whose only job was to check that a
cited number had a numbered heading — a rule about the numbering, not about the
tree.

## Options

1. **Keep the numbers.**  The citations stay stable in a formal sense; every
   heading keeps a `3.6` a reader has to decode, and the "Section 11/16/18"
   citations keep naming nothing.

   Rejected.
2. **Renumber.**  Fix the headings and the stale citations with a fresh
   sequence.

   Still a second vocabulary between a heading and its name, and the sweep would
   have to be repeated on the next chapter.  Rejected.
3. **Drop the numbering and cite headings by name.**  Strip the prefixes from
   the headings and rewrite every citation to the heading's name.

## Decision

**Option 3.**

**The headings are unnumbered.**

The 46 numbered headings of `docs/design.md`, `docs/architecture.md`,
`docs/core.md`, `docs/host.md`, `docs/quality.md` and `docs/repository.md` lost
their `1.` / `3.6` prefixes; `## 3.6 Engine capability matrix` is
`## Engine capability matrix` and `# 4. The core (Guile 3)` is
`# The core (Guile 3)`.

**Every citation names the heading.**  "Section 3.6" is "the engine capability
matrix", "Section 4.9, item 4" is "the hackability contract, item 4", "Section
5.3" is "the IPC", "Section 7.5" is "the gates", and a plural reads "Sections
5.4 and 7.3" as "the key routing and compiled policy".

The legacy numbers that named chapters of an older spec keep a name too:
"Section 11" is "the roadmap", "Section 16" is "the guile-safe rules", "Section
18" is "the sibling rules".

The sweep covers the chapters, the ADRs, the README, the docstrings the
generated API reference renders, the source comments, `protocol/schema.json`'s
descriptions and `maak.scm`.

**The gate checks the tree, not the numbering.**  `scripts/docs-consistency.scm`
loses its numbered-heading reader and the "Section N.M has no numbered heading"
finding; its capability-matrix findings name "the capability matrix row" rather
than "Section 3.6 row".

The chapter preambles and the README no longer promise stable section numbers:
the chapters are cited by name, and the documentation map says which chapter
holds what.

## Alternatives

- **Links with anchors instead of prose names.**  Rejected as the default: an
  anchor is a file path in disguise and breaks when a heading is reworded, while
  "the IPC" reads in a comment, in a docstring and in a release body alike.

  (The docs still link chapters by their titles, as ADR-091 settled.)
- **Keep the number and add the name (`Section 3.6, the engine capability
  matrix`).**  Rejected: it keeps the noise and doubles the citation.
- **An alias table (number to name) kept in the docs.**  Rejected: it is a
  second vocabulary to maintain for a convention nobody outside the tree used.

## Consequences

A citation reads as English: a comment says "the engine capability matrix", a
docstring says "the IPC", and nothing needs decoding.  The docs-consistency gate
is one rule smaller.

The stale legacy citations (11, 16, 18) are re-pointed at the chapters that hold
their content (the roadmap, the guile-safe rules, the sibling rules) instead of
naming sections that do not exist.

What it costs is a whole-tree sweep of citation text — most of the diff is
comments and prose — and the loss of a formal stable-per-number reference: a
heading renamed by a later change changes the name its citations use, which is
why the sweep is a one-time change and not a convention to re-apply.

Titles of the chapters and their sections are the stable reference now.
