# ADR-070 — the demo film drives either engine, and its steps are chords

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (and the demo GIF `maak gif` films; no issue — the film is a tool,
  not browser behaviour)
- Related: ADR-041 (the CEF runtime is a pinned fetch), ADR-043 (the window is a
  process), ADR-064 (the WebKit adapter is an in-process GTK view)

## Context

`scripts/demo-gif.scm` filmed one engine, with one fixed set of steps: it
demanded a CEF distribution up front, built the host with `cef-runtime`, and
clicked a fixed point in the window to follow a link on the config page.

Two things were true of that film and both were invisible until it was run
against the other engine:

- **A click is a coordinate.**

  The window asks for a 1280x1080 surface and the page area is 1280x800.  Under
  Chromium the page fills the pane; under WebKit the pane centres the 1280x800
  page in the window, so the same `xdotool click` at (1068, 100) lands 145
  pixels above the button it was aimed at — measured: the page's own "open the
  settings in a new tab" button sits at y=172 under WebKit and y≈56 under
  Chromium.
- **A per-view window can take the focus.**  WebKitGTK's adapter gives each view
  a GTK window of its own (ADR-064).

  A second view therefore means a second window, and a chord sent with XTEST
  goes to whichever window holds the focus: a `C-x 3` after opening a child tab
  reached nothing until the film put the focus back on the chrome window before
  every chord.

And the film itself was the only thing asserting that the tree can make one:
`maak gif` could not run at all on a machine that has the WebKit adapter and no
CEF distribution linked, which is exactly the machine M9 develops on.

## Options

1. **Keep the film Chromium-only.**  It cannot run where CEF cannot be linked,
   and the film is the only end-to-end proof the window, the chrome and the core
   are one thing.
2. **Make the film engine-selectable and keep the click**, teaching it where the
   page area is under each engine.

   The layout is the chrome's business, not the script's, and a film that
   computes it would break the day the chrome moves a row.
3. **Make the film engine-selectable, drive it with chords, and record the engine
   in the manifest.**

## Decision

**Option 3.**

- **`ANANSI_ENGINE` picks the film's engine**, the same variable `maak window`
  reads and with the same two values.

  `chromium` stays the default (it is the 1.0 engine) and needs the pinned CEF
  distribution; `webkit` needs WebKitGTK 6.0 and no CEF.  The script builds the
  host for the engine it was given and passes the engine to `maak window`.
- **The film is keyboard-driven.**

  The child-tab scene opens the resolved settings with `M-x tab-new <url>`
  rather than a mouse click: `tab-new` is the command a person would type, the
  demo config's `open-new-tab-policy` is `child`, and the strip grows its second
  row the same way.

  A chord is a command; a coordinate is a layout.
- **Every chord refocuses the chrome window first.**  The film remembers the
  window it drives and raises and focuses it before each `xdotool key` or `type`,
  so an engine that opens a window per view cannot swallow the next keystroke.
- **The manifest records the engine** beside the commit, the config's hash, the
  window rectangle and the tool versions, so a film can be reproduced with the
  engine that made it.
- **The film was extended and sped up**: the which-key panel under a held `C-x`,
  a zoom in and back out, and the config edited under the running browser and
  reloaded — the chrome's theme flips from dark to light without the window
  disappearing (ADR-069's `reload-config` applies a theme row).

  Twelve scenes in 19.4 s at 12 fps (nine in 23.0 s before): shorter holds, and
  a shorter settle before each capture.

## Consequences

- **`maak gif` runs on a WebKit-only machine.**  The GIF in `resources/` for
  v0.49.0 was shot with `ANANSI_ENGINE=webkit` on a machine that cannot link
  CEF, and its manifest says so; the same script films Chromium where CEF is
  linked.
- **The film no longer demonstrates a mouse click.**

  Clicking is exercised in the host's own tests and in the probe (a scripted
  pointer press on a `target=_blank` link); the film now demonstrates the
  command that does the same thing from the keyboard, which is the point of the
  browser anyway.
- **A command chosen from `M-x` does not print its own name in the session log**,
  so the film waits on what the command *did* (`chrome reloaded <file>`) rather
  than on its name.  That is worth knowing for anyone writing another harness.
- **The film is a tool, not a gate.**  `maak gif` needs a display, an engine,
  `ffmpeg` and `xdotool`, so it is not part of `maak ci`, as before.

## What this does not decide

Filming both engines in one run, a film of the WebKit-only features (the
accessibility tree's export, devtools), and a CI job that re-shoots the GIF to
catch drift — the film is a maintainer's tool until one of those is asked for.
