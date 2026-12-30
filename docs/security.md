# anansi — threat model and review

*M7-05's review of the protocol, the core, the engine and the files*

> This is the review docs/quality.md the security and privacy chapter asks M7-05 for.  It names what
> anansi holds, who can reach it, what crosses each boundary, and the findings the
> review has left open, ordered by severity.  A finding that can be tested says
> where the test is; a finding that cannot says what would test it.

# Scope and method

The review covers the tree as it stands at `v0.31.0`: the Guile core (`core/`),
the Rust host workspace (`host/crates/`), the Chromium adapter (CEF, pinned and
fetched per ADR-041), the platform layer (`platform-linux`), the background jobs
(crawl and link check), and the files anansi writes.

It reads the code and the tests rather than a deployment: there is no server, no
account and no telemetry in this tree.

The tree has since gained a second engine adapter (WebKitGTK 6.0, `v0.43.0`,
ADR-064, extended in `v0.44.0` with an inspector, permission resolution and
document-start preloads, ADR-065); what those add is noted under *The WebKit
adapter* below and in the review log.  Servo is still absent from the tree.

Severity is about who has to act to reach the asset:

| Severity | Meaning |
| --- | --- |
| `P0` | Reachable by a page or a remote party without a user action beyond visiting a page or loading a file it named; or breaks the engine sandbox, the certificate validation or the file permissions. |
| `P1` | Reachable by something the user installed or configured (a config file, a mode) but not by a page; or a definite loss of a promised protection. |
| `P2` | A hardening gap: a defence that would be good to have, or a claim that is narrower than the code. |

## Result: no P0 finding.

# Assets

| Asset | Where it lives | Who has a legitimate claim |
| --- | --- | --- |
| Page content and session cookies | the engine's profile and memory | the engine, for the page's origin |
| History, bookmarks, sessions, outlines, the page tree | `$XDG_*`/anansi/*.scm, mode 0600 | the user |
| The privacy store (permission grants, certificate exceptions) | `$XDG_STATE_HOME/anansi/privacy.scm`, 0600 | the user and the core |
| Passwords | the injected backend (pass/keepassxc/1password); never a browser file | the user's password store |
| Config and modes | the user's config file and mode files | the user |
| Filter lists | the local files the `adblock-lists` row names | the user |
| The IPC socket and its token | the runtime directory, socket 0600, token 64 hex chars | the host and the core of one session |
| The engine process | CEF's or WebKitGTK's own sandboxed process tree | the engine |

# Boundaries and what crosses them

## Page to engine (untrusted to sandboxed)

The page is untrusted content.

The engine's sandbox and site isolation are never disabled (quality.md the
security and privacy chapter), and the conformance suite asserts the sandbox
flags it launches with: `host/crates/engine-chromium-cef/tests/conformance.rs`
checks that a zygote process exists with `--type=zygote`, no
`--no-zygote-sandbox` is passed, and no children appear outside the expected
tree.

The WebKitGTK adapter is held to the same rule and never sets
`WEBKIT_DISABLE_SANDBOX`.  The engine is the only component that parses HTML and
CSS (invariant 1); the core and the host treat page facts (title, URL, load
state, script results, accessibility tree) as data.

## The WebKit adapter (added in `v0.43.0`)

WebKitGTK 6.0 is the second engine in the tree (ADR-064), and it is held to the
same rules as Chromium's:

- **The sandbox stays on.**  WebKitGTK's bubblewrap sandbox and its Web and
  Network processes are never disabled, and `WEBKIT_DISABLE_SANDBOX` is not set
  by this tree anywhere.

  A distribution whose sandbox cannot run is reported unavailable rather than
  papered over, exactly as for CEF.
- **The view has a surface, and only a surface.**

  Off-screen each view is a WebView in a fixed-size, undecorated, **minimized**
  GTK window, because a snapshot needs a mapped surface; the window is a
  host-side off-screen detail and never the browser window.

  The frames it produces take the same route every engine's frames take: the
  page surface in the session's owner-only runtime directory (ADR-044), which is
  as private as the socket that sits beside it.

  In a **windowed** session (ADR-080) the widget is in the browser window's own
  page area instead: no page surface is written, and the engine-control wire is
  the window's existing pipe, which the launcher's owner-only runtime directory
  holds.

  The sandbox is the same in both shapes.
- **Each view has its own session.**

  A per-view ephemeral `NetworkSession` is what makes the per-view proxy
  (`WebKitNetworkProxySettings`) and per-view cookies and storage the engine's
  own facilities, not a shared jar with a filter in front.

  `ANANSI_CACHE_DIR` is the data directory when the session is not ephemeral,
  the same rule Chromium's profile follows.  A cookie one view's page sets is
  that view's alone, which the probe asserts by reading it back from a second
  view.
- **Intelligent Tracking Prevention is on, and it is deliberate (ADR-069).**

  Since `v0.48.0` every view's session is created with
  `webkit_network_session_set_itp_enabled(TRUE)`: WebKit collects resource load
  statistics and uses them to refuse third-party cookies from trackers across
  sites.

  WebKitGTK's default is off, so this is a decision and not an inherited one.

  The reason is the posture: the core's blocklist is the user's **explicit**
  policy and ITP is the engine's own cross-site tracking prevention, which needs
  no policy bundle to work and which Safari ships on by default; asking a person
  to opt in to not being tracked would be the wrong default.

  The trade-off the WebKit documents is named here rather than discovered later:
  while ITP is on, a `NO_THIRD_PARTY` cookie accept policy is ignored and ITP's
  own statistics decide instead.

  This tree sets no accept policy of its own, and the statistics live in the
  view's own data store — in memory for an ephemeral session, under
  `ANANSI_CACHE_DIR` otherwise.
- **A blocklist is compiled once and stored by content.**

  Since `v0.48.0` the saved content filter is named by a hash of its own rules
  and is **loaded** when a rule set is installed again, rather than compiled
  again; a rule set that is cleared, or replaced by another, takes its saved
  filter with it (ADR-069).

  The store holds the rules in force and not a history of what was once blocked.
- **The adapter is behind a feature and off by default.**  `webkit-runtime`
  gates the real adapter the way `cef-runtime` gates Chromium's, so a build that
  has no WebKitGTK links no WebKit library at all.

  Availability is the feature plus the library, and a build without either says
  so with a sentence.
- **The gaps are refusals, not silent passes.**  No upgrade, redirect or header
  rewrite is named in the adapter's capability rows and refused with a reason.
- **The accessibility tree is read, not queried.**  Since `v0.46.0` the WebKit
  adapter exports the page's accessibility tree by reading the session's AT-SPI
  bus, where WebKit publishes it for assistive technology (ADR-067).

  It sends nothing to the page, runs no script in it and parses no HTML: the
  adapter asks the bus for the objects the engine already published, and the
  export is data (roles and names) rather than an action on the page.

  Chromium's export, since `v1.1.8` (ADR-081), comes from CEF's own
  accessibility handler: the renderer publishes Chromium's AX tree to the
  embedder and the adapter applies it to a per-view snapshot, with no DevTools
  or CDP endpoint opened (the command-line change is
  `--force-renderer-accessibility` and the sandbox stays on).

  Nothing is sent to the page and the export is data.
- **A preload is the host's compiled policy, not page script.**

  Since `v0.44.0` the WebKit adapter runs document-start preloads (ADR-065): the
  scripts are the host's compiled `document-start` content rules, read from disk
  when the policy is set, and they are installed through the view's
  `WebKitUserContentManager`.

  A page cannot ask for one, and an engine without the `Preload` capability --
  Chromium -- refuses the rule by name rather than running it late.
- **The inspector is the user's, and permission answers are the core's.**

  Since `v0.44.0` the WebKit adapter enables developer extras and
  `open_devtools` shows `WebKitWebInspector`, which is a local tool the user
  asked for and not an interface a page can reach; and a page's
  `permission-request` is queued as a `WebKitPermissionRequest` and resolved by
  `apply_permission`, so the answer comes from the core's privacy store
  (=docs/manual.md, permissions) and not from the page.

  Since `v1.1.7` Chromium's CEF `PermissionHandler` follows the same rule
  (M6-01c, #30): it holds the prompt or media callback, sends
  `view.permission-request` to the core and applies `view.permission-decision`
  through `apply_permission` only for the named view and origin; unknown masks
  and non-http origins are denied, and CEF's own content setting is reset before
  the next visit so the browser profile cannot answer in place of the core.

Servo is still not in the tree; its unprivileged, no-sandbox-claim rule below is a
post-1.0 design statement, not a description of code.

## Engine to host (sandboxed to trusted platform layer)

Events cross as schema-checked JSON on a Unix socket; nothing from the page is
evaluated.

Capabilities the engine lacks are refused by name (`EngineError::Unsupported`,
`capability-missing` on the wire), never emulated by a second implementation:
tests in `host/crates/view` and the conformance suite refuse each missing
capability with a sentence.

## Host to core (trusted platform layer to trusted policy)

The wire is newline-delimited UTF-8 JSON, one line at most 1 MiB, validated from
the schema on the Rust side and from its independent mirror on the Guile side.

Both sides now refuse an over-long line **before** holding it: the Rust decoder
checks the length before parsing, and the core reads through a bounded reader
(`read-line-bounded` in `core/anansi/ipc.scm`) that holds at most the bound plus
one character.

A line that is not JSON, is not one of the closed envelope shapes or names an
unknown method or event is a named refusal (`malformed`, `unknown-method`), not
a crash; `host/crates/ipc/tests/fuzz.rs` mutates every valid fixture line 5,000
times and asserts exactly that.

## Socket and token

The session's socket is created 0600 in a directory the launcher creates 0700
and removes on the way out; the handshake carries a 64-character lowercase-hex
token minted per run, and a wrong token or an unsupported version is refused
before any method is served (`host/crates/ipc/src/transport.rs`,
`tests/socket.rs`).  The third gate -- the peer's credentials -- is asked first:
`platform-linux`'s listener reads `SO_PEERCRED` from every accepted socket
through tokio (no `unsafe` and no libc there), hands the peer's uid, gid and pid
over with the stream (`anansi_platform::PeerCredentials`), and the handshake
refuses a peer whose uid is not the user the endpoint belongs to
(`HandshakeError::ForeignPeer`) before it is allowed to say hello.

The `peer-credentials` service row in `--doctor` is the one Linux answers.  See
finding R-2 (closed in `v0.54.0`).

## Config file to core (user-installed to browser)

The config file is Scheme, and until M7-05 it was evaluated with the whole Guile
language: `(system "...")` could run a process from a config.

Since `v0.54.0` the language is a **positive allow-list** rather than a
deny-list in front of the whole interpreter (M7-06's R-1, ADR-079): the core
evaluates a config in a module into which only the syntax and the pure
procedures `core/anansi/config.scm`'s `%language-names` lists are imported
(`define`, `lambda`, `let`, `cond`, `map`, `filter`, `string-append`, `format`,
`number->string`, `getenv` and the rest of the list library), so a name nobody
listed is an unbound variable the loader reports as a finding rather than a
capability nobody thought to refuse.

The dangerous names a person still reaches for -- process creation, file
mutation, file opening other than `anansi-include`, reading from input ports,
the module system, dynamic loading, networking and process exit -- stay shadowed
by refusing procedures as well, so they get the sentence that says **why**
(`refused-form`, which `--check-config` prints and exits non-zero on).

An include must be a relative path inside the configuration root; an absolute
path, a `..` escape and a symlink that leaves the root are refused with both
paths named.

The evaluation is bounded in wall-clock time: a load that runs longer than its
bound (5 s by default; `load-config-file` takes `#:evaluation-seconds`) is
refused with a `timeout` finding that is fatal like a refused form, so a loop
cannot hang `--check-config` or a reload.

`core/tests/veritas/unit/config.scm` proves each family, the bound, the
allow-list and that the shipped config (`resources/demo/config.scm`, the emitted
default) still loads.  See finding R-1 for what the sandbox still is not.

## Modes to core (user-installed to browser)

A mode is Scheme that runs in the core's process.  User mode files are loaded
from `<config dir>/modes/*.scm` as trusted Scheme (ADR-106), not through the
configuration language's allow-list sandbox, because a mode needs the language
to define commands, hooks and modes.

It declares its capabilities (`network`, `filesystem`, `clipboard`,
`page-write`, `process`, a closed vocabulary `make-mode` checks), the bundle
carries them as data (`core/anansi/policy.scm`), `describe-mode` shows what was
declared and what was granted, and `--dump-policy` prints them.

Since `v0.54.0` the core prompts the first time a mode that declares a
capability the session has not been granted is enabled, and the answer is
recorded for the session.

See finding R-3 (closed in `v0.54.0`), which also says what a grant does not
pretend to be: a record of consent, not an OS sandbox.

**Ad blocking is data compiled in the core (ADR-103).**  The `adblock` mode
reads the local filter-list files named in `adblock-lists`; it declares
`filesystem` and is prompted for it like any other mode.  The compiler in
`core/anansi/adblock.scm` never opens a file, starts a process or evaluates
list content: it parses a bounded subset of Adblock Plus/EasyList and hosts-file
syntax into engine-neutral `block` and `allow` intercept rules with literal
path, page-domain, party and resource-type matchers, and into generic or
site-scoped CSS content rules.  It widens no rule the contract cannot match:
unsupported options, negated types, wildcard paths, extended cosmetic rules and
scriptlets are counted in `adblock-skipped` and shown by `adblock-prompt`, and a
list file that cannot be read compiles to no rules and is named there.  An
exception becomes an `allow` rule or a narrower sheet, so allow wins over a
matching block.  No scriptlet language, remote fetch or extension API is added.

## Background jobs (trusted code, untrusted network)

Crawls and link checks run in their own unprivileged child process with their
own user agent, no cookie jar, no cached credentials, no engine, a rate limit,
a URL budget and robots.txt; cancellation is by signal.  The sandboxing and the
budget live in `host/crates/jobs` and are tested against a local fixture site.

## Files

History, bookmarks, session, outlines, privacy and the new page tree are
written atomically (temporary file, `chmod 0600`, `rename`) so a crash leaves
the previous file and never a torn one.  The page tree's file is the newest
(M7-03) and follows the same writer.

# Findings

## R-1 (P1) — closed in `v0.54.0`: the config sandbox is an allow-list with a wall-clock bound

**What was true:** a deny-list in front of the whole interpreter (a name the table
did not list, or a future Guile export with a new name, was not refused), no
bound on time or steps.

**What is true now (v0.54.0, ADR-079):**

- **A positive allow-list.**

  `config-user-module` imports only the names `%language-names` lists -- the
  syntax and the pure procedures a settings file needs, copied one binding at a
  time from `(guile)`, `(srfi srfi-1)`, `(srfi srfi-13)`, `(ice-9 format)` and
  `(ice-9 receive)` -- instead of `module-use!` on the whole of `(guile)`.

  A name outside the list is an unbound variable, which the loader reports as a
  `failed-form` finding naming the name; a future Guile export is outside the
  list by construction.
- **The refusing procedures stay**, so the names a person still reaches for
  (`system`, `eval`, `load`, `open-file`, `use-modules`, `dynamic-link` ...) get
  the sentence that says why and not a bare unbound variable.
- **A wall-clock bound.**

  `load-config-file` runs the evaluation under `SIGALRM` (a real alarm: the
  language has no step counter and Guile offers no hook to count one) for
  `#:evaluation-seconds` (5 by default) and refuses a load that runs longer with
  a `timeout` finding that is fatal like a refused form.

  The handler is put back afterwards, so a later load in the same process is
  bounded only by its own clock.
- What did **not** change: reflecting into `(anansi config)`'s own definitions
  is still reachable (that is how a nested load starts); an include is still
  confined to the configuration root and its depth; a refused or failed form
  still drops every setting the file made.

  The sandbox is still a language contract and not an OS sandbox: the core is
  trusted browser logic.

**Tests:** `core/tests/veritas/unit/config.scm` -- "M7-06 R-1 a config that never
finishes is refused by the time bound" (a loop is refused in about a second, the
finding names the bound, the file's settings are dropped and a later load is
unaffected) and "M7-06 R-1 the configuration language is an allow-list, not the
interpreter" (`(gensym)` is a failed form naming the name; arithmetic, strings
and `number->string` still load), beside the existing per-family refusal tests.

## R-2 (P2) — closed in `v0.54.0`: the socket checks peer credentials

**What was true:** `SO_PEERCRED` was not verified; the mode (0600), the directory
(0700) and the per-run token were what v0 had, and `platform-linux` reported the
missing service by name rather than emulating it.

**What is true now (v0.54.0, ADR-079):** the gate is in place and it is asked
first.

`platform-linux`'s `LocalListener` reads `SO_PEERCRED` from the accepted socket
through tokio's `peer_cred()` -- no `unsafe` and no libc dependency in that
crate, which is what the old refusal named as the obstacle -- and the accepted
stream carries the peer's uid, gid and pid as
`anansi_platform::PeerCredentials`, a portable value with no OS type in it; the
listener also reports the uid and gid of the socket it bound.

`anansi-ipc`'s handshake compares the two before it reads a hello and refuses a
peer from another user with `HandshakeError::ForeignPeer`, naming both uids.

A tier whose socket has no such call answers `None` on both sides and the check
is skipped -- the mode and the token are still the two gates there, and the
`peer-credentials` service row says which tiers report credentials (`Linux` does
today; macOS keeps its named refusal because `LOCAL_PEERCRED` needs `libc` and
`unsafe`, and the Windows stub keeps its own).

**Tests:** `platform-linux/src/transport.rs`'s
`an_accepted_stream_carries_the_peers_credentials_and_the_listener_its_owner` (a
real socket in this process: the peer is this user and the kernel names this
pid), `anansi-ipc/tests/socket.rs`'s
`an_accepted_connection_carries_the_credentials_the_kernel_reported` (the whole
handshake, with both numbers read from the contract) and
`ipc/src/transport.rs`'s
`a_peer_that_is_not_the_endpoints_user_is_refused_before_it_can_say_hello` (a
real accept whose listener claims another user: the refusal is `ForeignPeer`,
not a timeout).

`platform-linux`'s service tests assert `peer-credentials` is the one row the
inventory reports available.

**What it does not claim:** a process already running as the same user can still
read the token from the runtime directory, so this closes the same-user
confusion between two sessions' sockets and not a same-user attacker; the
directory (0700), the mode (0600) and the token remain the other gates.

## R-3 (P1) — closed in `v0.54.0`: a mode's capabilities are a closed vocabulary, a prompt and a grant

**What was true:** the capability list was declaration, compilation and report and
not a gate, and there was no prompt and no grant store.

**What is true now (v0.54.0, ADR-079):**

- **A closed vocabulary.**

  `mode-capability-vocabulary` is the five of `docs/quality.md` the security and
  privacy chapter (`network`, `filesystem`, `clipboard`, `page-write`,
  `process`) and `make-mode` refuses a declaration outside it, naming the five.

  A word nobody can grant is refused where the mode is defined instead of
  becoming a capability that is silently never asked about.
- **A prompt on first use.**

  `enable-mode` checks the mode's declared capabilities against the session's
  grants; when one is not granted it opens a prompt -- "The mode <name> asks for
  <capabilities>" with `Allow` and `Deny` -- and answers `#f` rather than
  enabling the mode.

  `Allow` records the grant for the session and enables the mode; `Deny` leaves
  the mode off and says so in the echo area.

  The configuration's own `modes` row passes `#:grant #t` -- it is the person's
  instruction -- and records the grant without asking.
- **A recorded grant.**  The session holds the grants as an alist of mode name
  to granted capabilities (`session-mode-grants`, `grant-mode-capabilities!`,
  `session-mode-granted?`).

  It is for the session only and never written to disk, so a later run asks
  again; a grant outside the vocabulary is refused by name.
- **A report.**  `M-x describe-mode` prints "Declares capabilities: network, clipboard"
  and, once granted, "Granted capabilities: network, clipboard" beside it.

**What it still is not:** a mode is arbitrary Scheme in the core's own process,
and the core cannot take away what the language gives it.  The grant is a record
of consent -- asked for, remembered and shown -- and not an OS sandbox.

A mode that can do something the language allows still can; the capability list
is what it declared and what a person allowed, which is what `docs/quality.md`
the security and privacy chapter asks for, and the module-level enforcement it
also mentions is a later decision.

**Tests:** `core/tests/veritas/unit/mode.scm` (a capability outside the five is
refused naming the vocabulary; `mode-capability-vocabulary` is the five) and
`core/tests/veritas/unit/session.scm` ("M7-06 R-3 a mode's capability is asked
for, granted and described" and "M7-06 R-3 denying a capability leaves the mode
off and says so").

## R-4 (P2) — no coverage-guided fuzzer, and the client wire has no peer-credential gate

`host/crates/ipc/tests/fuzz.rs` is a deterministic smoke (a fixed seed printed
with the test, 5,000 mutations of every valid fixture line, a panic caught and
reported with the seed and input) that runs in the gate.

It is not a coverage-guided fuzzer and does not claim to be: no new dependency,
no fuzz target crate.

The editor client wire (ADR-049, ADR-083) is in the tree since `v1.1.9`: the
core serves a separate opt-in socket (client.sock, mode 0600, its own protocol
version) and the launcher's token is published mode 0600 as client.token in the
0700 runtime directory, so a same-user process proves the handshake and another
user cannot read the token or open the socket.

Unlike the host/core socket (R-2), the client endpoint does not check
`SO_PEERCRED`: Guile's socket layer here has no portable peer-credential call,
so the mode and the token are the two gates.

A fuzz corpus for the client wire is still open -- its own unit spec covers a
wrong token, a wrong protocol, an unknown method and a malformed line, and the
Emacs suite drives the protocol against a double, but "the client wire where it
exists" is a named gap in the fuzzer's coverage.

## R-5 (P2) — crash recovery is detection, not restart, for the core and the window

An engine view crashes and recovers (M1-07: the core shows its crash page, the
restart key navigates the same view back; proved at the protocol level in
`core/tests/veritas/unit/core.scm` and against real Chromium in the conformance
suite).

A core or a window that dies ends the session with its own exit code and a
sentence naming which child died; the launcher has no restart policy in v0
(`host/crates/anansi-host/src/launcher.rs` says so out loud), and the new drills
in `host/crates/anansi-host/tests/crash.rs` prove that the session ends in
bounded time and leaves no socket.

That is availability, not confidentiality, and the README's restart policy is a
later task.

## R-6 (P2) — logs and redaction

The host and the core report handles, not URLs, on the wire and on stderr
("view.command v1 navigate"), and the privacy store's file is 0600.  There is no
claim of a complete URL-redaction pass and no test that asserts one; the quality
chapter's "logs local with URLs redacted" is a rule the code follows where it
has been looked at, not a test-asserted property.

A test that scans the announce paths' format strings for page data would be the
way to make it one.

# What the review did not cover

- macOS and Windows platform layers (M10, M11): the macOS crate's Library path
  rules and POSIX capabilities landed after the review (`v1.1.21`, ADR-096);
  its twelve macOS framework services and the Windows crate are not in the tree.
- The Servo adapter (M12): not in the tree; its unprivileged rule is a post-1.0
  design statement.

  The WebKitGTK adapter entered the tree after the review (`v0.43.0`, **The
  WebKit adapter** above): the note there states the properties the adapter is
  held to -- sandbox on, an ephemeral session per view, frames on the page
  surface, a feature that is off by default -- and it is not a line-by-line
  reading of the adapter's code.

  `v0.44.0` added the inspector, permission resolution and document-start
  preloads to it, and the same note covers what those are held to; none of them
  changed the sandbox, the session, the feature or the socket, and none is a
  line-by-line reading either.
- The password backends' own security (`pass`, `keepassxc`, `1password`): anansi
  shells out to them and never stores a secret in a browser file; their contract
  is theirs.
- The CEF distribution's own CVEs: a Chromium CVE is a release blocker
  (quality.md the security and privacy chapter) and the CEF bump is release work, not this review.

# Review log

| Date | Version | Finding set |
| --- | --- | --- |
| 2026-12-14 | `v0.31.0` | Initial review: R-1 to R-6; no P0. |
| 2026-12-15 | `v0.43.0` | Amendment: the WebKit adapter is in the tree (ADR-064). The sandbox, session and feature rules it is held to are noted under **The WebKit adapter**; R-1 to R-6 are unchanged, and the note adds no finding of its own. |
| 2026-12-15 | `v0.44.0` | Amendment: the WebKit adapter opens an inspector, resolves permission requests and runs document-start preloads (ADR-065). The three are noted under **The WebKit adapter**; R-1 to R-6 are unchanged, no sandbox, session or feature rule changed, and the note adds no finding of its own. |
| 2026-12-16 | `v1.1.7` | Amendment: the Chromium adapter routes permission requests and decisions through the core's privacy store (M6-01c, #30), as noted under **The WebKit adapter**. R-1 to R-6 are unchanged, no sandbox, session or feature rule changed, and the note adds no finding of its own. |
| 2026-12-16 | `v0.54.0` | R-2 closed: the socket reads `SO_PEERCRED` through `anansi-platform` and the handshake refuses a peer from another user before hello. R-3 closed: mode capabilities are a closed vocabulary, a prompt on first enable and a session grant that `describe-mode` prints. R-1 closed: the configuration language is a positive allow-list and its evaluation has a wall-clock bound. R-4's client half waits for M13; R-5 and R-6 are unchanged. |
