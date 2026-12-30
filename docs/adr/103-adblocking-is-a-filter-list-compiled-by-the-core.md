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
engine-neutral policy bundle: `block` and `allow` intercept rules with path,
page-domain, party and resource-type matchers, and generic or site-scoped CSS
content rules for element hiding.**  Issue #57 extends the original slice,
which emitted host-only blocks and one generic sheet and resolved all
exceptions at compile time (ADR-068, amended for the same work).

- **Input formats.**  `(anansi adblock)` reads Adblock Plus/EasyList text (`!`
  and `[Adblock Plus ...]` comments ignored, `||host^` block rules,
  `||host/path` literal path-prefix rules, `@@` exceptions with the same host,
  path and option syntax, `##selector` generic element-hiding rules,
  `host##selector`, `~host##selector` and `host#@#selector` site-scoped rules
  and hide exceptions),
  hosts-file lines (`0.0.0.0`, `127.0.0.1`, `::1` and `::` addresses with one
  or more host tokens and optional inline `#` comments) and bare hostnames per
  line.  Hosts are lower-cased, validated as ASCII DNS labels and sorted; a
  trailing dot is dropped; loopback names such as `localhost` are ignored.
- **Output rules.**  A block becomes an intercept rule with action `block`
  and pattern host, plus optional `path`, `domains`, `exclude-domains`,
  `party` and `types` fields; an exception or an `adblock-allow` pattern becomes
  an `allow` rule and wins over a matching block regardless of order.  Each
  selector scope becomes a `css` content rule whose text is one
  `selector { display: none !important; }` rule per selector, with optional
  `sites` and `exclude-sites` vectors for host-scoped sheets; an empty selector
  set produces no content rule so a mode with nothing to hide adds no empty
  sheet.  A block rule that names a subdomain of an already blocked host-only
  parent collapses into the parent; a scoped block is dropped under a host-only
  block on its host or an ancestor.
- **Options and matchers.**  The compiler carries a literal URL path prefix,
  `$domain=` includes or negated excludes, `$third-party`/`$3p`,
  `$first-party`/`$1p`/`~third-party`, and the resource types `script`, `image`,
  `stylesheet`, `font`, `media`, `subdocument`, `xmlhttprequest` and `ping`.
  A mixed `$domain=` list whose exclusion falls inside an include is skipped
  under `option` because the WebKit content-blocker format cannot combine
  included and excluded top-document domains in one trigger; an exclusion
  disjoint from every include is a no-op and is dropped.  Content hide and
  exception domains are resolved into disjoint site scopes, and the host checks
  the page hostname before applying a scoped sheet, script or preload.
- **An honest subset.**  The compiler does not widen or silently drop a rule it
  cannot apply faithfully.  It counts each left-out rule under a fixed reason in
  `adblock-skipped`: `option` (another `$` option, a negated resource type or a
  mixed include/exclude `$domain=` list), `path` (a path with a wildcard or
  separator), `pattern` (another network pattern, wildcard or regular
  expression), `cosmetic-extended` (`#?#`, `#$#`, `#%#`) and `scriptlet`
  (`##+js(...)`), plus `invalid` (a malformed hosts entry, selector or domain
  list).  `adblock-prompt` shows every nonzero count.
- **Engine application.**  The policy bundle is version 3 and the engine-control
  wire version 2.  The Chromium resource handler applies all five actions and
  every matcher; an `allow` rule wins over any matching block regardless of
  order, otherwise the first match decides.  The WebKit adapter applies `block`
  and `allow` through a content filter, with host and path in `url-filter`,
  page domains in `if-domain` or `unless-domain`, party in `load-type` and
  types in `resource-type`; an `allow` rule is emitted after every block as
  `ignore-previous-rules`.  WebKit refuses upgrade, redirect, headers and a
  rule mixing included and excluded page domains by name; the compiler never
  emits the mixed form.
- **Mode, keys and rows.**  A new shipped mode `adblock` (the eighth mode,
  priority 20, events `view.load-changed`, capabilities `network` and
  `filesystem`) reads the `adblock-lists` row (file paths, default `()`) and the
  `adblock-allow` row (allowed host patterns, default `()`).  `adblock-toggle`
  on `C-c A` turns it on or off for the focused buffer and `adblock-prompt` on
  `C-c L` shows the list files, compiled block, allow and selector counts, skip
  counts and any unreadable file.  `(anansi api)` exports the compiler's
  vocabulary:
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
  blocking, allow carving and element hiding, and a new list needs only a config
  row edit.
- The filter list remains the durable input.  The bundle now carries path,
  option and site-scope matchers and an allow action, so the earlier
  compile-time subtraction is replaced by allow rules and narrower content
  scopes; the skip report still makes each remaining gap visible instead of
  pretending missing rules ran.
- The limits are real and visible: rules with unsupported options, wildcard or
  regex paths, extended selectors and scriptlets are not applied; the CSS sheet
  hides selectors only after a document finishes (ADR-059); and a huge list
  produces block rules proportional to its entries, so list size is bounded by
  the bundle and the engine's own request-rule limits rather than by a hidden
  truncation.  A list large enough to push the bundle past the host protocol's
  line bound is refused by that existing path, not silently truncated.
- WebKit applies the supported matchers through content-filter triggers and
  refuses the unsupported combinations by name; a future WebKit that applies
  `make-https` or `modify-headers` changes only that adapter and its probe.
- A mode that reads files declares `filesystem` and is prompted for it like
  every capability; the compiler itself opens no file, starts no process and
  runs no list content.
- Tests: `core/tests/veritas/unit/adblock.scm` proves the compile, allow rule
  generation, path and option matchers, nested site scopes, skip counts and rule
  shapes; `core/tests/veritas/unit/modes.scm`, `mode.scm`, `policy.scm` and
  `modes.scm` prove validation, serialization and the mode's compile, allow row,
  unreadable file and empty config paths; `core/tests/veritas/unit/config.scm`
  proves the two rows are string-lists a mode reads.  On the host side,
  `anansi-host` policy and browser tests, `chrome` wire tests, the CEF M6-01
  checks, the real-page `cef_content` check and the WebKit probe cover allow
  rules, matchers, scoped content hiding or skipping by page hostname, and the
  named refusals.
