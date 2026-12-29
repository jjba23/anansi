# ADR-101 — the website is a render of the documents the tree already carries

- Status: accepted
- Date: 2026-12-29
- Milestone: the website (`maak site`; follows ADR-100)
- Related: ADR-091 (the documentation is Markdown), ADR-092 (the chapters are
  cited by name, not by number), ADR-095 (the host keeps no table of its own)

## Context

anansi is documented by `README.md`, by the chapters under `docs/` and by the
ADR records, and every one of them is Markdown because ADR-091 made the
documentation readable in a terminal, in an editor and on GitHub.  A reader who
wants a page with a front door, a sidebar and a searchable shape has none: the
project has no website, and "read the README" is the whole of the way in.

The question this record settles is where a site's content comes from, and what
it is allowed to cost.  Two things are already true and both matter: the tree is
a Guile project whose author keeps two sister projects that build pages from
S-expressions — `hygguile` (components, in Scheme, rendered on the server) and
`olive-css` (the utility stylesheet underneath them) — and the gate in `maak ci`
is deliberately narrow: formatting, linting, the docs gate, the build, the two
test suites.  Nothing in the browser needs a website to exist.

## Options

1. **A separate site repository, in another language.**  Rejected.  A second
   repository is a second copy of every chapter, and the two drift the first week
   a release note is edited in one of them.  A generator in another language is
   also a second toolchain for a tree that already installs Rust and Guile.

2. **Hand-written HTML pages under `website/`.**  Rejected.  The same drift, one
   step later: the front page would be maintainable and the sixty chapters
   behind it would be a stale copy of the Markdown.

3. **A static-site generator over the Markdown corpus, with the pages written in
   S-expressions.**  Accepted.  `website/` renders `README.md`, every chapter
   under `docs/` and every ADR record into `website/dist/`, and the front page
   is a page written in hygguile components rather than another Markdown file.

4. **A generated page per document, published from a task the gate runs.**
   Rejected as a gate step.  The site needs two checkouts that are not
   dependencies of the browser (`hygguile` and `olive-css`), so a `maak ci` that
   rendered it would fail on a machine that can build and test the browser.

## Decision

**Option 3.** The site is a render of the tree's own documents, and nothing on
it is content of its own except the front page.

- `website/site/markdown.scm` renders the corpus's Markdown to SXML.  It is
  written against this corpus and not against CommonMark: ATX headings, backtick
  fences, pipe tables, `-` and `1.` lists, `>` quotations, and the inline spans
  the chapters use.  The rules that shape it are the corpus's own — Scheme's
  `` `x' `` quotation left over from an older Org file is kept as the characters
  it is rather than being read as an unclosed code span, an emphasis may cross a
  soft line break, and a heading's anchor is the slug the documents' own `#...`
  links already use.

- `website/site/docs.scm` is the corpus: the readme, the chapters in reading
  order, the records in number order, and the index over them.  A document's
  title is its own first heading, its blurb is its first paragraph read back out
  of the rendered body, and every relative link is rewritten to where the target
  lands on the site — `hacking.md` to `hacking.html`, the readme one directory
  up to `readme.html` — or, when the target is in the tree but is not a page (a
  directory, the licence, an image), left as the document wrote it, or pointed
  at GitHub when it is neither.

- `website/site/page.scm` is the shell: the head, the bar, the sidebar of
  chapters and the footer.  Every link is written relative to the page that
  carries it, because the site is a directory of files and not a server with a
  root.  The way in is an anchor, not a button with a handler, so the front door
  opens with JavaScript switched off.

- `website/site/landing.scm` is the front page: the glass hero and its drifting
  washes, the badges, the film, the cards of what the browser does, the two
  commands that get a reader to a window, and the map of the documentation.  It
  reads the version out of `Cargo.toml` and the chapters and records out of the
  corpus, so a card that names a chapter links at the page that chapter is.

- `website/site.scm` renders, and `website/prune.scm` writes
  `dist/olive.min.css` as Olive's own sheet pruned to the classes the rendered
  pages carry, the same step hygguile's showcase takes over the same library.

- `maak site` runs the two, and `maak site-serve` serves `website/dist` on
  localhost.  Neither is a step of `maak ci`, and neither is needed to build,
  test or run the browser.  A machine without the two sister checkouts prints a
  named skip and succeeds; `ANANSI_HYGGUILE` and `ANANSI_OLIVE_CSS` name
  checkouts that are somewhere else than beside this one.

The prune cuts the sheet down before the library prunes it.  `tree-shake-css`
compares every class token of the framework's million selectors against the used
list, which is minutes of Guile for one stylesheet, and a block whose selector
names a class nothing uses cannot survive that comparison.  The cut is made with
the library's own parser and serializer and the result is judged by the library,
and the two prunes' output was compared byte for byte for this site.

## Alternatives

A renderer that depended on the browser's own core — `(anansi pages)` already
renders SXML to HTML for anansi's internal pages — was rejected.  The core needs
`guile-json` and the whole session registry to load, and a documentation build
that needs one of them is a build that fails for a reason that has nothing to do
with the page it was rendering.

A site built by `maak ci` was rejected (option 4).  The gate's job is to refuse a
change that breaks the browser; a missing sibling checkout is not that.

Checking that `website/dist` matched the documents on every commit was rejected
as well: the render reads the documents, so there is no copy to be stale.  The
gate's own docs-consistency check watches the documents, and it does not read the
site's output.

## Consequences

- A reader gets a front door, a sidebar, a table of contents per chapter and
  every ADR, and the site says what the tree says because it is the tree.

- `website/` joins `%scheme-roots`, so sift formats and lints it with the core's
  Scheme.  It is not on the core's load path and the portability lint reads it
  like any other first-party Scheme: a site script that reached for an OS
  conditional would fail the gate.

- The site inherits the framework's own shape, including what `hygguile` inlines
  into every page: a page of `website/dist` carries the companion stylesheet and
  the enhancement scripts inline, and Olive's pruned sheet is the one file it
  links.

- The two sister projects are read from checkouts, not pinned in
  `siblings/pins.scm`: they are tools of the website, not libraries the browser
  consumes, and a pin would put them on the core's dependency list.  A machine
  that builds the site gets the versions those checkouts hold, and says so.

- A heading whose text repeats within one chapter gets a numbered anchor
  (`#checks-1`), and the site's own links are unaffected: the documents use no
  anchors to headings that repeat.

- Re-recording the film (`maak reshot`) changes the images the site links, not
  the site: the pages are rendered from the documents, and the images are copied
  from `resources/` as they are.

## Amendment: the site is published by a workflow (2026-12-29)

The site is now built and published by `.github/workflows/site.yml`.  The
workflow runs on pushes to `trunk`, pull requests and `workflow_dispatch` on an
`ubuntu-24.04` runner: it checks out anansi, `hygguile` and `olive-css`, fetches
the pinned `guile-uuid` commit from Codeberg into the workspace, installs
`guile-3.0` and `guile-gcrypt`, runs `website/site.scm` and
`website/prune.scm`, and uploads `website/dist` as the GitHub Pages artifact.
The `deploy` job runs only on `trunk` and needs `pages: write` and
`id-token: write`; Pages is configured with `build_type: workflow`, and the
published site is <https://jjba23.github.io/anansi/>.

This does not reverse option 4: `maak site` is still not a step of `maak ci` and
a checkout without the sisters still prints a named skip and builds the browser.
The workflow is the CI check that the site renders and the publisher for the
site's output.  `website/site.scm` now removes the previous output with a
recursive `delete-tree`, and `website/prune.scm` scans the used classes in one
pass instead of rescanning the framework's sheet for every token, which brings
the local render down to about 47 seconds.

## Amendment: the site is published to jointhefreeworld.org (2026-12-29)

This supersedes the publishing part of the amendment above: the GitHub Pages
workflow is removed, and GitHub Pages is disabled for the repository.  The site
is now published into `/srv/http/jointhefreeworld.org/anansi`, which nginx
serves at <https://jointhefreeworld.org/anansi/>, the way the sibling projects
under `~/Hacking` publish theirs.  `maak site-deploy` renders the site with
`maak site` and copies `website/dist` there; it runs where that directory is,
on the server or in the Byggsteg job that runs on it, and removes the local
build after the copy.

`.github/workflows/site.yml` has no build commands of its own.  It asks
Byggsteg for `maak-site` on pushes to `trunk`, pull requests from this
repository and `workflow_dispatch`, and for `maak-site-deploy` on `trunk` after
the build job passes.  Local `maak site` and both CI jobs run one entrypoint,
`maak site` (`website/site.scm` followed by `website/prune.scm`), so their
builds cannot drift.  `maak site` finds the two sister checkouts beside this
tree on a developer machine (`../hygguile`, `../olive-css`, or the
`ANANSI_HYGGUILE` and `ANANSI_OLIVE_CSS` variables) and in Byggsteg's clone
layout on the server (each sister project's `trunk` checkout beside the job's
clone); the server's Guile already provides `(uuid generate)`, so CI fetches no
separate
`guile-uuid` checkout and installs no packages on a GitHub-hosted runner.

Option 4 is unchanged: `maak site` is still not a step of `maak ci`, and a
checkout without the sister projects still prints a named skip and builds the
browser.  The site workflow is the CI check that the site renders and the
publisher for the output, not a gate of the browser.
