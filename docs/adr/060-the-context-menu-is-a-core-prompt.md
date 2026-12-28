# ADR-060 — The context menu is a core prompt driven by a host event

- Status: accepted
- Date: 2026-12-13
- Milestone: M6-05 (the context menu)

## Context

The host owns the engine and the window; the core owns the commands, the keymap
and the policy.  A browser context menu could be drawn by Chromium, by the
native toolkit, or by the core.

Chromium's menu would expose engine actions the policy cannot name and would
bypass the command registry; a native GTK menu would be a second command
surface, with its own labels and its own enablement rules.

The project already has a prompt whose rows are commands, and a user can reach
every command through =M-x=.

A split shows more than one page.  A right click in a pane must act on that
pane, not on whichever pane the session happened to focus last.

## Decision

**The host reports the click; the core owns the menu.**  A secondary press is
consumed before the page sees it, and the host sends =view.context-menu= with
the view and the click point.  The secondary release is consumed too, so
Chromium's own menu never opens.

A primary click is left alone.  The event is host-to-core, coalescible, and
listed with the other =view.*= reports.

**The prompt is the menu.**  The core runs =context-menu=, a prompt titled
"Context menu", with rows built from ordinary commands: Back, Forward, Reload,
Stop, Find in page, Bookmark this page, Open address, Reader mode, Small web,
Dark mode, Open in new tab, Close tab and =All commands…=.

A row appears only when its command exists, so a session without a mode does not
offer a row that would refuse.  A new tab row needs the page's own address and
is absent on an =anansi:= page.  The same command is =M-x context-menu=, so the
menu does not need a mouse.

**The clicked view chooses the buffer.**  =context-menu-for-view= finds the
buffer that shows the view, calls the ordinary =switch-to-buffer= to activate
its tab and focus its pane, and then opens the prompt.

An unknown view falls back to the focused page: the view may have closed between
the click and the event, and refusing a click because a tab closed is worse than
showing the menu for the page that remains.

## Alternatives considered

- **Let Chromium draw its menu.**  It is one call, but its items are engine
  actions outside the command registry: a user could not rebind them, a policy
  could not replace them, and the menu would offer actions the core forbids.
- **Draw a GTK menu in the host.**  It would feel native, but it would duplicate
  the command list, its labels and its enablement rules in Rust, and =M-x= would
  still need a second implementation.

  A prompt has one source of truth.
- **A new protocol event carrying every row.**  It would let the host draw a
  native menu from core data, but it adds a second UI vocabulary before the
  first one is complete.

  The event carries the view and point; the prompt is already the command
  surface.
- **Probe the page for a link or selection before sending the event.**  The
  first slice deferred this because =evaluate= looked asynchronous.

  The amendment below shows that it answers before it returns, so the probe is
  now the source of the link and selection rows and still sends one closed
  event.

## Consequences

- The rows are commands.  A new command can join the menu by being registered,
  and =M-x= shows the same set.
- At first the menu was keyboard-driven: type to narrow it, use the arrows, and
  press Return.  The amendment below makes the rows clickable and makes a click
  outside them close the menu; the keyboard path stays.
- The event carries the click point, the link under it and the page's selected
text; the core owns which rows those become, so a policy can still decide what a
right click offers (the amendment below).
- The host never opens Chromium's menu, so a page cannot offer engine actions
  the policy did not choose.
- A right click in an inactive pane focuses that pane's buffer.  That is a
  visible focus change caused by the click, and it is what makes the menu's
  actions safe.

## Amendment: a pointer click chooses a row

The first slice left the prompt keyboard-driven.  That was a limitation, not a
decision: a person who opened a menu with the mouse could not run a row with it.

The window's row labels now hit-test themselves and write one
`prompt "<row id>"` line, because GTK already knows where the row is and no
prompt geometry needs to cross the process boundary.

The host reads one `WindowInput::PromptRow(id)` in the same ordered stream as
page input, checks that the prompt it last stated still offers that id, and
sends `prompt.input` with kind `row`.  The core selects that row and runs
exactly its action, ignoring marks, then closes the prompt.

An id, not an index, is what survives a refresh that moves a row.  The
keyboard's Return still runs marked rows; a click names one row.

A pointer press in the page area while a prompt is open sends `ESC` and both
halves are swallowed; a press on the page background outside every pane reports
an outside choice, so a centred frame's margins work too.

The chrome's title, input, preview, tab strip, mode line and echo area report a
click outside as well.  Clicks on unlabelled space between those widgets are not
a target; the menu's rows and the areas a person actually clicks are.  The rows
themselves are clickable, which is the interaction this amendment adds.

## Amendment: the click point chooses target rows

The page-level menu left the event's point unused.  A person who right-clicks a
link expects to open it, and a person who right-clicks selected text expects to
search it; a menu that ignores both is correct but not useful.

On the secondary press the host asks the page one question at the click point:
`document.elementFromPoint` finds the nearest `a[href]`, `window.getSelection`
answers the page's selected text (a selection is page-wide, so it need not lie
under the point), and the script returns both as one JSON string.

The engine's `evaluate` blocks until the page answers, so the answer is
available before the event is sent; this one call is bounded to half a second,
because the menu is on the input path.

A page with no frame, a busy main thread, an engine that cannot evaluate, or an
answer that is not JSON is no target, and the ordinary menu still opens.  The
host bounds and trims both strings.  It sends `view.context-menu` with the
optional `link` and `selection` fields beside the view and point.

The core turns the target into rows before the page-level ones:
`Open link in new tab` runs the existing `tab-new` command with the link, and
`Search selected text` runs `open-url` with `search-url` of the selection, so a
selection that looks like an address is still searched.

`M-x context-menu` has no point, so it has no target rows.  The rows capture the
target they were built for, so a prompt refresh cannot make a link row act on a
later selection.

The real Chromium check loads a page whose link and paragraph sit at known
points, selects the paragraph, runs the same probe, and requires the link
address and the selected words.

Host tests require the event to carry both fields and the probe to keep the
page's input out of the engine's record; Scheme tests run the two rows and
assert the new tab and the search URL.

## Amendment: the menu presentation is configurable (ADR-085)

The prompt stays the one menu, but its presentation now follows the
`context-menu` setting.  `traditional` (the default) presents a right click as a
pointer-anchored menu whose selection follows the mouse; `emacs` keeps the
ordinary Vertico-style bottom prompt where typing narrows the rows.

`M-x context-menu` is always the ordinary prompt.  The host and window rules,
the optional prompt `style` and frame `anchor`, and the `prompt.input` `hover`
kind are in ADR-085.
