# ADR-049 — an editor client is a remote control, not a second browser

- Status: accepted (the first slice landed in v1.1.9; ADR-083 records the client wire's shape)
- Date: 2026-12-07
- Milestone: M13 (post-1.0; its first slice is v1.1.9's, and needs M8-03's frozen
  core contract and M4-03's index)
- Related: ADR-006 (the core owns the trees), ADR-010 (chrome state is a diff),
  ADR-018 (the REPL socket), ADR-025 (the core is replaceable behind the IPC),
  ADR-028 (separate budgets, no feature may cross them), ADR-047 (the window keeps
  one pending state)

## Context

People who live in Emacs want the browser they operate to be reachable from the
place they live, and the cheap version of that wish — "make the browser an Emacs
package" — is the wrong trade.

Emacs cannot host a real engine: `xwidgets` is a GTK-only, special-build,
offscreen WebKit widget with no CEF path and no stable integration into
redisplay, and Emacs's frame loop is cooperative, single-threaded and not
reentrant, so every rule this tree already enforces (nothing in the frame loop
waits on Lisp, ADR-028) would be broken by construction.

Rendering a page's pixels into an Emacs buffer has the same shape of problem
from the other side: the pixels would arrive one image update at a time on the
frame path, and the engine would be reduced to what a text editor can redraw.

What people actually want is smaller and better: from Emacs, open a URL in the
session they are using, see its buffers and tabs, run its commands, store a link
to the page they are reading, and search the history and bookmarks they already
have.  None of that needs a renderer.

All of it needs the core — which already owns buffers, tabs, modes, commands,
hooks, the trees and the prompt — to be readable and commandable from outside
the window.

The question this ADR answers is *which* outside, on *which* socket, with *what*
guarantees, because three plausible answers are wrong.

## Options

1. **Reuse the REPL socket (ADR-018) as the client protocol.**  It exists, it is
   already opt-in and mode 0600, and Scheme is the core's own language.

   But its contract is the opposite of a client's: a UI-touching call from the
   REPL marshals to the main loop and returns *unspecified*, so a client asking
   what the tab list is would get nothing; a client that evaluates Scheme is a
   configuration editor, not a client, and every protocol change would be an API
   change in Scheme; and one socket for one debugging tool does not become N
   clients with a state stream.

   The REPL stays a debugging tool.
2. **Let the client connect to the host's IPC socket.**  The host owns views,
   input, engines and the index; it does not own buffers, modes, history or the
   command registry.

   A client on that socket would see pixels and view handles and would still
   have to ask the core what they mean, so it would need the core's socket
   anyway, through a second hop that can disagree.
3. **Send the page to the editor** — `xwidgets`, or an engine texture imported
   into an Emacs image and redrawn per frame.

   Rejected in the context above: it needs a Chromium embedding that does not
   exist, it puts pixel updates on the frame path, and it makes the browser a
   guest in a program that cannot keep its budgets.
4. **A socket the core serves, publishing a projection of its own state and
   accepting commands by name** (chosen).

   The core already computes exactly what a client needs, because the chrome is
   declarative state with a revision (ADR-010, ADR-040) and the command registry
   is data with docstrings.

   The client reads both and runs commands through the path a keypress takes.

## Decision

- **The client socket belongs to the core.**  It is opt-in, lives in the runtime
  directory beside the host's socket, is mode `0600`, and its handshake carries
  a token the launcher minted, exactly as the host's does.

  It is a separate endpoint with a separate protocol version, so an old client
  and a new core disagree by name instead of misreading a field.  The REPL
  socket is unchanged and keeps its own rule (ADR-018): the client is not an
  evaluator.
- **The protocol is a projection, never an API.**

  `client.state` publishes what the chrome already renders — workspace, tabs
  with depth and lifecycle, buffers, the focused frame's windows, the mode line,
  the echo, the prompt — and `client.registry` publishes the live command
  registry with its docstrings and the keys the current scheme binds.

  `client.command` runs a name through the same `call-interactively` a keypress
  reaches.

  No method exists so that an editor can read a core internal, and no fact gets
  a method of its own: a fact an editor wants is a field in the snapshot, which
  is the same diff the window is fed.
- **The client pipe never waits.**  Each connected client has one pending
  snapshot that is replaced, never a queue — ADR-047's rule pointed at the other
  pipe.

  A client that stops reading loses intermediate states; a client that cannot
  accept a reliable message is disconnected.

  Nothing in the core's loop ever awaits a client, so a slow, wedged or hostile
  client is a stale client, never a slow browser.
- **The editor is a remote control.**  The page stays in anansi's window and its
  keys stay with the window that has focus, so there is never a second owner of
  the keyboard.

  The client gets no pixels and no page text.  It renders the browser's *state*
  — lists, trees, the mode line — which is precisely the part that is already
  data.
- **The core stays the only writer.**  The client reads the bookmark file and
  the visit tree and jumps to them; it writes no node, no file and no setting.

  A setting changes by running a command, not by editing a file behind the
  core's back, because a second writer is how an s-expression file and its index
  drift (ADR-006, ADR-035).
- **The editor owns its own UI.**  Completion in Emacs is `completing-read`,
  with Emacs's scoring, over the registry and over `client.search`; the core
  grows no ranker for the editor.

  The mode line and echo are mirrored into the session buffer's header line,
  because Emacs's own echo area belongs to Emacs.  No toolkit, no GLib loop and
  no second event loop is added to the core for a client.
- **v0 carries no interactive argument collection.**

  A command that needs arguments is refused by name (`needs-arguments`), exactly
  as the core's own `M-x` must refuse it today (M2-03), and for the same reason:
  the arguments must be collected where the person is typing, and that is a
  design of its own.

  The command event the host sends has the same limit (ADR-048).
- **A second, non-Emacs client is part of the milestone.** A shell example drives
  the same socket, so the protocol is proved to be a protocol and not the shape of
  one editor's data structures.

## Consequences

- From Emacs a person can open a URL into the live session, read its buffers and tab
  tree, run any command the core documents without a second copy of a docstring, and
  store a titled org link to the page — with the page keeping its keys, because the
  window that owns them still has focus.
- The cost is a projection the core must keep honest: a new piece of browser
  state that an editor should see becomes a published field of the snapshot, not
  a second reader of core internals.

  That is a real constraint on future core work and the intended one.
- The client's cadence becomes a budget (M13 in `docs/quality.md`), on the same
  footing as the window's: a state publication to ten clients must fit inside the
  chrome budget, and a client that stops reading must be provably free.
- This is the cheap test of the platform claim. A second app — a TUI, a phone or
  status-bar client — then costs a client, not a branch in the core, and the seam
  is proved by something that is not a browser.
- Three failures are named here rather than discovered later: a client that wants
  page text pulls the project back toward EWW, which is a non-goal (ADR-001); an
  editor edit of a bookmark file creates the second writer this tree exists to
  avoid; and a client that wants to host the engine is option 3 above, re-argued.
- Revisit for a new ADR — not a widening of this socket — if a client ever needs
  page text, argument collection, per-frame state, or more than one socket for
  itself.

  Until then the answer is the same sentence the manual will print: the Emacs
  client is a remote control for an anansi session, not a browser inside Emacs.
