# ADR-068 — WebKit applies block rules, and only when the trigger names the host

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#37, M9-08; settles the engine capability matrix's request-rules row for WebKit)
- Related: ADR-064 (the WebKit adapter is an in-process GTK view), ADR-065
  (document-start preloads), ADR-067 (the accessibility tree is read from the
  AT-SPI bus), ADR-059 (content rules are applied after load)

## Context

the engine capability matrix's `request blocking / header rewrite` row has
answered `negotiated` for WebKit since v0.43.0: block rules go through
`WebKitUserContentManager`/`WebKitUserContentFilter`, and `upgrade`, `redirect`
and `headers` rules are refused by name.

The refusal was written from the content-blocker format's *prose* rather than
from the engine it runs in, and the block half had never been checked against a
listener that could tell whether the request actually arrived.

Both questions were put to WebKitGTK 2.50.3 directly: what the library's
content-blocker parser accepts, and what its network layer then does with each
action, measured against local listeners.

**What the parser accepts.**

`libwebkitgtk-6.0.so` carries the action table for `block`, `block-cookies`,
`css-display-none`, `ignore-previous-rules`, **`make-https`** and
**`modify-headers`** — the last with `request-headers` / `response-headers`, an
operation of `set`, `append` or `remove`, and a required `priority` (the parser
answers *"A priority must be a positive integer"* when it is missing, and *"A
modify-headers operation must have an operation that is either \"set\",
\"append\", or \"remove\""* when it is wrong).

There is no `redirect` action: no such string exists in the parser, and the
URL-filter grammar has no alternation (*"Disjunctions are not supported yet"*).

**What the network layer applies.**  Not what the parser accepts.

- `block` is applied — to navigations and to subresources — **but only when the
  trigger names the host in `url-filter`**.

  The trigger this adapter shipped until now used `if-domain`, which in this
  format is about the *top-level document's* domain, not the request's host: a
  rule for `127.0.0.1` built that way left a subresource to `127.0.0.1` on a
  page from `localhost` untouched, and blocked a navigation to `127.0.0.1` only
  because that page's own domain was the host.

  A `url-filter` of `^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]*\.)?<host>[:/?#]` blocks
  the subresource and leaves the page from another host alone.
- `make-https` is parsed and **not applied**: a navigation to
  `http://127.0.0.3:PORT/` and a subresource to the same host both went out as
  plain HTTP, with the rule list installed and the trigger matching.
- `modify-headers` is parsed and **not applied**: a request matching the rule
  arrived at the listener with no rewritten header, for a navigation and for a
  subresource alike.

**The other routes are closed.**

`WebKitPolicyDecision` has `use`, `use_with_policies`, `ignore` and `download`
and no redirect decision; `webkit_navigation_action_get_request()`'s
documentation says *"Modifications to the returned object are not taken into
account when the request is sent over the network"*;
`webkit_uri_request_get_http_headers` is a read-only view of a request copy.

The one API that can rewrite a request in flight is
`WebKitWebPage::send-request`, which modifies the request and its
`SoupMessageHeaders` and can cancel the load — and it lives in the **web process
extension** interface (`webkitgtk-web-process-extension-6.0`), i.e. a shared
library loaded into the sandboxed web content process and fed rules over a
message channel.

This adapter has no process-side component (ADR-064).

## Options

1. **Emit `make-https` and `modify-headers` because the parser accepts them.**
   They would be silently inert: a person who upgraded a host would see plain
   HTTP, and a person who set a header would see it missing.
2. **Apply `upgrade` and `redirect` to top-level navigations in the adapter** —
   ignore the navigation in `decide-policy` and load the new URL.

   It would work for the address bar and not for a subresource, which is a
   silent partial application of a rule the contract says covers every request,
   and the core has no per-engine branch to say so.
3. **Add a web process extension** so `send-request` can do all four.  That is a
   second artifact inside the sandboxed web process plus a rule channel into it:
   a task of its own, not a slice of this one.
4. **Block only, with the host in the trigger, and refuse the other three by
   name with these measurements in the sentences.**

## Decision

**Option 4.**

- **The block trigger names the request's host.**

  `host_url_filter(pattern)` builds
  `^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]*\.)?<escaped host>[:/?#]`, which is the
  contract's "the host is the pattern or a subdomain of it" expressed in the one
  place the content blocker actually reads it.

  `if-domain` is gone from this adapter; it answers a different question.
- **`upgrade`, `redirect` and `headers` are refused by action name**, each with
  its own measured reason (`refusal_of`), and a rule set holding one is refused
  **whole** — the block rules in it are not installed either, because a set that
  is half-applied is a policy the person never wrote.
- **the engine capability matrix's row stays `negotiated`**, and its reason now
  says exactly what works: block rules match the host a rule names, subresources
  included; the content blocker's `make-https` and `modify-headers` actions are
  parsed and not applied by WebKitGTK 2.50.3, and there is no redirect action.

  The evidence names the probe's checks.
- **The probe is the proof, with a control.**

  "a block rule keeps a request to its host from reaching its listener" first
  loads a page with *no* rule in force and requires its image's listener to be
  reached (so a quiet listener is not a vacuous pass), then installs a block
  rule for the image's host and requires the listener to stay empty while the
  page's own host — `localhost` — still loads.

  Each load embeds a fresh image URL, so the page cache cannot answer for the
  engine.  "an upgrade, redirect or headers rule is refused by its action's
  name" requires each refusal to carry its action's name.

  The probe is 26 checks.
- **No new dependency, no protocol change, no core change.**  The rules are
  compiled into the same content filter the adapter already saved.

## Consequences

- **Blocking works where it did not before.**  Until this release a block rule
  for a host did nothing to a subresource on another page — the shape a
  blocklist mostly has — and blocked every request of a page that *was* on that
  host.

  Both are fixed by the trigger, and a listener now proves it.
- **Two of the three refusals are about the engine, not the format.**  `upgrade`
  and `headers` have content-blocker actions; WebKitGTK 2.50.3 does not apply
  them.

  A later WebKit that does is a one-line change in this adapter plus a probe
  check, and the ADR's measurements are what a future reader compares against.
- **The remaining route is named.**  A web process extension's `send-request`
  can apply all four actions to every request.

  Nothing in this tree ships one, and the cost is not small: a second artifact,
  loaded into the sandboxed web process, with a rule channel that has to stay in
  step with the policy bundle.
- **A URL filter has no alternation.**  WebKit's parser refuses `|`, so the
  trigger ends the authority with one character class rather than `(...|$)`.  A
  URL WebKit normalises always ends its authority in `/`, `?` or `#`.

## Amendment for issue #57 (2026-12-30)

The policy bundle now carries an `allow` action and path, page-domain, party and
resource-type matchers (ADR-103).  WebKit's content blocker applies `block` and
`allow` rules:

- `url-filter` names the request host, with a literal path prefix when present;
  `if-domain` and `unless-domain` now express page-domain includes and excludes,
  with a leading `*` for each host and its subdomains; `load-type` carries
  first/third party; `resource-type` carries the mapped resource kinds.
- `allow` is emitted after every block as `ignore-previous-rules`, so an allow
  rule wins over a matching block regardless of order.
- A rule combining included and excluded page domains is refused by name because
  the content-blocker format allows one top-document condition per trigger; the
  core compiler never emits that mixed form.
- `upgrade`, `redirect` and `headers` remain refused by name for the measured
  reasons above, and a rule set holding one is still refused whole.
- The capability row stays `negotiated`; the probe now checks path,
  page-domain, party, resource-type, allow and mixed-domain refusal cases as
  well as the original block/control and refused actions.  The probe is 36
  checks.

## What this does not decide

Content-blocker store reuse, a blocked-request counter and ITP (#39), WebKit's
budgets (#38), a web-process extension for `send-request`, and Chromium's row
(unchanged: its resource handler applies all five actions).
