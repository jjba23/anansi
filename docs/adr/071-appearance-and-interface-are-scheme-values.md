# ADR-071 — appearance and interface are Scheme values

- Status: accepted
- Date: 2026-12-16
- Milestone: M3 (the face system's user-facing vocabulary; no issue — the
  appearance rows and the `chrome.layout` event are the task)
- Related: ADR-051 (the mode line is the core's), ADR-043 (the window is a
  process), ADR-044 (page pixels in the window)

## Context

The face system arrived with M3-06: a face is a name, a documentation paragraph,
a CSS class and two attribute sets, and the window installs the stylesheet the
core renders from its registry.  Three things were true of that first slice and
none of them was finished:

- **The appearance was fixed at the defaults.**  There was no way to ask for a
  compton-style translucent chrome, a backdrop blur, a different accent or a
  different opacity without writing a mode that reached into the registry.

  The face vocabulary could say a colour and a weight; it could not say
  `opacity`, `box-shadow` or `backdrop-filter`.
- **The tab strip had no consumer.**  `strip-position` and `strip-width` were
  validated rows that `--print-config` printed and nothing drew; the strip was
  always the horizontal row above the page.
- **The interface was one shape.**

  Tabs above the page, mode line and echo at the bottom: that is a browser and
  it suits a person who came from one, but the Emacs-minded user had no
  arrangement with no tab strip and an inverse mode line, and a new user had no
  browser arrangement to recognise either.

Everything a user sees is supposed to be a value the core owns, reachable from
Scheme and changeable with `M-x reload-config` — that is invariant 2's rule that
the host draws and does not decide.  Appearance and arrangement were the two
places the tree still had no Scheme name for.

## Options

1. **Put the palette in the GTK backend and expose settings to it.**  The Rust
   crate would keep the glass recipes and the layout decisions, and Scheme would
   send booleans.

   This is a second palette in a second language and a rebuild away from a
   user's change; the face module already says why the core owns the palette.
2. **Let a mode rewrite the default faces per setting.**  Every appearance row
   would be a mode the user had to enable, and two modes could disagree about
   the accent.

   The defaults would be duplicated in the mode tree.
3. **Extend the face vocabulary and make appearance a transformation of the
   registry; make the layout a core value the window draws.**

## Decision

**Option 3.**

- **The face vocabulary gains `:opacity` (a number 0 through 1), `:shadow` (a
  CSS `box-shadow`) and `:backdrop-blur` (a CSS length or a number of pixels).**

  They are rendered as `opacity`, `box-shadow` and `backdrop-filter: blur(...)`
  — GTK 4.22's CSS parser accepts all three, which is why the frosted glass can
  be a face value and not a backend effect.  Nothing in the core names a
  toolkit.
- **`apply-appearance!` is one transformation of the registry.**

  The frosted glass switch converts surface faces' `#rrggbb` backgrounds to
  `rgba(...)` at the configured opacity and adds the blur to the surface faces
  that do not already name one; the accent colour replaces the accent faces'
  foreground; the Emacs interface draws the mode line inverse.

  The defaults stay in `define-default-faces!`; a mode's redefinition still wins
  because it runs on the same registry.
- **Five config rows are the vocabulary:** `interface` (`browser` or `emacs`),
  `frosted-glass` (boolean), `blur` (0–64 pixels), `chrome-opacity` (20–100
  percent) and `accent-color` (CSS text, empty keeps the built-in accent).

  `strip-position` and `strip-width`, which were already rows, gain their
  consumer.
- **The layout is a value the core owns and the window draws:** `chrome.layout`
  carries the interface, the strip position and the strip width.

  The window keeps the tab strip, the page and the bottom bar as separate
  widgets and reparents them for a horizontal strip, a vertical left/right strip
  or no strip at all; it never decides the arrangement itself.

  The Emacs interface hides the strip unless the file names a `strip-position`
  row itself, so the two arrangements are presets a person can override, not a
  locked mode.
- **`reload-config` recomputes both.**

  A changed appearance rebuilds the stylesheet from the default faces (copying a
  mode's own faces over), a changed interface or strip row recomputes the
  layout, and both messages are compared before they are sent, so a reload that
  changed nothing sends nothing.

## Consequences

- **The chrome's appearance is all Scheme values.**

  A user can write
  `(anansi! 'frosted-glass #t 'blur 12 'chrome-opacity 85 'accent-color "#ff6600")`
  or redefine any face with `defface`, and the window installs the resulting
  stylesheet with no rebuild and no second palette.
- **The two interfaces are real arrangements, not just styles.**  `browser`
  keeps tabs above the page; `emacs` hides the strip by default and draws an
  inverse mode line; a vertical strip is drawn beside the page at the configured
  width.

  A mode line's facts, the prompt, the echo area and the which-key panel are
  unchanged, so switching interfaces loses no state.
- **The window state line grows one optional field.**

  `layout` is additive within window-state version 1 and defaults to the browser
  arrangement, so an older window reads a newer line and an older host's line is
  still drawable; the fixture and `docs/port-contract.md` move with it.
- **GTK's CSS parser is the floor.**  `backdrop-filter` is a GTK 4.22 property;
  on an older GTK the declaration is ignored, the rest of the stylesheet still
  applies, and the glass falls back to a translucent background with no blur.

## What this does not decide

Per-surface corner radii, a native macOS/Windows appearance backend, or a
compositor-side blur protocol.  The CSS the faces emit is the same on every
port; drawing the blur behind a translucent window remains the platform's
business.

## Update (v1.1.37): the film's chrome at 140%

- **The demo config's `ui-scale` is 140** (it was 125 since `v1.1.33`), with
  `frosted-glass #t`, so the re-recorded film, the long video and the fifteen
  clips show the chrome a little larger and the frosted surfaces over the page.

## Update (v1.1.33): a UI scale for the chrome

- **`apply-appearance!` takes `#:scale`, a whole percentage from 50 through 300
  (default 100), and the config row `ui-scale` carries it** beside the other
  appearance rows; `M-x set-ui-scale` sets the row and republishes the faces at
  once.
- **The scale multiplies every `<number>px` length a face names** -- font sizes,
  padding, borders, radii and shadows -- so the tab strip, the mode line, the
  prompt and the which-key panel grow or shrink together.  A blur stays the
  `blur` row's radius and a transition's timings stay times; a scale of 100
  leaves the sheet byte for byte what it was.  The page keeps its own size:
  `zoom` is the page's, `ui-scale` is the chrome's, and the demo config sets
  the scale so the recorded film's chrome reads larger.

## Update (v1.1.32): motion, depth and a saturated frost

- **The face vocabulary gains `:transition`** — a CSS `transition` shorthand
  rendered as `transition: ...;` in the face's own rule.

  The default `tab`, `tab-close` and `prompt-row` faces use it, so hover, the
  prompt's selection and the active tab ease between their states instead of
  snapping; a mode can state its own timing with `defface`.  It is the same
  shape as `:hover`: a declaration a face renders, not a rule the window keeps
  (ADR-095).
- **`:backdrop-blur` renders `backdrop-filter: blur(<length>) saturate(1.4)`.**
  A blur alone averages the colours behind the glass and greys them out; the
  saturation is what makes the translucent surface read as frosted glass.  It
  is still one attribute, so the appearance rows do not change.
- **The floating surfaces carry depth in the defaults**: `prompt` and
  `context-menu` a 10px radius and a shadow, `which-key` an 8px radius and a
  shadow, and the active tab a small shadow.  This is what the per-surface
  corner radii this record left open look like as values; a mode restyles any
  of them with `defface` and `apply-appearance!` leaves them alone.
- **The ordinary prompt floats as a card.**  The window insets the bottom
  prompt 12 points from the page area's edges so the face's radius and shadow
  show, while a context menu keeps its pointer-anchored margins.  A horizontal
  tab strip's tabs keep their natural width beside their close marks (the
  strip itself still spans the window) and the clickable rows show a pointer
  cursor.
- **The `hint-label` font became the shorthand GTK parses** (`bold 12px
  monospace`), because GTK rejects the `size/line-height` form with a parser
  error that dropped the whole rule (ADR-094's update).
