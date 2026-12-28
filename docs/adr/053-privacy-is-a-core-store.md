# ADR-053 — permissions and certificate exceptions are a core store

- Status: accepted
- Date: 2026-12-12
- Milestone: M5 (M5-01 and M5-02, the engine-neutral half)
- Related: ADR-009 (request contexts), ADR-034 (CEF OSR), invariant 2 (the
  engine renders, the core decides), invariant 4 (one writer per state),
  invariant 6 (no engine branch in the core), invariant 12 (paths are values)

## Context

A page asks for a camera, a microphone or a location, and the answer is not a
property of the renderer: the same person, on the same origin, expects the same
answer after a restart and on another view of the same site.  A certificate
error has the same shape.

The engine can show the question and remember an answer for its own process, but
then the policy dies with the renderer, a second engine has a different answer,
and a person cannot list or revoke what they allowed.

The core already owns browser policy, and M5-01 and M5-02 ask for per-origin
decisions with revoke and expiry, made through one engine-neutral surface.

The engine adapters did not yet report a permission request or a certificate
error when this record was written.  Chromium's CEF handlers existed, but the
bridge that would turn them into protocol requests was M6's capability work.

The store, its file, its commands and its API could be built and tested then,
and the adapters call them without a second model: WebKit's permission route
arrived in v0.44.0 and Chromium's in v1.1.7 (M6-01c, #30).

## Options

1. **Let each engine store its own answers.**  Chromium's profile already has a
   permission store and certificate exceptions.

   It is the shortest path for Chromium and the wrong one for anansi: a second
   engine would start with no answers, a person could not list them from Scheme,
   and the policy would be outside the process that invariant 2 says decides.
2. **Keep one global "accept everything" switch.**  A certificate bypass flag is
   a security hole with a friendly name: it applies to every origin, it cannot
   expire, and it turns a typed warning into a habit.

   M5-02 explicitly forbids it.
3. **A core store keyed by origin, with a narrow, expiring certificate exception
   and a persisted envelope.**  The store is a value a mode can build and test,
   the session owns one, and the file is state under the XDG directory.

   Engine adapters ask the core and report the answer; they never keep a second
   copy.

## Decision

Option 3.

**`(anansi privacy)` is the model.**  A permission is
`(origin, kind, verdict, duration)`.

The kinds are `camera`, `microphone`, `geolocation`, `notifications`,
`clipboard-read`, `fullscreen`, `pointer-lock` and `downloads`; the verdicts are
`allow` and `deny`; the durations are `once`, `session` and `always`.

The origin is the canonical `scheme://host[:port]` of an http or https URL: the
scheme and host are lowercased, the default port is dropped, a path, query,
fragment and userinfo are dropped, and anything else answers `#f`.  One answer
exists per origin and kind; a later grant or deny replaces it.

`permission-answer!` returns the verdict and consumes a `once` decision, so a
page that asks twice gets two questions.  `session` answers last until the core
exits and is never written.  `always` is written.

`permission-revoke!` removes one answer and `permission-revoke-origin!` removes
every answer for one origin; both answer whether they changed anything (the
origin-wide one answers a count), so a command can say what happened instead of
pretending.

**A certificate exception is one https origin and one positive expiry second.**
There is no wildcard, no scheme-wide and no global flag.

`certificate-exception-valid?` takes the time as an argument: an exception that
expires exactly at `now` is over, and an expired entry stays in the store so a
report can say what expired rather than disappearing silently.

Adding an exception requires an https origin and a positive expiry second;
removing it answers whether it was there.

**The file is one s-expression with a digest.**

The envelope is
`(anansi-privacy-file (version 1) (digest "sha256:...") (privacy ...))`; the
digest covers exactly the text of the privacy datum, so a formatter cannot
invalidate a file; a hand edit is refused unless the editor also recomputes the
digest, because this is an integrity check and not a signature.

The writer is atomic and mode 0600, beside the history and bookmarks files.  The
reader refuses a second datum, an unknown version, a bad digest, an unknown kind
or duration, and an entry with the wrong number of fields.

`load-privacy-file` is the tolerant reader a browser starts with: a missing file
is an empty store, a torn file is an empty store with one sentence in
`*Messages*`, and the bad file is left in place until a decision changes.

A session with no file keeps its store in memory, so a test and a browser that
has not met its data directory touch nothing.

**The session owns the store and the six commands.** `make-session` takes
`#:privacy` and `#:privacy-file`; `main` passes
`(default-privacy-file)` (`$XDG_STATE_HOME/anansi/privacy.scm`, else
`$HOME/.local/state/anansi/privacy.scm`). The commands are:

- `permission-decision`: ask for a kind on the focused page, then allow or deny
  for once, this session or always;
- `permissions`: list every remembered decision, sorted by origin and kind;
- `permission-revoke`: choose a decision and remove it;
- `certificate-exception-add`: choose one day, seven days, thirty days or one
  year for the focused https origin;
- `certificate-exceptions`: list every exception with its expiry;
- `certificate-exception-remove`: choose an exception and remove it.

All six take no argument, so `M-x` reaches them, and all are in the public API
with their store writers. A permission command on a page with no http or https
origin refuses by name; the certificate add command refuses an http page.

**What is deliberately not here.**  The password backend and autofill (M5-03),
proxy and Tor contexts (M5-04), the blocklist UI, storage clearing and download
safety rules (M5-05) remain open.

Chromium's permission bridge landed in v1.1.7 (M6-01c, #30) and WebKit's in
v0.44.0; the adapters still do not report a certificate error into these calls,
so certificate exceptions remain the store's ready half.  The core has no engine
branch: it never names Chromium, CEF or a profile path.

## Consequences

A mode can build a store, grant a decision, verify a certificate exception and
round-trip the file without a socket or an engine.  The core's suite proves the
ordering, the once-consumption, the origin isolation, the expiry edge and the
digest refusal.

A person can revoke a permission or an exception from `M-x`, and the file says
what they chose.

The cost is a second place where a permission can live if an adapter also keeps
its own; the rule is invariant 4: the core is the writer, and an adapter reads
its answer rather than storing one.  The file is not encrypted; it is mode 0600
and holds origins and verdicts, not passwords.

A certificate exception is a deliberate security decision with a deadline, and
the UI says the expiry rather than hiding it.

Since v1.1.7 Chromium's CEF `PermissionHandler` holds the page's callback, sends
`view.permission-request` to the core and applies `view.permission-decision`
through `Engine::apply_permission`; Chromium's own content setting is reset
before the next visit or reload so the core's store, not the profile, answers
every visit.

WebKit follows the same route since v0.44.0. Certificate error reporting remains
the honest limit of this record, stated in the release notes rather than implied
by the commands' existence.
