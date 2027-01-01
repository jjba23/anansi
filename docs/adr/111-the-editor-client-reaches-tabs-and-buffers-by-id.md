# ADR-111 — the editor client reaches tabs and buffers by id, and mirrors the mode line

- Status: accepted
- Date: 2027-01-01
- Milestone: M13 (#22, the second Emacs-client slice; after ADR-049 and ADR-083)
- Related: ADR-049 (the editor client is a remote control), ADR-083 (the client
  wire projects the session), ADR-047 (the window keeps one pending state)

## Context

ADR-049 and ADR-083 made the Emacs client a remote control over a projection of
the session: it reads `client.state` and `client.registry`, runs commands through
`client.command`, and searches through `client.search`.

The first slice deliberately stopped at the commands the registry already had
(`tab-next`, `tab-previous`, `open-url`, `tab-switch` and `switch-buffer` with
their core prompts), and left precise activation by id as the next slice.  A
client holding a snapshot knows every tab's and buffer's id, so making it ask a
person to choose again in the browser's prompt is a second question where the
answer is already in hand.

The transport had also grown only as far as the first happy path: JSON false
decoded to `:json-false` (non-nil in Elisp) and was treated as true, one pending
request slot could be overwritten by a hook that asked its own question while a
reply was being read, a missing socket surfaced as a raw process error, and the
client reported a version copied from an older release.  The user-facing layer
left the mode line and echo in plain text rather than the header line ADR-049
described, had no completion annotations, no command describer and no way to
plug Emacs's `browse-url` into the live session.

## Options

1. **Add a `client.activate` method that takes a tab or buffer id.**

   Rejected: the protocol is a projection, and every method exists so that a
   client can read the projection or run a command by name (ADR-083).  Activation
   is a command the core can offer to every caller -- a key, `M-x`, the client --
   and `client.command` already carries arguments.

2. **Match tabs by title or URL in the Emacs client and keep existing commands.**

   Rejected: titles repeat, URLs change with a navigation, and matching would
   make the editor a second owner of the tree's identity while the state already
   carries the id the workspace minted.

3. **Two core commands, a new `id` interactive kind, and a hardened Emacs
   transport and UI.**

   Chosen.  `tab-activate` and `buffer-activate` take the id the snapshot
   already carries; `client.command` runs them with the existing argument
   vector; the Emacs layer gains the session-buffer presentation and Emacs
   integration the first slice named.

## Decision

**The registry gains two precise activation commands.**  `tab-activate` takes a
tab's whole number or its decimal text, reveals a hidden branch, resumes an
unloaded tab and refuses an id the workspace does not hold by name.
`buffer-activate` takes a buffer id as `b1` or `1`, focuses the buffer and
activates the tab that shows it, and refuses an unknown id by name.  Both are in
`(anansi api)`, in `docs/api.md`, reachable from `M-x`, and use the new
interactive argument kind `id`: a non-empty string or a positive whole number.
`tab-switch` and `switch-buffer` keep their prompts; the new commands are the
by-id halves for a caller that already knows.

**The Emacs transport treats the wire honestly.**  JSON false is read through
`anansi-client-true-p`, so a pinned tab is not marked pinned and a closed prompt
is not rendered.  Requests are tracked by id in a table rather than one slot, so
a state hook that runs a command while a reply is being read cannot lose the
outer answer.  A missing socket, a failed send and a `hello-ack` with another
protocol become `anansi-client-error` sentences, the handshake checks the
protocol the answer names, the client reports the current release and carries
package metadata, and new accessors read tabs, buffers, windows, the server name
and version and the command names from the projections.

**The Emacs UI mirrors the chrome and integrates with Emacs.**  The session
buffer's header line mirrors the browser's mode line spans, echo and open prompt;
its tab and buffer rows are propertized and activate on `RET` or `mouse-1`.
`anansi-switch-tab` and `anansi-switch-buffer` complete over the snapshot and
run `tab-activate`/`buffer-activate`; `anansi-run-command` annotates the live
registry with keys and summaries and passes number arguments as numbers;
`anansi-describe-command` shows one command's signature, keys, docstring and
interactive kinds; `anansi-browse-url` makes the client a `browse-url` backend;
search opens a buffer row with `buffer-activate` and any other row with
`open-url`; interactive command refusals are reported as messages while
programmatic callers still receive the named condition.

## Consequences

From Emacs a person can click or press `RET` on a tab or buffer row, switch by
id without a second prompt, see the mode line where Emacs shows it, read a live
command's documentation and send Emacs's own web searches and links to the
browser.  A second client can do the same through `client.command` with
`tab-activate` and `buffer-activate`; no method was added to the wire.

What M13 still names is the same rest: a non-Emacs client double, core-side
interactive argument collection, and the client-wire fuzz corpus.  The release
also checks the Emacs client's version as a copy of the checkout's.
