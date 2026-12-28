# ADR-061 — The crawl owns its queue

- Status: accepted
- Date: 2026-12-13
- Milestone: M6-06 (the site crawl)

## Context

M6-06 asks for one site's pages as an outline: a tree where a node's parent is
the page that linked it, and where each node also carries the URL the server
served, the document's title and its depth.

The same walk must obey robots.txt and the host's crawl delay, keep a URL and
depth budget, handle canonical and `noindex` hints, and finish a sitemap even
when a person cancels it.

The pinned araneola already walks a site.  Its `(araneola araneola)` queue owns
the frontier and calls a writer once per page, but the writer receives only the
URL and a last-modified date.

It does not receive the title, the depth, or the page that discovered the URL,
and those are exactly the facts an outline node needs.

The queue also hides the order in which it asks robots.txt, resolves a canonical
URL and reports a `noindex` page, so a caller cannot reconstruct the tree from
the writer's calls without a second copy of the queue's policy.

The alternative was to use that queue and keep a side table from URL to parent
and depth.  That table would have to be updated before the writer runs, from a
frontier the caller does not own; a redirect or a canonical URL would make the
table's key and the writer's key disagree.

A fork of araneola would copy a sibling into this tree, which the pin rule
forbids.

## Decision

**Anansi owns the frontier; araneola owns the parts.**  `(anansi crawl)` walks
breadth-first with a queue of its own.  Each frontier item is the URL, its
depth, the parent node's id and the parent's URL.

That is enough to create a node when the page arrives, without a lookup table
and without guessing what the queue did.

**Every sibling call stays behind `(anansi internal araneola)`.**  The crawl
uses araneola's fetch, HTML analysis, robots.txt reader and sitemap writer
through the wrapper, as it uses the URL helpers today.

The wrapper is the one place that names a sibling procedure, so an araneola
change is felt there and a missing module refuses the crawl by name instead of
fetching with an approximation nobody wrote.

**The policy is visible in the loop.**  Robots.txt is read once per host and
cached; the larger of the caller's delay and the host's `Crawl-delay` is waited
before each request; a link is followed only when it is in scope and passes the
include and exclude patterns.

A canonical URL is listed once in the sitemap and a `noindex` page is crawled
for its links but not listed.  The outline keeps the URL the server actually
served, because a person asking for "pages on this site" wants the address that
answered.

**A stop is still a result.**  Cancellation is a flag the caller polls between
pages, not an exception thrown through a fetch.  The person's cancel and the URL
budget share the finish path: the sitemap is closed into a whole file and the
outline is returned with the pages already fetched.

## Alternatives considered

- **Use `(araneola araneola)` and record parents in a hash table.**  The table
  has to agree with a queue the caller cannot see, and a redirect or canonical
  URL makes the two disagree.

  The writer also cannot say which page was `noindex`, which is a sitemap rule,
  not a formatting detail.
- **Fork araneola's queue into anansi.**  It copies a pinned sibling into this
  tree and makes every later upstream fix a manual merge; the pin rule exists to
  prevent exactly that.
- **Write the outline from a second pass over araneola's sitemap.**  A sitemap
  has URLs and optional last-modified dates, not titles, depths or parents.

  The second pass would have to fetch every page again.
- **Put the crawl in the host.**  The host owns the engine and the frame loop;
  a crawl is a child process so it never shares either (invariant 14).  The core
  is also where the outline writer and the configuration live.

## Consequences

- Anansi owns the politeness loop and its bounds.  The core's suite proves the
  policy offline with injected fetch, robots, analysis and sleep procedures, and
  a five-thousand-page case proves the URL budget and the wait are real.
- The wrapper's crawl exports are now part of the pinned contract.  They are
  listed in `siblings/pins.scm`, so `maak siblings` checks that the checkout
  carries them and `maak siblings-test` runs their upstream tests.
- If araneola later exposes a visitor that reports the parent, depth, title,
  canonical and `noindex` facts, this module can become a thin adapter over it.

  Until then the frontier is anansi's, and the decision is recorded here rather
  than rediscovered in a comment.
- The crawl engine has no network in its unit tests and one real local HTTP
  fixture in the host's test.  A failure is a policy failure or a file failure,
  not a test that depends on a public site being up.
