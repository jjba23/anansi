# ADR-069 — a filter is compiled once, and tracking is prevented by default

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#39, M9-03; finishes WebKit's content-blocker, session and
  tracking-prevention slice)
- Related: ADR-053 (privacy is a core store), ADR-064 (the WebKit adapter is an
  in-process GTK view), ADR-068 (WebKit's request rules, measured)

## Context

M9-03's first half landed with the adapter: block rules are a
`WebKitUserContentFilter`, and each view has its own `NetworkSession` —
ephemeral by default, or under `ANANSI_CACHE_DIR` — which is what makes the
per-view proxy, cookies and storage the engine's own facilities rather than a
shared jar.

Three things were left open, and this is the ADR that closes them.

**The filter store was written on every install.**

The adapter saved its compiled filter under a content-addressed identifier
(`anansi-rules-<hash of the JSON>`) on every `set_intercept_rules` call, so the
same rules compiled again and rewrote the same file each time the core sent a
bundle, and nothing ever removed a filter the rules no longer named.

**Two API facts, checked in `webkitgtk-6.0`'s headers and the `webkit6` bindings
rather than assumed.**

`webkit_user_content_filter_store_load(store, identifier, …)` exists beside
`save`, `save_from_file` and `remove`, so a filter saved under an identifier can
be *loaded* rather than compiled.

And `webkit_network_session_set_itp_enabled` / `_get_itp_enabled` have existed
since 2.40; the documentation says ITP collects resource load statistics and
uses them to refuse third-party cookies from trackers across sites, and that
while it is on a `WEBKIT_COOKIE_POLICY_ACCEPT_NO_THIRD_PARTY` accept policy is
ignored in favour of `ACCEPT_ALWAYS`.

**ITP was never enabled.**  WebKitGTK's default is off, and the adapter did not
set it, so a view had no tracking prevention of the engine's own.  The core's
blocklist is the user's explicit policy and stays that; the question here is what
the engine does when the user has written no rule at all.

## Options

ITP:

1. **Leave it off, and document the blocklist as the mechanism.**  Anansi's
   posture is privacy-first, and a person should not have to write a rule for
   every tracker to avoid being tracked across sites.
2. **Leave it off and expose it as a policy the core could switch on.**

   That is an `Engine` trait addition and a core command — a core change, which
   M9's exit criteria say it does not need, and which would put an engine's own
   feature in the browser's policy vocabulary beside things that are policies.
3. **Turn it on for every view and document the trade-off.**

The filter store:

1. **Keep saving on every install.**  It works and it recompiles a rule list the
   engine already has, rewriting a file the engine already wrote — churn in a
   store the browser is supposed to keep quiet, and a compile per bundle reload.
2. **Load by identifier first, save only when the store has nothing, and remove
   the filter a rule set replaces or no longer names.**

## Decision

**ITP on (option 3); the store loaded before it is written (option 2).**

- **Every view's `NetworkSession` is created with `set_itp_enabled(true)`**, in
  `attach`, right after the session is made — ephemeral or not, because the
  ephemeral session is the default one and it is where tracking prevention
  matters most.

  The reason is `docs/security.md`'s: the blocklist is the user's explicit
  policy, ITP is the engine's own cross-site tracking prevention, it needs no
  policy bundle to work, and it is what Safari ships on by default.

  The trade-off WebKit documents is stated in `docs/security.md` rather than
  discovered later: while ITP is on, a `NO_THIRD_PARTY` accept policy is ignored
  and ITP's statistics decide.  This tree sets no accept policy of its own.
- **The policy is checkable.**
  `WebKitEngine::tracking_prevention_enabled(view)` is an inherent method that
  asks the view's session (`is_itp_enabled`) rather than restating what `attach`
  set, and the probe asserts it for an attached view.

  It is deliberately *not* in the `Engine` trait: it is the adapter's policy,
  not the core's vocabulary, and adding it there would be a core change.
- **A filter is loaded before it is saved.**

  `set_intercept_rules` keeps the identifier it installed; the same identifier
  is a no-op (the rules are already in force), a different one is looked up with
  `store.load` and only compiled with `store.save` when the store has nothing
  under that name.

  The identifier is a hash of the filter's own source, so a file under it *is*
  the rule set — nothing else has to be trusted to make the reuse sound.
- **The store holds the rules in force and nothing else.**

  A rule set that replaces another removes the saved filter it replaced;
  clearing the rules removes the saved filter *and* takes the filter off every
  view, so a cleared bundle leaves nothing behind in the profile and no view
  keeps blocking.
- **`filter_store_directory()` is public** (`ANANSI_CACHE_DIR/webkit/filters`,
  or the temporary directory when no profile is set) so the probe can read it.
- **The probe is the proof, and it asserts absence as well as presence.**

  "an unchanged rule set reuses its saved filter and a changed one replaces it"
  reads the store directory before and after: one file after an install, the
  same file with the same length and modification time after installing the same
  rules again, the same file untouched after a *fresh engine* is handed the same
  rules (which is the `load` path — the fresh engine has no identifier in
  memory), one different file after a changed rule set, and an empty directory
  after clearing.

  "a block rule keeps a request to its host from reaching its listener, and
  clearing it lets the request through again" adds the clearing half: after
  `set_intercept_rules(&[])` the same request must reach the listener, which is
  the filter being taken off the view and not only out of the store.

  "the view's network session has tracking prevention on" asserts the ITP
  answer.

  "a cookie set in one view is not visible in another" sets a cookie through one
  view's page and reads `document.cookie` back from a second view attached to
  the same origin.  The probe is 29 checks.

## Consequences

- **A bundle reload no longer recompiles the rule list**, and a restart loads it
  from the profile's cache instead of compiling it again.  The first install of a
  rule set still compiles, which is the cost of content addressing.
- **The cache does not grow with the bundle's history.**  One saved filter at a
  time, removed when replaced or cleared.
- **Tracking prevention is on and can be seen to be on.**

  A person who wants it off has no switch in this release: turning it off is a
  policy the `Engine` contract does not have a name for, and inventing one is a
  core change with a design question behind it (is "no tracking prevention" a
  browser policy or a per-site exception?).

  That is named here as follow-up work rather than hidden.
- **A blocklist rule and ITP are different tools and both are on.**  A rule is
  the user's explicit refusal of a host; ITP is the engine's own statistical
  refusal of third-party cookies across sites.

  Neither replaces the other.
- **The ephemeral path is tested where it matters.**  Cross-view cookie isolation
  is the property that makes per-view sessions worth having, and it now has a
  check beside the per-view proxy one.

## What this does not decide

A switch or per-site exception for ITP (see above), ITP's summary report in the
core's UI, a content-blocker *store* shared across profiles, an
`ANANSI_CACHE_DIR` retention policy, and Chromium's equivalents — CEF's are its
own request context and the core's blocklist, unchanged.
