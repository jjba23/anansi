# ADR-051 — the mode line is the core's

- Status: accepted
- Date: 2026-12-19
- Milestone: M1 (the chrome window, after ADR-043 and ADR-048) and M3-01 (modes)
- Related: ADR-043 (the window is a process), ADR-044 (page pixels in the
  window), ADR-046 (the state pipe never waits), ADR-048 (the live window routes
  the compiled keymap), ADR-050 (the window is resizable)

## Context

`chrome` has carried a mode line since M0-08, and the *browser* built it in the
host: `anansi-host`'s `Browser` turned the three facts its engine reports — the
view's URL, its title and its load state — into three spans, and the window drew
them.

ADR-043 recorded why, and recorded that it was temporary: *"The mode line's
authority is still the host's M0 shortcut.  The window shows what the host
composed from the engine's events; when the core sends chrome rows (M1/M3) the
same state crosses, and only its author changes."*

Three things made that shortcut cost more than it saved.

*The host cannot know what a mode line says.*  A mode line names the buffer and
the modes enabled on it (M3-01), and the engine mode the keyboard is in —
`insert` under the vi scheme, where a person needs to see that `i` put them in
it.

None of that reaches the host as a view report: `view.title-changed` says what
the *page* says, not what the *browser* is doing.

So the window's mode line showed a URL, a title and a load word, and a
mode-enabled buffer, a split pane, a tab switch or an insert-mode session were
all invisible in the one row a person looks at.

*The core already owns the facts and the vocabulary.*

`(anansi frame)` composes the same row for a windowless run, `(anansi buffer)`
holds the id, the title, the address, the load state and the modes, and
`(anansi face)` already defines a face per role (`mode-line`, `mode-line-mode`,
`mode-line-url`, `mode-line-title`, `mode-line-load`).

A host that composed its own row was a second writer of state invariant 4 says
the core owns, and the two could disagree: the host's row led with the load
state, the core's printed line led with the buffer.

*Invariant 11 wants data on the wire, not a composition.*  "Policy is compiled, not
interpreted per event."  Which facts a mode line carries, in which order, and how a
buffer is named are policy; drawing a span in the role's style is not.

## Options

1. **Leave the composition in the host and send the modes as a fourth view
   report.**

   Cheapest, and wrong: it grows the view's report with browser state, which is
   the one thing a view report must not carry (the view is the engine's, the
   modes are the core's), and it keeps the host deciding the row's order and
   names.
2. **Send the mode line as one string.**  Then the roles — the URL styled as a
   URL, the title as a title, an error as an error — are lost, and the window
   would have to parse text to style it.

   The chrome state has been a row of spans for exactly this reason (the chrome
   state).
3. **Send the mode line as a row of spans and make the core its only author.**  The
   wire carries what the chrome state already models, the window draws and decides
   nothing, and every fact a mode line can show is one the core holds.

## Decision

Option 3. A new core-to-host event, `chrome.mode-line`, carries `spans`: an
array of `{role, text}` objects in drawing order, with `role` one of `mode`,
`load`, `title`, `url` — the chrome's own vocabulary — and `text` verbatim,
empty allowed.

The event is coalescible and is sent once after the handshake (after
`keymap.changed` and `faces.changed`) and again only when a rendered span
differs from the last one sent.

`(anansi frame)` gains `frame-mode-line-spans`: the buffer's row — its name, one
span per mode enabled on it, the load state, the title and the address — and
`frame-mode-line`, the line a windowless run prints, is derived from it, so the
two cannot say different things.

`(anansi session)`'s `session-mode-line` puts the key mode in front when it is
not `normal` (that span is the session's, not the buffer's) and
`session-publish-mode-line!` sends the row when it changed.

The publication point is the core's event loop: `apply-event!` publishes after
every event it applies, because every change a mode line can show — a title, an
address, a load state, a focus change, a tab switch, a mode enabled or disabled
— is the effect of an event or of a command, and one publication point is what
keeps a new writer from having to remember to publish.

An event that changed nothing visible costs one comparison and no message.

The host stops composing. `Browser` stores the row the event carried and draws it;
`ModeLine::from_facts` remains only as what a window shows before a core has
connected — it opens before the socket is bound (ADR-043) — and the first
`chrome.mode-line` replaces it.

## Consequences

- **One writer.**  The row a person reads is the core's, and a mode's enable, a key
  mode's change or a buffer's rename shows up in the window without the host
  learning a new event for each.
- **The window shows the modes.**  A mode-enabled buffer and an insert-mode session
  are visible in the mode line, which is the first time the vi scheme's keyboard
  state could be seen in the window at all.
- **The printed line and the drawn one agree.**  `frame-mode-line` is the spans
  joined, plus the engine, so a windowless run and a window cannot disagree about a
  buffer.
- **A new event, and a new name to keep in step.**

  The schema, `anansi_ipc::EVENTS`, the codec's `EventName`, the host's event
  match and the reject-all arm in `serve` all name it; the schema-consistency
  tests fail if they do not.
- **The mode line is bounded.**  A row is at most sixteen spans, and the host
  refuses a longer one by name rather than drawing a chrome the core did not
  promise.
- **`chrome.rows`, the echo area, keeps its shape.**

  It is still one string per row; an echo with kinds of its own (an error drawn
  as an error in the window) is a separate change to a value whose rows are
  strings everywhere in the core today.
- **ADR-043's "M0 shortcut" bullet is now closed** rather than open.

## What this does not decide

The echo area's kinds on the wire, a mode line per pane after a split (the core
sends one row for the focused buffer today, which is what the window draws), a
mode-defined mode-line contribution (a mode may describe itself, but the row's
shape is fixed), and the resize conversation ADR-050 leaves open.

## Update (v1.1.33): reports are pages, not echo rows

`chrome.rows` keeps its shape, and stops being where the core's reports go.
`describe-face`, `list-faces`, `describe-bindings`, `describe-key`,
`describe-mode` and `describe-policy` used to leave ten to sixty rows in the
echo area, which the window clips at twenty and the next command replaces.  Each
one now opens an internal rows page (`rows-page-url`) in a buffer of its own --
`*Face*` (`anansi:face`), `*Faces*` (`anansi:faces`), `*Bindings*`
(`anansi:bindings`), `*Key*` (`anansi:key`), `*Mode*` (`anansi:mode`) and
`*Policy*` (`anansi:policy`) -- through `show-internal-page`, the shape *Jobs*,
*Bookmarks*, *Checks* and *REPL* already have.  `describe-key` no longer opens a
second result prompt: Return opens `*Key*` and the prompt closes.  The echo area
carries the one-line messages commands leave; a report is scrollable, selectable
buffer content and stays beside the page it was asked over.  `history-list`
opens the same kind of page at `anansi:history` (`*History*`), one row per visit,
newest first.
