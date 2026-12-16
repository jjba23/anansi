# ADR-063 — A sitemap is read by the crawl child, and offered from the outline file

- Status: accepted
- Date: 2026-12-14
- Milestone: M6-07 (the sitemap before a crawl)

## Context

M6-07 asks for a site's sitemap to be offered before a crawl: read robots.txt for
its `Sitemap:` lines, fetch the sitemap (or the parts a sitemap index names), and
give the person those URLs without fetching a page.  A site with no sitemap falls
back to the bounded M6-06 walk, and the answer must say which of the two found
the pages.

Three constraints decide where the work can run.

- **The core's event loop may not block.**  A sitemap is a network request, and
  the core is the process that answers commands, keystrokes and the REPL.  A
  fetch on that loop is a browser that stops answering while a server is slow,
  which is why M6-06's crawl is a supervised job child and not a core call.
- **There is no second IPC method for a page list.**  The protocol's methods are
  closed and a job is already the way the core asks for network work.  Adding a
  `sitemap.fetch` method would duplicate the job's budget, cancellation and
  supervision for one kind of work.
- **The core already knows how to read a crawl's result.**  M6-06 writes an
  outline file with a digest, and the tree reader is the core's.

The alternative was to parse the sitemap inside the core and fetch it with a
short deadline.  That blocks the loop for as long as the network takes, and the
"sitemap exists" answer is exactly the case where a slow server is likely.

## Decision

**The crawl child reads the sitemap.**  `anansi crawl --sitemap-first` reads
robots.txt once, fetches the named sitemap documents (an index's parts one level
deep, at most sixteen documents), parses them namespace-insensitively, and
writes the same outline a crawl writes -- with no page fetched.  Its root node
carries `source: sitemap`.  A site with no usable sitemap falls through to the
M6-06 walk in the same child, and that outline's root carries `source: crawl`.

**The outline file is the transport.**  The core starts the existing `crawl` job
with `{"url", "outline", "sitemap-first": "1"}`, records the job id and the
outline path, and on a clean `job.finished` reads the file it named.  The
prompt's rows are the root's children; its title names the source.  No new
protocol method or event exists, and the file's digest means a prompt never
shows half a list.

**The core never fetches a sitemap and never parses XML in the session.**  The
parser lives in `(anansi sitemap)`, is pure, and is called by the child action
only.  The job's budget and cancellation reach the child as they do for a crawl.

## Consequences

- A sitemap that exists but cannot be read (a network error, an unusable
  document) is a fallback to the crawl, not a failed command: the person asked
  for the site's pages, and the bounded walk still finds them.  The outline's
  `source` says which happened.
- A cancelled sitemap-first job writes nothing: the outline is written only
  after the discovery finishes.  A cancel during the fallback walk keeps the
  M6-06 guarantee and writes the pages it has.
- The prompt is a reading of a file, so it can also be opened later: the outline
  is the same file `anansi crawl` writes, and its digest is checked by every
  reader.
- The crawl kind's arguments grew by two (`outline`, `sitemap-first`).  They are
  arguments to an existing kind, not a new kind, so a host that does not know
  them refuses them by name and no program of its own runs.
