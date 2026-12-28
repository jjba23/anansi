# ADR-079 — The socket names its peer, a mode's capability is granted, and the config language is an allow-list with a clock

- Status: accepted
- Date: 2026-12-16
- Milestone: M7 (#42, M7-06's in-tree findings: R-1, R-2, R-3)
- Related: ADR-041 (the socket's mode and token), ADR-045, `docs/security.md`

## Context

M7-05's threat model (`docs/security.md`) recorded six findings and no P0.  #42
was opened to close the ones that are hardening rather than design: R-1 (the
config sandbox is a deny-list in front of the whole interpreter and bounds
nothing), R-2 (the socket's peer credentials are not checked), R-3 (a mode's
declared capabilities are a report and not a gate) and R-4 (the fuzzer's scope
and the editor client's wire, which is M13's).

Each of the three in-tree findings is a change to a contract the core already
had, so the decision for each is written down here rather than in the diff.

## Decision

### R-2 — the accepted socket carries the peer's credentials, and the handshake refuses a foreign peer

- `anansi_platform::local` gains `PeerCredentials { uid, gid, pid }`: three
  numbers and no OS type, so no OS conditional moves above the platform crate
  (invariant 12).  `BoxedStream` becomes a struct that carries what the accept
  learned about the peer beside the stream, and `LocalListener::owner()` reports
  the uid and gid of the socket the listener bound, so the check needs no
  `getuid` above the platform either.
- `platform-linux` reads `SO_PEERCRED` from every accepted socket through
  tokio's `peer_cred()` -- **no `unsafe` and no libc dependency**, which is the
  obstacle the old refusal sentence named -- and records the bound file's uid
  and gid as the owner.

  The `peer-credentials` service row is now the one row the Linux inventory
  reports available; the macOS and Windows stubs keep their named refusals.
- `anansi-ipc`'s `Connection` carries the credentials, `Listener::owner()`
  exposes the endpoint's, and `accept_with_engine` compares the two **before**
  it reads a hello: a peer running as another user is refused with
  `HandshakeError::ForeignPeer { uid, expected }`, naming both uids.

  A tier whose socket reports no credentials answers `None` on both sides and
  the check is skipped -- the mode (0600), the directory (0700) and the token
  remain the two gates there.

What it does not claim: a process already running as the same user can still read
the token from the runtime directory.  This closes the same-user confusion between
two sessions' sockets, not a same-user attacker.

### R-3 — a mode's capabilities are a closed vocabulary, a prompt on first enable and a session grant

- *The vocabulary.*

  `mode-capability-vocabulary` is the five of `docs/quality.md` the security and
  privacy chapter -- `network`, `filesystem`, `clipboard`, `page-write`,
  `process` -- and `make-mode` refuses a declaration outside it, naming the
  five.

  A word nobody can grant is refused where the mode is defined rather than
  becoming a capability that is silently never asked about.
- *The prompt.*  `enable-mode` checks the mode's declared capabilities against
  the session's grants.

  When one is not granted it opens a prompt -- "The mode <name> asks for
  <capabilities>", with `Allow` and `Deny` and nothing else -- and answers `#f`
  rather than enabling the mode.

  `Allow` records the grant for the session and calls `enable-mode` again (which
  now enables it); `Deny` leaves the mode off and says so in the echo area.

  The configuration's own `modes` row passes `#:grant #t`, because the file *is*
  the person's instruction, and records the grant without asking.
- *The grant.*  The session holds an alist of mode name to granted capabilities
  (`session-mode-grants`, `session-mode-granted?`, `grant-mode-capabilities!`).

  It is the session's memory and never written to disk: a grant answers a
  question this session asked, and a reload of the configuration does not
  inherit one.  A capability outside the vocabulary is refused by name.
- *The report.*  `describe-mode` prints what a mode declared and, once something
  is granted, `Granted capabilities: ...` beside it
  (`describe-modes` takes `#:grants`, the session passes its table).
- What it is not: a mode is arbitrary Scheme in the core's own process, and the
  core cannot take away what the language gives it.

  The grant is a record of consent -- asked for, remembered, shown -- and not an
  OS sandbox; module-level enforcement (a module that only exposes declared
  capabilities) is a later decision, not this one.

### R-1 — the configuration language is a positive allow-list, and its evaluation has a wall-clock bound

- *Allow-list.*  `config-user-module` no longer does `module-use!` on the whole
  of `(guile)`.

  It imports only the names `%language-names` lists, one binding at a time
  (`variable-ref` + `module-define!`, so syntax travels as well as procedures),
  from `(guile)`, `(srfi srfi-1)`, `(srfi srfi-13)`, `(ice-9 format)` and
  `(ice-9 receive)`: the syntax a settings file needs and the pure procedures
  the manual's examples use, with `getenv` as the one reader of the outside
  world the language keeps.

  A name outside the list is an unbound variable, which the loader reports as a
  `failed-form` finding naming the name; a future Guile export is outside the
  list by construction.

  The refusing procedures stay installed beside it, so `system`, `eval`, `load`,
  `open-file`, `use-modules`, `dynamic-link` and the rest still get the sentence
  that says why.
- *Time bound.*

  `load-config-file` runs the evaluation under `SIGALRM` -- a real alarm,
  because the language has no step counter and Guile's interpreter offers no
  hook to count one -- for `#:evaluation-seconds` (5 by default), and a load
  that runs longer is refused with a `timeout` finding that is fatal like a
  refused form, so a loop cannot hang `--check-config` or a reload.

  The handler is restored afterwards, so a later load in the same process is
  bounded only by its own clock.
- What did not change: reflection into `(anansi config)`'s own definitions is
  still reachable (that is how a nested load starts), an include is still confined
  to the configuration root and its depth, and a refused or failed form still
  drops every setting the file made.

## Evidence

- `cargo test` for `anansi-platform`, `anansi-platform-linux` and `anansi-ipc`:
  the accepted socket's credentials and the listener's owner
  (`an_accepted_stream_carries_the_peers_credentials_and_the_listener_its_owner`),
  the handshake's credentials (`an_accepted_connection_carries_the_credentials_the_kernel_reported`),
  and the foreign-peer refusal before the hello
  (`a_peer_that_is_not_the_endpoints_user_is_refused_before_it_can_say_hello`).
- Veritas 724 tests and 3,327 assertions over 45 files: the two new session
  tests for the prompt, grant and denial; the mode-vocabulary test; and the two
  config tests for the allow-list and the bound.
- `maak ci` green on this machine's toolchain (the numbers are in the release
  notes).

## Consequences

- `docs/security.md`'s R-1, R-2 and R-3 are closed with their tests named and
  their limits written down; the review log has a `v0.54.0` row.
- The `peer-credentials` service row is the first row of the platform inventory
  Linux answers; `--doctor` prints it available.
- R-4's client half waits for M13 (the editor client's endpoint), as #42 said.
- A configuration file that used a Guile procedure outside `%language-names` now
  fails with a finding naming it; the shipped config, the emitted default and the
  manual's examples all load.

## What this does not decide

Module-level capability enforcement (R-3's other half); a step counter for the
config language (the bound is wall-clock); the client wire's checks (M13); and
nothing about M9's native widget (#36).
