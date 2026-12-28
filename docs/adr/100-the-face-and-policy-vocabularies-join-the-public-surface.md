# ADR-100 — the face and policy vocabularies join the public surface

- Status: accepted
- Date: 2026-12-28
- Milestone: the hackability contract (item 6, no private APIs; M3-08's surface)
- Related: ADR-051 (the mode line is the core's), ADR-052 (the completion stack
  is the core's), ADR-095 (the host keeps no table of its own), ADR-098 (the
  host's remaining tables move to the core)

## Context

The core's contract says a user program -- a mode, a command, a key binding, a
settings file -- imports `(anansi api)' and nothing else (invariant 10, the
hackability contract's item 6).  The contract is checked: the Veritas spec pins
the exact export list of `(anansi api)`, and every export has a docstring the
docs gate reads from the live module.

Two modules were still internal while user-facing work needed them:
`(anansi face)` owns the face vocabulary -- a mode that wants to restyle the
chrome calls `defface` and `apply-appearance!` and renders the sheet with
`faces-css` -- and `(anansi policy)` owns the compiled policy bundle as a value.

The manual's own example for a mode that adds a face opened with
`(use-modules (anansi face))`, which item 6 says it should not have to do.  The
modules' exports are stable, documented procedures; the only thing missing was
the surface that makes them importable from the one documented module.

## Decision

**`(anansi api)` re-exports the whole exported vocabulary of `(anansi face)`
and `(anansi policy)`.**

- The re-exports are the modules' own bindings, not wrappers: a docstring has
  one home and cannot drift from the definition it describes, the same rule the
  surface's other re-exports follow.
- `(anansi face)` contributes the face registry and record, their readers,
  `defface`, `define-default-faces!`, `apply-appearance!`, `faces-css`,
  `describe-face-text` and `list-faces-text`.

  A mode restyles the chrome through the documented surface.
- `(anansi policy)` contributes the bundle's version, section names, readers,
  `make-policy`, `policy->alist`, `policy-diff`, `policy-changed?` and
  `policy-report`, so a mode or a test that reads or checks compiled policy does
  not reach into an internal module either.
- The Veritas API spec's expected list grows by exactly these names, the
  generated `docs/api.md` is regenerated, and the manual's face example now
  imports `(anansi api)`.
- The internal modules keep their names and remain where the core's own code
  reads them; the surface is an addition, not a move.

## Alternatives

- **Wrapping each procedure in `(anansi api)`.**  It would duplicate every
  docstring or force a second documentation mechanism; re-exports are what the
  surface already does for the buffer, mode, prompt and preset vocabularies.
- **A separate `(anansi chrome)` module.**  It would be a second public module
  beside the one surface item 6 names, and a mode would have to import two.
- **Leaving them internal and documenting the exception.**  The contract's
  point is that there are no private APIs; an exception for the vocabulary that
  restyles the chrome is the one that would be noticed first.
- **Widening to every internal module.**  Each widening is a deliberate promise
  with an ADR and a pinned test; `(anansi face)` and `(anansi policy)` are the
  two whose exports a mode already needed.

## Consequences

The public surface grows by the 21 face names and the 19 policy names, and the
API gate's list is the record of that promise.  A mode file imports
`(anansi api)` alone to define a face, restyle the chrome, or inspect a policy
bundle; the manual's examples and `docs/api.md` follow the live module.

Adding to a face or policy export later is now an API change that must move the
surface, the spec and this record's successor together.
