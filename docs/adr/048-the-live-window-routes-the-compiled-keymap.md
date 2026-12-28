# ADR-048 — the live window routes the compiled keymap

- Status: accepted
- Date: 2026-12-06
- Milestone: M1 (M1-03's compiled keymap reaches M1-04's reload)
- Related: ADR-027 (Scheme compiles policy), ADR-045 (page input crosses the
  window), ADR-046 (the state pipe never waits)

## Context

M1-03 gave the core a compiled keymap and the host a router for it, but the live
window was still an M0 chrome: its GTK event controller fed a private
`ChordRecogniser` that knew one sequence, `C-x C-c`.

Every other chord -- including `g` and `F5`, the keys M1-04 advertises for
`reload` -- went to the page.  The compiled snapshot reached the host but no
live key ever consulted it, so the manual had to say the commands were reachable
from the core by name rather than from the keyboard.

The three layers have different jobs, and the missing piece was the path between
the last two.  The core owns keymaps: schemes, modes, the user's overrides.  The
host owns the page: it is where a key either becomes a page event or a command.

The window owns neither; it is a process because GTK and CEF each need their own
main thread (ADR-043), not because it should know what `C-x` means.

## Options

1. **Keep the window's recogniser and extend it with every binding.**  The
   window would need a copy of the compiled map, and a second copy would drift
   from the core's.

   A user override could not reach it without a reload of the window, and two
   processes would disagree about what `g` means.
2. **Send every key press to the core and let Scheme route it.**

   That is the Emacs model, but it puts typing, scrolling and held keys on the
   Lisp path the budgets forbid (ADR-028), and the core would need a round trip
   before a page could receive a character.
3. **Route in the host against the core's compiled snapshot.**  The core pushes
   data, the host applies it, and only a chord the snapshot claims crosses back
   into Lisp (chosen).

   The window stays a translator with no grammar.

## Decision

- **The core pushes `keymap.changed` before its first request.**  The event
  carries the six fields the router already consumes: `mode`, `bindings`,
  `prefixes`, `passthrough`, `leader` and `which-key`.

  It is coalescible: only the newest snapshot matters, and a host that missed
  one still routes the current map.
- **The live host keeps the last snapshot and routes every page-area key through
  `anansi_input::Router`.**  Focus is `Engine` and the mode is the snapshot's
  normal mode.

  The window no longer feeds a recogniser; it sends the press, any committed
  text, and the release exactly as it does for the page.
- **A bound chord becomes a reliable `command` event.**  The event has the
  command name and the typed sequence.

  It is not coalescible: dropping one would drop a command the user asked for.
  The host consumes the press, its text and its release for that chord, so the
  page never sees the key that reloaded it.

  A prefix alone is held; the next key either completes a binding, cancels, or
  falls through as an unbound key.
- **The core runs the command through `call-interactively`.**

  That is the same path `M-x` takes: a no-argument command such as `reload`,
  `quit` or a split runs at once; a command with an interactive spec asks the
  core's prompt capability for its arguments when one is supplied, and otherwise
  refuses by name.

  The native core does not supply one yet, so `M-x` marks those commands and a
  key path reports the same refusal.  A `command-error` is caught and reported;
  a bad command does not end the session.

  The event carries no arguments because the host does not know them and must
  not invent them.
- **With a page, `C-x C-c` is the core's `quit`.**  The window's private
  recogniser is gone with its tests, so every prefix the snapshot lists --
  splits, `other-window`, `C-x C-c` -- is reachable live.

  The WM close button still ends the window without the core, as it always did.
- **An empty window keeps one local fallback.**  With no pane there is no view a
  key can be addressed to, so the compiled path cannot carry `C-x C-c`; the
  window recognises that one sequence and closes itself, exactly as M0 did.

  The fallback disappears as soon as a pane has focus, and it is not a second
  grammar for a page.
- **The emacs scheme binds both `g` and `F5` to `reload`.**  The live window has
  one snapshot and no settings file yet, so the scheme advertises both keys the
  milestone names.

  When key-scheme selection lands the snapshot will be whichever scheme is
  chosen, and the table will say one key per row again.
- **`C-x C-f` was compiled but not usable live until M2.**  At the time of this
  decision `open-url` had an interactive spec that asked for a URL and the core
  had no prompt, so the command was caught and reported instead of opening a
  page.

  The routing was correct; only the prompt was missing.  M2-03 delivered the
  prompt and the host route into it, and the scheme now binds `open`.

## Consequences

- Pressing `g` or `F5` in the window reloads the focused pane through the real
  engine command, and the reload events reach the buffer exactly as before.

  The empty-window `C-x C-c` fallback keeps a session with no page closable,
  while a window with a page sends every key through the compiled path.

  The host test drives a real compiled snapshot through the same
  `Browser::input` the window's frame ticker calls; the IPC test carries its
  command over a real socket while the server waits; and the core test starts a
  real core, sockets it to a host that sends `command`, and asserts both the
  reload request and the clean exit.

  The GTK window process itself is exercised by the existing windowed test; a
  synthetic key through its toolkit is not part of the gate.
- A key the snapshot does not bind is still the page's, with its text and release;
  typing never waits for the core. A bound key's release is swallowed too, so a
  page cannot see a half-press of a chord that never reached it.
- One snapshot is one mode.  A future insert mode, per-view map or scheme
  switcher pushes a different snapshot; the router already carries the mode and
  the `keymap.changed` event already replaces the old map.

  No new wire shape is needed for that step.
- The command event has no arguments. A command whose arguments the host cannot
  know is refused by name until the core can ask for them; a future host-side
  prompt would add a request,
  not widen this event into a bag of untyped fields.
