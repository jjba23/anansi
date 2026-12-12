# ADR-050 — the window is resizable, and the frame is placed inside it

- Status: accepted
- Date: 2026-12-19
- Milestone: M1 (the chrome window, after ADR-043 and ADR-044)
- Related: ADR-043 (the window is a process), ADR-044 (page pixels in the window),
  ADR-045 (page input crosses the window), ADR-048 (the live window routes the
  compiled keymap)

## Context

ADR-043's window opened with `set_resizable(false)`, and its consequences recorded
why: the core's frame is 1280 by 800 logical points, the host has no message for a
window-manager resize, and a window that let itself be resized would draw panes at
coordinates the core no longer means. A fixed window was the honest one until that
conversation exists.

It is not honest on a scrolling tiling compositor. A window that refuses to be
resized publishes a fixed size hint — the toolkit sends a minimum and a maximum of
the same numbers, because Wayland's `xdg_toplevel` has no "resizable" flag and the
size constraints are the whole of what a compositor is told — and niri floats
exactly those windows: `min == max` is how it recognises a window whose size is
its content. So the one window this browser owns was also the one window on a niri
desktop that never tiled beside anything, and no setting on the browser's side
could change it.

## Options

1. **Keep the fixed size and document a compositor rule.** A window rule in niri can
   force a window to tile, but that is the user configuring their compositor to
   undo a hint the browser sent; every other tiling compositor needs its own
   spelling of the same rule, and a browser that only tiles where it is asked to
   is a browser with a portability bug in its window.
2. **Make the window resizable and let a resize reach the core.** The right end
   state, and the largest change: the protocol has no host-to-core resize event,
   so it means a schema addition, a host path and a core command before the window
   can be resized without lying. `resize-frame!` exists in the core; the wire
   between them does not.
3. **Make the window resizable and place the core's frame inside it.** The window
   accepts whatever size a compositor gives it, and the page area draws the frame
   the core laid out at one point per point, centred when there is room around it
   and clipped when there is not. The layout stays the core's; only its position in
   the window is the window's business, which is a fact the window already knew
   (it draws the frame's rectangles, ADR-044).

## Decision

Option 3. `NativeChrome::page_window` does not set `set_resizable(false)`, so the
window publishes no fixed size hint and a tiling compositor tiles it. The page area
keeps asking for the frame's size (1280 by 800), which is what the window opens at
and what the initial picture is, and `window::Placement` says where the frame sits
in whatever area it ends up with: the origin of the frame, in the page area's
points. The drawing translates by it, and `input`'s hit testing subtracts it, so a
click still lands on the pixel the person saw under the pointer at any window size
(ADR-045's contract, unchanged).

Nothing is scaled. The engine's pixels are the engine's (invariant 1), and a host
that stretched them would be deciding how large a page's text is; a frame that
followed the window is the core's resize path, which is option 2's work and belongs
to a task, not to a window's default.

## Consequences

- **The window tiles.** No fixed size hint is published, so niri and every other
  tiling compositor place it in the layout rather than in a floating window of its
  own, and the user configures nothing.
- **A bigger window centres the frame.** A tile taller or wider than 1280 by 800
  shows the page one point per point with the chrome's background around it,
  centred, instead of pinned to the top left.
- **A smaller window clips the frame.** A compositor that ignores the size request
  (or a screen smaller than the frame) shows the frame's top-left corner and the
  panes outside it are not drawn; the visible panes keep their coordinates, and a
  click on one still lands where it was drawn.
- **The window no longer tracks its own natural size.** A chrome row that appears —
  the echo area — used to grow a fixed-size window; now it takes its height from
  the page area, which may clip the frame's bottom edge until the layout follows
  the window (option 2's task).
- **The frame's size is a constant and not a conversation.** `PAGE_WIDTH` and
  `PAGE_HEIGHT` are still the core's `(anansi frame)` default, and a core that
  resized the frame with `resize-frame!` would draw outside a page area sized for
  the default. That mismatch is what the resize path removes.
- **ADR-043's fixed-size consequence is superseded** by this one.

## What this does not decide

The host-to-core message a window-manager resize will travel on, whether the core
recomputes the frame's size from it or the host asks the core to, how a page
renders at a size the engine is told about, and the high-DPI scale that arrives with
the same conversation.
