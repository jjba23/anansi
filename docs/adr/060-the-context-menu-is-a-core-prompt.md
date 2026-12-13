# 060 -- The context menu is a core prompt driven by a host event

## Status

Accepted.

## Context

The host owns the engine and the window; the core owns the commands, the keymap
and the policy.  A browser context menu could be drawn by Chromium, by the
native toolkit, or by the core.  Chromium's menu would expose engine actions the
policy cannot name and would bypass the command registry; a native GTK menu
would be a second command surface, with its own labels and its own enablement
rules.  The project already has a prompt whose rows are commands, and a user can
reach every command through =M-x=.

A split shows more than one page.  A right click in a pane must act on that
pane, not on whichever pane the session happened to focus last.

## Decision

**The host reports the click; the core owns the menu.**  A secondary press is
consumed before the page sees it, and the host sends
=view.context-menu= with the view and the click point.  The secondary release
is consumed too, so Chromium's own menu never opens.  A primary click is left
alone.  The event is host-to-core, coalescible, and listed with the other
=view.*= reports.

**The prompt is the menu.**  The core runs =context-menu=, a prompt titled
"Context menu", with rows built from ordinary commands: Back, Forward, Reload,
Stop, Find in page, Bookmark this page, Open address, Reader mode, Small web,
Dark mode, Open in new tab, Close tab and =All commands…=.  A row appears only
when its command exists, so a session without a mode does not offer a row that
would refuse.  A new tab row needs the page's own address and is absent on an
=anansi:= page.  The same command is =M-x context-menu=, so the menu does not
need a mouse.

**The clicked view chooses the buffer.**  =context-menu-for-view= finds the
buffer that shows the view, calls the ordinary =switch-to-buffer= to activate
its tab and focus its pane, and then opens the prompt.  An unknown view falls
back to the focused page: the view may have closed between the click and the
event, and refusing a click because a tab closed is worse than showing the
menu for the page that remains.

## Alternatives considered

- **Let Chromium draw its menu.**  It is one call, but its items are engine
  actions outside the command registry: a user could not rebind them, a policy
  could not replace them, and the menu would offer actions the core forbids.
- **Draw a GTK menu in the host.**  It would feel native, but it would duplicate
  the command list, its labels and its enablement rules in Rust, and =M-x= would
  still need a second implementation.  A prompt has one source of truth.
- **A new protocol event carrying every row.**  It would let the host draw a
  native menu from core data, but it adds a second UI vocabulary before the
  first one is complete.  The event carries the view and point; the prompt is
  already the command surface.
- **Probe the page for a link or selection before sending the event.**  It is
  the right shape for link and image rows, but the engine's =evaluate= has no
  synchronous result.  That probe is a later task and does not block a
  page-level menu.

## Consequences

- The rows are commands.  A new command can join the menu by being registered,
  and =M-x= shows the same set.
- The menu is keyboard-driven: type to narrow it, use the arrows, and press
  Return.  A pointer click inside the open prompt is not a row selection yet;
  the prompt swallows pointer events as it already did for =M-x=.  Mouse
  selection needs prompt geometry in the host and is not part of this slice.
- The rows are page-level.  The event carries the click point, but the rows do
  not yet use it; a link, image or selection menu is a later slice.  No row
  claims to act on a link or a selection.
- The host never opens Chromium's menu, so a page cannot offer engine actions
  the policy did not choose.
- A right click in an inactive pane focuses that pane's buffer.  That is a
  visible focus change caused by the click, and it is what makes the menu's
  actions safe.
