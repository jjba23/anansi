# ADR-091 — the documentation is Markdown

- Status: accepted
- Date: 2026-12-18
- Milestone: documentation (the docs tree; follows ADR-090)
- Related: ADR-089, ADR-090 (the demo film's clips are embedded in the manual), ADR-026 (the release ritual)

## Context

`v1.1.15` turned the README into Markdown so the repository front page — on the
forge and beside the code — reads with tables, fenced code and a video figure
without an exporter in the loop.  The chapters under `docs/` stayed Org, and two
formats in one tree cost more than it looked:

- a link to a chapter was written twice in two syntaxes (`[[file:...][...]]`
  here, `[text](path)` there), and the docs-consistency gate parsed both;
- the link descriptions drifted into file names — `manual.org`, `design.org`,
  `port-contract.org` — because Org's link syntax made the target the cheap
  thing to paste; a rendered page then said "manual.org" where a reader wanted
  "the manual";
- the manual's tables, the ADR index and the generated API reference each had
  their own reader in the gate, and each reader knew Org's table rules;
- a contributor reading the Markdown manual and an Org chapter in one sitting
  had to switch habits mid-sentence.

## Options

1. **Keep the README in Markdown and the chapters in Org.**  One gate, two
   syntaxes, two link forms, two table forms — the v1.1.15 state.

   Rejected: it is a permanent reader in the gate for a format the front page
   has left.
2. **Turn the README back into Org.**  One syntax, and the front page loses the
   Markdown rendering a forge and a forge's viewers expect.

   Rejected.
3. **Convert every document to Markdown.**  One syntax in the tree, one link
   form, one table form, and the gate reads Markdown only.

   Link descriptions become the document's title instead of its file name.

## Decision

**Option 3.**

**Every document is Markdown.**

The chapters under `docs/`, the ADR index (`docs/adr/README.md`), the generated
API reference (`docs/api.md`), the fixture corpus
(`protocol/fixtures/README.md`), the golden-image notes
(`host/crates/chrome/tests/golden/README.md`) and the sibling pins
(`siblings/README.md`) are `.md`; no `.org` file is tracked.

The conversion is one-time and mechanical: `#+title`/`#+subtitle` become a `#`
heading and an italic line; headings lose a `*`; tables become pipe tables with
a `| --- |` rule; `#+begin_src`/`#+begin_example` become fenced code blocks;
quotes become `>` blockquotes; a caption with an image becomes
`![caption](path)` and an italic caption line; `=code=` becomes backticks,
`*bold*` becomes `**bold**`; `[[file:x][y]]` and `[[x][y]]` become `[y](x)`; an
internal `[[*Heading][y]]` becomes `[y](#heading)`.

**A link's text is a title, not a file name.**  Links read "the manual", "the
design", "the port contract", "the roadmap", "the release notes", "the ADR
index", `ADR-NNN`, "the README"; a description that was only a file name was
replaced with the document's title while converting.

The paths themselves are of course still the files' paths — it is the visible
text that must not say `manual.md`.

**The gates read Markdown.**

`scripts/docs-consistency.scm` scans every `.md` document, reads Markdown links
and images only (no Org link reader), reads the layout block from
`docs/repository.md`'s fenced block, and reads tables in Markdown's pipe form
(the rule row is `| --- | --- |`; `strip-code` strips backticks as well as `=`).

`scripts/docs-gate.scm` generates `docs/api.md` in Markdown (`## \`name\``
headings, fenced examples).  `scripts/release.scm` reads `docs/release-notes.md`
and carries each entry into the release body a heading level deeper, without an
Org-to-Markdown pass any more.

**The history keeps its words.**  `docs/release-notes.md` is a record of what
each tag said when it shipped; the file names its old entries quote (an
`ADR-NNN` link, or `README.org` in a note about v1.1.15) are left as written,
and the gate does not scan that file.

## Alternatives

- **A pandoc conversion.**

  Rejected as a dependency: pandoc is not in the gate's environment, and the
  tree's Org vocabulary is small enough that a hundred-line converter covers it
  — and a converter written for this tree knows the link-title rule, which
  pandoc cannot.
- **Keep Org and render Markdown at the forge.**  Rejected: a README that only
  reads well after a build is a README that reads badly in a checkout.
- **Rename the documents to titles as filenames.**  Rejected: the files are
  cited by path in source comments and by the gate as stable locations; the
  title belongs in the link text, not the path.

## Consequences

One format in the tree: the manual, the chapters, the ADR index, the API
reference and the release notes all read the same way, and a link description
says what a document *is*.

The docs-consistency gate lost its Org link reader and its Org table-rule
regexp, and gained a Markdown check that a relative link or an image whose
target is not in the tree is a finding.

What it costs is a large one-time diff — every `.org` file became `.md`, every
reference to one was updated, and the diff is mostly prose.

The tests that build a fixture from the real `docs/` now edit Markdown (a
`[text](path)` link, a backticked table cell, the layout block's closing fence)
and still prove the same findings.  Historical prose in `docs/release-notes.md`
keeps the old file names it quoted.
