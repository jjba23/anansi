# ADR-085 — the context menu is a pointer menu by default, or the Emacs + Vertico prompt

- Status: accepted
- Date: 2026-12-17
- Milestone: M6-05 (the context menu; follows ADR-060)
- Related: ADR-060 (the context menu is a core prompt driven by a host event)

## Context

ADR-060 made the context menu a core prompt.  The first prompt was the ordinary
Emacs + Vertico bottom area: typing narrows the rows, the arrows choose and
Return runs the selected row.  That is natural for `M-x`, but a right click in a
web browser is a mouse gesture.

A person who right-clicks expects the menu at the pointer, expects the row under
the pointer to highlight as the mouse moves, and expects a click to run that
row.  The bottom prompt is still the right shape for a keyboard user and for
someone who wants to filter the rows by typing.

The two behaviors use the same rows, commands, labels, target rows and policy;
only their presentation and pointer handling differ.  Making the choice a
session setting lets one browser offer either habit without a second command
registry or a second menu implementation.

## Decision

**A closed setting chooses the right click's presentation.**  The configuration
adds one row, =context-menu=, with the choices =traditional= and =emacs= and the
default =traditional=.  A file that leaves the row out gets the pointer menu.

The row is read when a right click arrives, so a reload changes the next right
click without restarting the session.

**The core carries the presentation; the host draws it.**  A prompt snapshot may
have a presentation, =prompt= (the ordinary area) or =menu=, and a menu carries
a frame anchor ={x, y}=.

The core's =context-menu-for-view= uses the setting: =traditional= converts the
click in the view's rectangle to a frame point and opens the prompt with =menu=
and that anchor; =emacs= opens the ordinary prompt with no anchor.  =M-x
context-menu= has no point and is always the ordinary bottom prompt, whatever
the setting.

**A menu is placed at the anchor and follows the pointer.**  The protocol schema
requires an anchor when a prompt's style is =menu= and allows one only then; the
host refuses a menu prompt without an anchor and an ordinary prompt with one.

In the window, the prompt overlay is positioned at the frame anchor instead of
the bottom prompt area, clamped inside the page area at the right and bottom
edges.

The window clears the menu's old placement margins before it measures the menu,
so a hover republish measures the menu rather than the menu plus its old offsets
and the popup stays at the pointer.

Mouse motion over a row writes =prompt.hover <row id>= to the host only while a
menu is open; the host sends =prompt.input= with kind =hover= only when its open
prompt is a menu and names that row.  The core selects that row and publishes a
fresh snapshot.  A click still names a row by id and runs it.

The keyboard path stays for a menu: the arrows choose, Return runs the selected
row and ESC closes it; typed text and Backspace do not narrow a menu, because
the pointer owns its selection.  The =context-menu= face class styles the menu's
surface and rows.

**The Emacs style keeps ADR-060's prompt.**  With =emacs=, typing still narrows
the rows, hover input is ignored, and the prompt remains at the bottom of the
chrome like other prompts.

## Alternatives considered

- **Always show the pointer menu.**  It is the traditional browser habit, but it
  removes the Emacs + Vertico workflow from a right click: a keyboard user who
  right-clicks can no longer type to filter.

  The user asked for both.
- **Draw a native menu in the host.**  A GTK menu would duplicate the rows,
  their labels and their enablement in Rust, and would be a second command
  surface beside the core prompt.

  ADR-060 rejected that for the first menu and the reason did not change.
- **Reuse the bottom prompt and move only its CSS.**  The rows, hover routing and
  selected-row semantics are different input behavior, not a stylesheet; a host
  popup needs an anchor, a different input mode and a hover wire.
- **A separate host event or command for a traditional menu.**  The rows are the
  same core prompt rows, so one prompt event with a presentation keeps one source
  of truth and one policy.

## Consequences

- A right click opens a menu at the pointer by default and its selection follows
  the mouse; a click runs the row.  The Emacs + Vertico bottom prompt is one
  setting away, and =M-x context-menu= is always the ordinary prompt.
- The protocol grows optional menu presentation and anchor fields and one input
  kind, =hover=, with the anchor rule checked by the schema and the host.  Older
  fixtures and prompts without a style stay ordinary prompts.
- The host, window and core each have a tested rule: the window places an overlay
  at the anchor, clamps it at the edges and reports hover only for a menu, with a
  real-window test that a republish does not move it; the host gates hover to
  menu prompts and enforces the anchor rule both ways; and the core selects
  hovered rows only for a menu.
- The traditional menu does not filter on typed text; the Emacs style keeps
  filtering, previews and annotations.  Both offer the same commands.
