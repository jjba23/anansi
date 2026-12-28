# ADR-083 — the editor client wire projects the session, and the Emacs client is its first caller

- Status: accepted
- Date: 2026-12-17
- Milestone: M13 (#22, the first slice in v1.1.9; builds on ADR-049)
- Related: ADR-049 (the editor client is a remote control), ADR-047 (the window
  keeps one pending state), ADR-045 (page input crosses the window), ADR-079 (the
  socket names its peer, a capability is granted, the config is bounded), ADR-018
  (the REPL socket)

## Context

ADR-049 decided *what* an editor client is: a remote control that reads the
browser's own state and runs the browser's own commands, never a second renderer
and never a second owner of the keyboard.

It left the endpoint's shape to the tasks that would build it: an opt-in socket
the core serves, its own protocol version, a token-checked handshake, one
pending snapshot per client, no waiting on a client in the loop, and four
methods that are a projection and not an API.

M13's first slice (#22) built that endpoint and one caller -- the Emacs client
-- so the kernel's decisions are recorded here, and ADR-049 moves from proposed
to accepted.

The questions this record answers are the ones a reader of the wire would
otherwise have to rediscover: where the socket and token live, what the two
directions of the projection look like, which failures are named, and what the
first slice deliberately does not do.

## Decision

- **A second opt-in socket, owned by the core.**

  The core listens on `client.sock` beside the host's socket in the runtime
  directory the launcher created 0700, mode 0600, and only when the
  configuration's `client` row or `ANANSI_CLIENT` asks.

  The launcher mints the token (a separate 32-byte value from the host
  socket's), sets `ANANSI_CLIENT_SOCKET` and `ANANSI_CLIENT_TOKEN` for the core,
  and the core publishes the token mode 0600 as `client.token` beside its socket
  so a same-user editor process can read it.

  The runtime directory's 0700 mode and the file's 0600 mode are the first gate;
  the token is the second.
- **Its own protocol version.**  The client wire carries `protocol: 1`, separate
  from the host/core socket's version.

  `client.hello` (protocol, name, version, token) is answered by
  `client.hello-ack` (protocol, name, version); a wrong token or a protocol this
  core does not speak is refused by closing the connection with no answer,
  exactly as the host socket refuses a hello.

  The two wires can move independently and an old client meets a clear refusal
  instead of misread fields.
- **Four methods, and they are a projection.**

  `client.state` answers the chrome state -- workspace and its tabs with depth
  and lifecycle, the buffers, the focused frame's windows and rectangles, the
  mode line spans, the echo rows and the open prompt.

  `client.registry` answers every interactive command with its summary,
  docstring, argument names and interactive kinds, plus the current keymap's
  bindings and prefixes.

  `client.search` ranks the visit tree, the bookmarks and the buffers with the
  prompt's same orderless matcher (title 300, detail 200, annotation 100) and
  answers rows with an id, source, title, detail, annotation and URL.

  `client.command` runs a command name through the same `call-interactively` a
  keypress reaches.  No method reads a core internal, and a new fact an editor
  wants is a field of a projection rather than a fifth method.
- **Named refusals instead of silence.**  A request that is not a JSON object,
  or that lacks an integer id or a method, is answered with a `malformed` error
  and the connection is closed; a line past the 1 MiB bound is refused the same
  way.

  A method the wire does not know is `unknown-method`; a name the registry does
  not hold is `unknown-command`; a command with no interactive spec is
  `command-error`; a command that asks for arguments and was given none is
  `needs-arguments`, and its own refusal is `command-error` with the sentence
  the core produced.
- **Two coalescible projections, one pending slot each.**  After a change the
  core offers `client.state` and `client.registry` as push events.

  Each client has one pending slot per projection; a newer snapshot replaces an
  unwritten older one, and the writer thread pays for a slow read.

  The loop's drain only reads its request queue and writes into those fixed
  slots, so it never waits on a socket, and a client that never reads is a stale
  client rather than a slow browser (ADR-047's rule pointed at the other pipe).

  Answers to requests are reliable and are not coalesced.
- **The loop owns the session; threads own the sockets.**

  Every accepted client gets a reader thread (handshake, requests) and a writer
  thread (coalesced snapshots); every request is queued for the event loop that
  owns the session and answered there.

  The loop's maintenance interval drops to one millisecond while a client is
  attached, the same price the REPL pays.

  A connection is marked ready only after `hello-ack` has been written, so a
  state snapshot can never arrive ahead of the handshake answer.
- **The Emacs client is one caller, and `maak emacs` proves the wire without a
  core.**

  `editors/emacs/anansi-client.el` is the transport (socket and token discovery,
  the handshake, ids, reconnect, the two projections and the state's text);
  `editors/emacs/anansi.el` adds the commands -- the session buffer,
  `completing-read` over the registry, `anansi-open`, tab cycling, the tab tree
  as an Org outline, an Org link to the focused page, and `client.search`
  through `anansi-search`.

  The ERT suite runs against an in-Emacs protocol double that speaks the
  handshake, the four methods, the refusals and the coalesced event, so the
  client needs no Guile core, no browser and no display; `maak emacs`
  byte-compiles the package into a temporary directory with warnings as errors,
  runs the suite, and prints a named skip when `emacs` is absent from PATH.
- **A named security gap, not an implied one.**

  The client endpoint does not read `SO_PEERCRED`: Guile's socket layer here has
  no portable peer-credential call, so the 0600 socket, the 0700 runtime
  directory and the 0600 token file are the gates.

  A same-user process can read the token; that is the trust boundary ADR-049
  named.  A fuzz corpus for the client wire is still open.

## Options rejected

- **Reusing the host/core socket.**  The host owns views, pixels and engines;
  the core owns buffers, tabs, modes, commands and the trees.

  A client on the host's socket would have to ask the core what the handles mean
  through a second hop that can disagree, and the host's handshake serves
  exactly one core.
- **Pushing the host's raw chrome events and letting the editor reconstruct the
  state.**  That makes every editor a second implementation of the chrome's diff
  and moves the policy of "what an editor sees" out of the core.

  One `client.state` projection per change keeps the editor a reader, not a
  parser.
- **Queueing snapshots per client.**  A bounded queue is still a queue: a client
  that stalls would eventually back-pressure or drop out of order.

  One replaceable slot per projection is bounded by construction and states the
  loss (intermediate states) instead of hiding it.
- **Collecting command arguments in the core.**  ADR-049 already refused a
  second prompt for the editor; v0's `client.command` takes arguments when the
  caller has them and otherwise refuses with `needs-arguments`.

  The Emacs client reads them where the person is typing.
- **A separate Rust client binary instead of an in-Emacs double.**

  The ERT suite's double keeps the client's tests honest and dependency-free; a
  second, non-Emacs client remains a named follow-up for M13 rather than a
  prerequisite for the endpoint.

## Consequences

- A user who wants the editor client sets `(anansi! 'client 'on)` (or
  `ANANSI_CLIENT=on`), loads `editors/emacs/anansi-client.el` and `anansi.el`, and
  runs `M-x anansi-session`; the page stays in anansi's window and keeps its keys.
- The core's event loop learns one more maintenance tick (only while a client is
  attached) and one more projection to keep honest: a fact an editor should see is
  a field of `client.state` or `client.registry`.
- `maak ci` gains a step that needs no core, no browser and no display, and skips
  by name without `emacs`.
- The client endpoint's socket, token file and handshake are named in the manual,
  security, glossary and this record, so a second client in another language can
  be written against the wire rather than against the Emacs Lisp.

## What this does not decide

- A second, non-Emacs client that drives the same socket, and a fuzz corpus for the
  wire (R-4 in `docs/security.md`).
- Activating a specific tab or buffer by id: the first slice's `client.command`
  reaches the commands the registry already has (`tab-next`, `tab-previous`,
  `open-url`), and a precise activation command is the next slice's.
- Interactive argument collection (a core prompt for a command's arguments) -- the
  same deferral ADR-049 already recorded.
- `SO_PEERCRED` (or its per-OS equivalent) on the client socket; the mode and the
  token are the gates today.
- A budget row for the client round trip; the one-millisecond tick is the same
  price the REPL pays, and a measured ceiling waits for M13's own budget task.
