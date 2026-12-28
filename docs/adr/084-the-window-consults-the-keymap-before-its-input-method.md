# ADR-084 — the window consults the core's claims before its input method, and pages render at the display's scale

- Status: accepted
- Date: 2026-12-17
- Milestone: M7 (#11, M7-04 — settles the last open task in M7 and the matrix
  rows ADR-075 and ADR-078 left open)
- Related: ADR-045 (page input crosses the window), ADR-048 (the live window
  routes the compiled keymap), ADR-050 (the window is resizable), ADR-075
  (WebKit's video, IME and fractional scale are probed), ADR-078 (the window
  cannot own a composing input method without the core's keys), ADR-080 (the
  window hosts the WebKit widget)

## Context

M7-04's matrix (`docs/quality.md` 7.5) records what stands where.  Four rows
were open when M7-03 settled:

- **Composition in a page.**  The IME wire, the host and both real adapters
  carried all three `ImeEvent` phases, but the window attached no input method.

  ADR-078 measured why a `GtkIMContext` handed to the key controller with
  `set_im_context` is not acceptable: GTK 4.22's multicontext and simple context
  both consume a printable key and emit `commit`, so the core's compiled keymap
  never saw `t`, and the shipped schemes' bare-letter bindings (`g`, `R`, `H`,
  `L`) would go dead.

  ADR-078 named the two ways forward — the page owning the widget's method, or a
  two-pass protocol where the core's map is consulted before the method — and
  left both to M7-04.
- **A pre-edit in a WebKit page.**

  ADR-075 recorded that `ImeEvent::Commit` inserts through `InsertText` and that
  a pre-edit is accepted and not drawn, because WebKitGTK 6.0 has no call that
  draws a composition from outside the widget.
- **The fractional-scale page path.**

  The host presented every view at the literal scale one (`window_scale()`), and
  off-screen WebKit rendered at the widget's logical size and resampled the
  snapshot up to `device_size`, so any scale other than one blurred the page.

  ADR-050 made the window resizable but left the high-DPI scale it receives to
  the same conversation.
- **Monitors and bidi.**  Nothing enumerated `GdkMonitor`s or reacted to their
  changes, and there was no bidirectional fixture, so the matrix's two rows were
  named skips rather than checks.

## Decision 1 — the core's claims travel to the window, and the window's input method consults them first

This is ADR-078's second way, without a second keymap in the window:

- **The host computes the claim set.**

  `anansi_input::Router::claimed_next` answers the canonical chords the grammar
  claims at the router's current state: the leader always; in a normal mode the
  single-chord bindings, the single-chord prefixes and the continuations of a
  pending prefix; nothing but the leader in `insert` and `passthrough`.

  `tests/routing.rs` walks a chord table against `Router::route` and requires
  the set to agree on every chord in every state, so the preview and the route
  cannot drift.

  The host derives a `anansi_chrome::KeyClaims` (`{all, chords}`) in
  `Browser::key_claims`: an open prompt claims every key (`all`), a session with
  no keymap claims nothing.
- **The claim set rides the window state.**

  `WindowState` gains a `claims` field (additive within state version 1; a state
  without one claims nothing, so an older host and an older window still work)
  and the host refreshes the state when the prefix changes (a prefix typed, a
  command finished, a prefix cancelled, a new keymap, a prompt opened or closed)
  — including when which-key is off and no panel would have been sent.

  The window keeps the value and nothing else: no bindings, no modes, no policy
  (ADR-048 stays true).
- **The window filters the key by hand.**

  `anansi-chrome` builds a `GtkIMMulticontext` as the page area's client widget
  and offers each key to it *inside* the key controller
  (`controller.current_event()` → `filter_keypress`), never with
  `EventControllerKey::set_im_context`, so `key-pressed` always fires.

  A key whose canonical chord the claim set holds never reaches the method: an
  active pre-edit is cancelled (`ImeEvent::Cancelled` first) and the key goes up
  the pipe as `PageEvent::Key` for the host's router.

  Every other key is the method's to compose.
- **The method's ordinary commits are typing.**  GTK's simple context consumes
  every printable key and commits its own character with no pre-edit around it
  (ADR-078's measurement).

  `ImeState` recognises that batch — no pre-edit, no end, and the commit equals
  the character the key types — and passes it through as the `PageEvent::Key`
  and `PageEvent::Text` it always was; a commit that differs from the key's own
  character, or any pre-edit, becomes `ImeEvent`s and the key itself is not
  sent.

  So the regression guard ADR-078 left behind (typing `t` reaches the page as a
  key press) still holds, and a composition still produces pre-edit and commit
  events.
- **A click, wheel or scroll cancels a composition** the same way a claimed key
  does, so a pre-edit is never left floating over a page the pointer moved away
  from.

  A composed key is not entered in the window's held-key list: the page never
  saw its press, so there is no release to send.

## Decision 2 — WebKit's page owns the pre-edit drawing and the commit insertion

`anansi-engine-webkit` installs a `WebKitInputMethodContext` on every
`WebKitWebView` (`src/ime.rs`), the extension point WebKitGTK provides for an
embedder's own input method:

- `get_preedit` returns the engine's current pre-edit text and cursor;
  `set_enable_preedit`, `notify_focus_in/out`, `notify_cursor_area`,
  `notify_surrounding`, `reset` and `filter_key_event` are implemented with the
  state the engine needs and no more (keys stay on ADR-045's wire, so
  `filter_key_event` never consumes a toolkit event).
- `Engine::ime(Preedit { text, cursor })` sets the pre-edit and emits
  `preedit-started` (once) and `preedit-changed`; WebKit draws the marked text
  in the focused editable element.
- `Engine::ime(Commit { text })` clears the pre-edit, emits `preedit-changed`
  (empty) and `preedit-finished` when one was showing, and emits `committed`,
  which WebKit inserts into the focused element.
- `Engine::ime(Cancelled)` clears the pre-edit and emits the empty
  `preedit-changed` **before** `preedit-finished`: emitting only
  `preedit-finished` confirms the composition WebKit last saw and turns a
  cancellation into a commit (measured with the C probe before this landed).

The `webkit6` crate exposes WebKit's `InputMethodContext` type but no
subclassing helper, so the subtype is registered with
`g_type_register_static_simple` over `webkit_input_method_context_get_type`, its
class slots are filled in `class_init`, and its state lives in GObject qdata
with a destroy notify.

WebKit persists the context with the view and ignores a commit when no editable
element has the focus.

This closes ADR-075's "a pre-edit is accepted and not drawn" for WebKit in both
shapes — the off-screen adapter the probe drives and the pane-hosted widget the
window hosts — and leaves Chromium's `ime_set_composition` / `ime_commit_text`
path as it was (it already implemented all three phases).

## Decision 3 — the display's scale travels from the window to the host, and pages render at device pixels

- **The window reports what only it knows.**

  Right after `ready` — and again when the surface's scale or the display's
  monitor list changes — the window writes `display <json>`:
  `DisplayInfo { scale, monitors }`, with the scale of its `GdkSurface` (a
  fractional number on a Wayland output that asks for one) and each
  `GdkMonitor`'s connector, model, geometry, scale and whether it contains the
  layout's origin.

  The host's reader turns it into `WindowInput::Display` and
  `Browser::display_changed` keeps the model and the `Scale` every attach,
  `set_view_rect` and present uses.
- **A changed scale is a re-render, not a stretch.**

  When the reported scale differs from the one in force, the host tells every
  view's engine its rectangle at the new scale and refreshes the window state;
  the engine renders at the new device size and the next present carries it.

  A session with no window, and a host whose window has not said yet, still uses
  scale one.
- **Off-screen WebKit renders at device pixels.**

  A view attached at scale `s` gets a widget of `device_size(rect, s)` and its
  page zoomed by `s` (times the user's zoom), so the CSS viewport stays the
  logical rectangle and WebKit rasterises every glyph and border at device
  resolution.

  The snapshot texture is then already the contract's device-pixel size and
  `texture_to_bitmap` does not resample it.

  `take_frame` checks the widget against the device target, and `set_zoom` keeps
  the user's factor times the internal scale.
- **A pane-hosted WebKit widget stays in logical points** because GTK applies
  the surface's scale to it; only the user's zoom reaches `set_zoom_level` in
  that shape.

  The host's snapshot path draws the device-pixel frame into the logical pane
  under the scaled cairo context, which is one-to-one in device pixels.

## Decision 4 — a monitor model, as a value the window fills and the host keeps

`anansi_chrome::display` holds `Monitor` and `DisplayInfo` as plain serde data:
geometry in logical points, a scale per monitor (`effective_scale` treats a
non-display factor as one), a primary monitor (the one containing the origin, or
the first one reported), and `monitor_at(rect)` / `scale_for(rect)` choosing the
monitor a rectangle overlaps most with the primary as the fallback.

Unit tests build a two-monitor layout (1920×1080 at 1x beside 2560×1440 at 1.5x)
and check the selection without a display.

The window fills the value from `GdkDisplay::monitors()`, and re-reports on the
widget's scale-factor change, the surface's scale and enter/leave-monitor
signals, the monitor list's items-changed, and a two-second backstop for a
monitor that changes its own scale or geometry without the list changing.

A second *physical* monitor is not present on the CI machine: the two-monitor
model is the unit test, the window's enumeration is exercised with one monitor
under a private Xvfb (`tests/windowed.rs` at scale one and `tests/monitors.rs`
with `GDK_SCALE=2` naming scale two), and the host's rescale path is a browser
test.

That limit is named rather than papered over.

## Decision 5 — a bidi fixture the WebKit probe lays out and composes into

`resources/fixtures/bidi.html` is the fixture: a `dir="rtl"` row whose first
logical span must sit to the right of the second, a mixed Hebrew/Latin/Arabic
paragraph with digits, a `dir="auto"` Arabic paragraph whose computed direction
must be `rtl`, an LTR pair, and a `dir="rtl"` input field.

`maak webkit-probe` passes its path as `ANANSI_BIDI` (the probe falls back to
the tree-relative path); the probe loads it, asserts the computed directions and
the visual order from `getBoundingClientRect`, and commits Arabic text into the
RTL field through `Engine::ime`, so bidi layout and composition into a bidi
field are one check.

The chrome's own shaping claim is unchanged: `ChromeCapability::TextShaping`
says what Pango gives; a page's bidi layout is the engine's.

## Evidence

The checks and the machines they ran on (2026-12-17, this checkout, the pinned
Guix shell: rustc 1.98.1, GTK 4.22.1, WebKitGTK 2.50.3):

| Check | What it proves |
|---|---|
| `host/crates/chrome/tests/windowed.rs` (Xvfb + XTest) | on X11 the window's key controller + `GtkIMMulticontext`: a dead key's pre-edit crosses the wire as `Ime(Preedit)`, a claimed `g` cancels it and arrives as a key, `dead_acute` then `e` commits `é`, an unclaimed `t` is still a key press and its text, and the window reports the display (scale one, one monitor) |
| `host/crates/chrome/tests/wayland_ime.rs` (headless `labwc` + `wtype`) | on Wayland the same producer and wire: `dead_acute` then `e` gives a pre-edit and a commit; skips by name without `labwc` or `wtype` |
| `host/crates/chrome/tests/monitors.rs` (Xvfb, `GDK_SCALE=2`) | the window reports scale 2.0 for its surface and its monitor and names the monitor's geometry |
| `host/crates/chrome/tests/native_engine.rs` (`maak conformance-webkit`) | a pane-hosted WebKit view inserts an IME commit across the engine-control wire through its page-owned context (the accessibility export still skips by name without a bus) |
| `host/crates/engine-webkit/src/bin/webkit-probe.rs` | a pre-edit changes the focused field's pixels and a cancellation removes it and a commit fills it; a one-CSS-pixel line at scale 1.25 reaches full black in one or two device columns (the resample would never be black); the bidi fixture's directions and visual order hold and a commit lands in the RTL field; the existing scale/hit-test/video checks stay green |
| unit tests | `Router::claimed_next` agrees with `Router::route` for every probe chord in every state; `ImeState` separates an ordinary commit from a composition; `KeyClaims` round-trips; the monitor model selects monitors; the host's claim set follows the prefix and a prompt and a display change rescales every view |

The remaining `webkit-probe` failures on this machine are environmental and were
already named in ADR-075: no AT-SPI accessibility bus, no audio capture device
for `getUserMedia`, and a stale probe cache from an earlier failed run for the
storage clear (a fresh cache directory passes it).

## Consequences

- ADR-078's window half is closed: the window attaches an input method again,
  and the core's compiled map is consulted before it, so the bare-letter
  bindings stay live.

  ADR-075's pre-edit limitation is closed for WebKit; a commit now goes through
  WebKit's input method context rather than `InsertText`.
- The window state line gains one additive field (`claims`) and the window's
  output gains one additive line (`display`); both are named in
  `docs/port-contract.md`, and an older peer on either side keeps working.
- `manifest.scm` names `libxtst`, which the windowed test loads at run time to
  inject XTest events; before it, the X11 input proof skipped in the pinned
  shell.
- The Wayland test's compositor runs no input-method service, so it loads
  `GTK_IM_MODULE=simple` and drives the toolkit's own compose context through
  the window's `GtkIMMulticontext`; a real ibus/fcitx session is the same
  context with its own module, and no such service is installed here.
- The chrome window is drawn at its surface's scale, the host presents frames
  at the window's scale, and off-screen WebKit renders at device pixels rather
  than resampling a logical snapshot.
- The monitor model is data with one GTK reader; a real second monitor remains
  a machine-local check rather than a CI one.

## What this does not decide

Drawing a Chromium composition (CEF's own IME calls already carry the three
phases; the window's producer is engine-neutral); a per-pane scale inside one
pane-hosted window beyond what GTK applies; a full CJK input method service in
the automated Wayland test; keyboard layouts beyond the typed character and the
dead-key compose table; double-click selection or click-to-focus; and any row
of M6, M8 or M10–M13.
