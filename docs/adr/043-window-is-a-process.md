# ADR-043 — the window is a process of its own

- Status: accepted
- Date: 2026-12-04
- Milestone: M1 (M1-01's frame, on screen, before the texture backend)
- Related: ADR-009 (CEF process model), ADR-034 (view backend default), ADR-041 (the
  CEF distribution), ADR-042 (the CEF thread owns the main loop)

## Context

M0-08's chrome backend could build a GTK 4 window, and M1-01 made the core state
a frame — but no process ever put the two together, so `maak demo` printed a
mode line and `maak browse` ended when the page settled.

The first visible step is a window that draws the frame the core states and the
chrome bar the host composes, while a real page loads off-screen.  The page's
pixels are a later task (the texture backend, ADR-034); the window around them,
and the mode line from the engine's events, are not.

The obvious place for it is the host: it already holds the views, the rectangles
and the mode line's facts, and `Browser::windowed` hands the window a
`WindowState` after every change.  That is where the first attempt put it, and
it works with the scripted engine double.

It does not work with Chromium, and the reason is not a bug in the wiring.

**Both toolkits need the process's main thread and its GLib context.**

GTK 4's threading documentation says the *default* main context must be iterated
on the thread known as the main thread, because the frame clock relies on it;
the `gtk4` crate's `gtk_init` goes further and calls `g_main_context_acquire` on
the default context, leaking the acquisition, and records the calling thread as
the process's GTK main thread.

CEF must be initialised on, pumped on and called from one thread (ADR-042), and
Chromium's Linux message pump is GLib-based, on that thread.

A window thread that initialised GTK and ran a GLib loop then stole CEF's UI
work: the engine answered a `navigate` with
`Must be called on Chrome_UIThread; actually called on Unknown Thread` and the
load never ended.

Giving GTK a private `GMainContext` fixed the engine and stopped the window from
ever being mapped, because GTK wants the default one.  The two toolkits cannot
share a process with each other's requirements intact.

## Options

1. **A window thread in the host.**  One GLib loop, two owners.

   Fails as described: either the engine's thread checks fail or GTK never
   paints.
2. **GTK on the main thread, CEF on a worker.**  Revises ADR-042 and puts every
   engine call behind marshalling, with the adapter's synchronous waits and its
   frame pump now crossing a thread boundary.

   A large change to a decision that was made for real reasons, to avoid one
   extra process.
3. **The window in a process of its own.**  GTK gets a process whose main thread
   and default context are its own; CEF keeps the host's.

   The host writes states to the window and reads two words back.
4. **Wait for the texture backend.** It would give the window page pixels, but it
   would also be the first time the frame and the chrome are seen at all, and it
   makes every later step debug two new things at once.

## Decision

**Option 3.** The window is `anansi-window`, a binary in `anansi-chrome` that
the host starts beside itself when `ANANSI_WINDOW=1`. The whole interface is a
pipe:

- the host writes one `WindowState` per line — the chrome's `ChromeState` and the
  frame's panes as rectangles — and writes nothing when the state is unchanged; the
  line is offered to a writer thread with one pending state, so a window that stops
  reading cannot stop the session (ADR-046);
- the window writes `ready` once, after it is on screen, and `closed` once, when the
  user closes it or types `C-x C-c`;
- the host refuses the session if `ready` does not arrive within five seconds, with
  the window's own sentence, so a machine with no display fails before the core is
  told to connect;
- closing the window ends the session exactly as the core's `quit` does: the host
  closes the socket, the core stops through its `closed` path, and the launcher stops
  the other processes.

The state crosses as itself.  It is the same `ChromeState` the native bar draws
and the same `WindowState` the host composes, not a second message type, so the
window cannot draw a mode line from one moment beside panes from another.

`serde` and `serde_json` are now dependencies of `anansi-chrome` for that one
wire.

What the window shows is the frame: the rectangle `view.show` stated for each
view and the focus `view.focus` stated, with the chrome bar under it.

Engine frames carry no pixels by design (invariant 1), so an empty page area is
the honest picture of a browser whose page is loading out of sight — and those
rectangles are exactly where the texture backend will composite when it arrives.

## Consequences

- **The engine keeps its thread, and the toolkit keeps its main thread.** Neither
  ADR-042 nor the engine adapter changes; the host does not link a toolkit into the
  process CEF owns.
- **A window crash is not an engine crash.** The host sees the pipe end, treats it as
  a closed window, and ends the session cleanly; the reverse is also true.
- **A window that stops reading is not a stuck host.** The state is last-one-wins and
  the write happens off the host's loop, so a suspended window leaves one pending line
  and the session keeps serving the core (ADR-046).
- **One more process, one more wire.** The state is serialized once per change, and
  the window binary has to be built beside the host — `maak demo`, `maak browse` and
  `maak window` build both binaries for that reason.
- **The window is placed at the frame's default size** (1280 by 800 logical points)
  and is resizable: a compositor that hands it another size centres the frame in the
  page area or clips it, and the layout is still the core's (ADR-050 supersedes the
  fixed-size consequence this ADR shipped with; M1's resize path is what lets the
  frame follow the window).
- **The mode line's authority was the host's M0 shortcut, and ADR-051 closes
  it.**

  The window shows what it is sent: `chrome.mode-line` carries the row as spans,
  so the buffer's name, its modes, its load state, its title and its address are
  the core's decisions and the window only styles them.
- **No page input.** The window forwards `C-x C-c` through the chord recogniser and
  stops there; the page's input path arrives with the composited surface.
- **ADR-042's last speculative bullet is superseded.**

  It suggested a future native GTK loop pumping CEF from the same loop; the GTK
  4 runtime's requirements above mean that integration is not available in one
  process, which is why the window is here instead.

## What this does not decide

Compositing the engine's frames into the page area (ADR-034's texture backend), window
resizing and the message it will need, input routing to the page, the `page` chrome
backend, and how a packaged build ships the window binary beside the host. Those are
tasks, not decisions.
