# ADR-103 — ad blocking is a standard filter list compiled by the core into the existing policy bundle

- Status: accepted
- Date: 2026-12-30
- Milestone: issue #54, ad blocking
- Related: ADR-051 (the mode line is the core's), ADR-059 (content rules are
  applied after load), ADR-069 (the content blocker's store, sessions and ITP),
  ADR-095 (the host keeps no table of its own), ADR-100 (the face and policy
  vocabularies join the public surface)

## Context

Issue #54 asks for ad blocking.  Ad blocking is a moving target: community
filter lists change constantly, browser extension APIs change (Manifest V3's
declarativeNetRequest limits and ruleset churn), and every engine adapter has
its own request-blocking interface.  A blocker that lives in a browser extension
or in each engine adapter would duplicate the parser and the host matcher,
would depend on an API outside anansi's control, and would stop at the engine
boundary where anansi's promise is engine-neutral policy.

anansi already has the durable pieces: a core that compiles Scheme policy into
one engine-neutral bundle (ADR-059, ADR-095) with host-pattern intercept rules
and content rules, and a mode system that adds behaviour and keys as files
(ADR-051).  The request contract matches a URL by host; the content contract
applies a page-wide CSS sheet or script after a document finishes.  That is
enough for the part of standard filter lists that is expressible today, and it
gives a growth path when the contract gains path, option or site-scoped
matchers: the list format and the mode do not have to change.

## Options considered

- **A browser extension or a Manifest V3 ruleset.**  Rejected: it depends on
  extension APIs and limits that change outside this tree, cannot cover the
  engine-neutral contract equally, and adds a second policy path beside the
  bundle the host already enforces.
- **Each engine's native blocker (WebKit content blockers, Chromium's network
  service).**  Rejected: duplicate parsing and rule semantics per adapter, a
  host table in the host (against ADR-095), and rules that cannot be tested as
  one value in the core.
- **DNS or hosts-file blocking only.**  Rejected: it needs OS privileges, is
  coarse (no element hiding, no exceptions per page), and cannot be toggled per
  buffer.
- **A core filter-list compiler into the existing policy bundle.**  Chosen: one
  pure Scheme module parses the standard text formats and emits the rule shapes
  every engine already receives; the mode only reads the configured files and
  caches the compilation.

## Decision

**The core compiles standard community filter lists into the existing
engine-neutral policy bundle: host-pattern `block` intercept rules and at most
one generic CSS content rule for element hiding.**

- **Input formats.**  `(anansi adblock)` reads Adblock Plus/EasyList text (`!`
  and `[Adblock Plus ...]` comments ignored, `||host^` block rules, `@@||host^`
  exceptions, `##selector` generic element-hiding rules), hosts-file lines
  (`0.0.0.0`, `127.0.0.1`, `::1` and `::` addresses with one or more host tokens
  and optional inline `#` comments) and bare hostnames per line.  Hosts are
  lower-cased, validated as ASCII DNS labels and sorted; a trailing dot is
  dropped; loopback names such as `localhost` are ignored.
- **Output rules.**  Each effective block host becomes the bundle's existing
  intercept rule shape, `(("action" . "block") ("pattern" . host))`.  Generic
  selectors become one `css` content rule whose text is one
  `selector { display: none !important; }` rule per selector; an empty selector
  set produces no content rule so a mode with nothing to hide adds no empty
  sheet.  No host, protocol or Rust change is needed.
- **An honest subset.**  The request contract matches by host, not path, resource
  type or initiator, and the content contract applies a sheet page-wide, not to
  one site.  The compiler does not widen or silently drop a rule it cannot apply
  faithfully.  It counts each left-out rule under a fixed reason in
  `adblock-skipped`: `option` (`$` options), `path` (a URL path), `pattern`
  (another network pattern, wildcard or regular expression), `cosmetic-scoped`
  (site-only element hiding), `cosmetic-exception` (`#@#`),
  `cosmetic-extended` (`#?#`, `#$#`, `#%#`), `scriptlet` (`##+js(...)`) and
  `invalid` (a malformed hosts entry or selector).  `adblock-prompt` shows every
  nonzero count.  When the bundle grows a matcher for one of these dimensions,
  the compiler emits that rule and its count falls.
- **Exceptions resolve at compile time.**  The bundle has no allow action, so a
  host-only block rule cannot carve a hole in a broader one.  Every host-level
  exception (`@@||host^`) and every pattern in `adblock-allow` therefore wins
  over any block host whose pattern overlaps it (equal, parent or subdomain),
  and the compile fails open.  A block rule that names a subdomain of an already
  blocked parent collapses into the parent.
- **Mode, keys and rows.**  A new shipped mode `adblock` (the eighth mode,
  priority 20, events `view.load-changed`, capabilities `network` and
  `filesystem`) reads the `adblock-lists` row (file paths, default `()`) and the
  `adblock-allow` row (allowed host patterns, default `()`).  `adblock-toggle`
  on `C-c A` turns it on or off for the focused buffer and `adblock-prompt` on
  `C-c L` shows the list files, compiled host and selector counts, skip counts
  and any unreadable file.  `(anansi api)` exports the compiler's vocabulary:
  `adblock-compile`, `adblock-compilation?`, `adblock-block-hosts`,
  `adblock-allow-hosts`, `adblock-hide-selectors`, `adblock-skipped`,
  `adblock-intercept-rules` and `adblock-content-rules`, so a mode can compile a
  list of its own without private APIs (ADR-100).
- **Caching and failure.**  The mode caches the last compilation per buffer in a
  buffer variable keyed by the configured list paths with each file's
  modification time and size plus the `adblock-allow` row.  An unchanged list
  costs one `stat` per bundle compile; a changed list, changed row or
  `reload-config` recompiles on the next compile.  A file that cannot be read
  compiles to no rules (failing open) and its path is reported as "cannot be
  read" in `adblock-prompt`.

## Consequences

- Ad blocking needs no extension API, no engine-specific parser and no new host
  table: every engine that implements the policy contract gets the same
  blocking and element hiding, and a new list needs only a config row edit.
- The filter list remains the durable input.  Future bundle growth (path or
  option matching, site-scoped content rules, allow actions) can widen the
  compiled subset without changing the list format or the mode; today the skip
  report makes the gap visible instead of pretending the missing rules ran.
- The limits are real and visible: rules with options, paths, site scopes,
  extended selectors and scriptlets are not applied; the CSS sheet hides
  selectors only after a document finishes (ADR-059); and a huge list produces
  block rules proportional to its host entries, so list size is bounded by the
  bundle and the engine's own request-rule limits rather than by a hidden
  truncation.  A list large enough to push the bundle past the host protocol's
  line bound is refused by that existing path, not silently truncated.
- A mode that reads files declares `filesystem` and is prompted for it like
  every capability; the compiler itself opens no file, starts no process and
  runs no list content.
- Tests: `core/tests/veritas/unit/adblock.scm` proves the compile, exception
  resolution, subdomain collapse, selector sheet, skip counts and rule shapes;
  `core/tests/veritas/unit/modes.scm` proves the mode's compile, allow row,
  unreadable file and empty config paths; `core/tests/veritas/unit/config.scm`
  proves the two rows are string-lists a mode reads.
