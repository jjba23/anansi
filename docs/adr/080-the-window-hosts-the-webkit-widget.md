# ADR-080 — the window hosts the WebKit widget, and the host drives it over an engine-control wire

- Status: accepted
- Date: 2026-12-16
- Milestone: M9 (M9-07, issue #36 — the last task of the WebKit milestone, 1.1.0)
- Related: ADR-043 (the window is a process), ADR-044 (page pixels in the window),
  ADR-045 (page input crosses the window), ADR-046 (the state pipe never waits),
  ADR-048 (the live window routes the compiled keymap), ADR-050 (the window is
  resizable), ADR-064 (the WebKit adapter is an in-process GTK view), ADR-067 (the
  accessibility tree is read from the AT-SPI bus), ADR-072 (the WebKit budgets),
  ADR-075 (video, IME and fractional scale), ADR-078 (the window composes nothing)

## Context

M9's adapter has been an off-screen view since v0.43.0 (ADR-064): each view is a
`WebKitWebView` in a fixed-size, undecorated, minimised GTK window inside the
*host*, and its pixels reach the chrome window as snapshots written into the
page surface (ADR-044).

That is a real page driven by a real engine, and the numbers M9 measured are the
ones a decision about the widget needs:

| What | Measured (1280×720, scale 1.0) | Where |
|------|-------------------------------|-------|
| first frame | p95 228.6 ms | `webkit.json`, ADR-072 |
| steady snapshot | p95 49.0 ms | `webkit.json`, ADR-072 |
| input to frame | p95 66.1 ms on the host's 16 ms clock | `webkit.json`, ADR-072 |
| attach / destroy | p95 15.5 ms / 7.2 ms | `webkit.json`, ADR-072 |
| 200-navigation soak, two views | +0.95 MiB (0.14%) | `webkit.json`, ADR-072 |
| fractional scale 1.25 / 1.5 | frame size and hit test right, **snapshot resampled up and soft** | ADR-075 |
| the window's own input method | a `GtkIMContext` on the key controller makes GTK 4.22 consume printable keys as commits, taking the core's bare-letter bindings (`g`, `R`, `H`, `L`) with it | ADR-078 |
| a page's IME | commit by `InsertText`, pre-edit accepted and not drawn | ADR-075 |

Every one of the rows above is a cost of the snapshot path or of a toolkit that
draws the page somewhere else than the person looks.

The one thing the off-screen shape cannot fix is that the widget is not the
pane: the page is painted into a window nobody sees, snapshotted at 49 ms a
frame, resampled at a fractional scale and written into a file four megabytes at
a time so a *different* process can import it.

The question M9-07 asks is whether the widget comes into the window or stays out
of it.  Two facts about this tree bound the answer:

- **The engine lives in the host, and the window is another process** (ADR-043):
  GTK 4 and CEF both need the main thread and the default GLib context, and CEF
  keeps it in the host.

  So the host cannot hold a GTK window and a Chromium at once, and the window is
  where GTK's main loop is.
- **GTK 4 has no cross-process widget surface** without a nested compositor
  (the design's hard constraint): an out-of-process `WebKitWebView` cannot be
  handed to another process's widget tree.  A widget is in the process whose GTK
  it is.

## Options

1. **Keep the off-screen view and record why.**

   The cheapest answer, and the numbers above say what it costs: 49 ms per frame
   of snapshotting, a page resampled soft at a fractional scale, a 4 MB file
   round trip per frame, one hidden window per view, and an input path that
   waits for the host's clock and the next snapshot twice over.

   It is also the only shape the CI, the probe, the bench and the headless
   `frame` backend have: those must keep working with no window at all (ADR-072,
   ADR-064).
2. **Move the engine into the window for a windowed session.**

   The window owns GTK 4, so a `WebKitWebView` there *is* the pane: the widget
   paints itself into the page area, there is no snapshot, no resample, no page
   surface and no hidden window, and the pixels are at the window's own scale.

   Page control stays on the control plane (the core asks the host, the host
   decides), so every call the host makes into the engine has to cross the pipe
   the window already has: an engine-control wire.
3. **A cross-process surface** (a Wayland subsurface or an external GdkSurface).
   It would keep the engine in the host and put only its pixels in the window.

   GTK 4 does not offer it without a nested compositor, and it would not give
   the widget's own scale handling either.
4. **A native child window** (an X11/Wayland window owned by the host, parented
   into the chrome window): two toolkits, two main loops, and a compositor's
   stacking rules deciding where the page is.

   Rejected on the same ground ADR-043 rejected a second toolkit in one process.

## Decision

**Option 2, with option 1 kept as the shape for every session without a window.**

- **A windowed WebKit session hosts its engine in the window.**  `anansi-host`
  opens `anansi-window` with `--engine webkit` when the session's engine is
  WebKit and a window was asked for (`ANANSI_WINDOW=1`).

  The window builds an `anansi_engine_webkit::WebKitEngine`, hands it the page
  area's `gtk::Fixed` (`WebKitEngine::host_in_panes`), and serves the host's
  calls on its GTK main loop.

  A window that cannot build the engine — no display, a build without
  `webkit-runtime` — refuses the session before `ready`, with the engine's own
  sentence, so a session is never served behind a window with no page in it.
- **The view's widget is the pane.**

  In pane mode `attach` creates the `WebKitWebView` and puts it in the page area
  at the pane's rectangle plus the frame's origin (`Placement`, ADR-050);
  `set_view_rect` moves and resizes it; `set_pane_origin` moves them all when
  the frame is re-placed in a resized window; `destroy` removes it; `show_only`
  shows the views the core's frame shows and hides the rest.

  The window lays the pane area over the page under its which-key panel, with a
  ring layer above it that strokes the pane borders the drawing area would
  otherwise draw (`stroke_pane`, one function for both shapes) — a native widget
  covers the page area, so the focus ring needs a layer of its own.
- **The engine-control wire is the window's own pipe.**

  The host writes `engine {"version":1,"id":N,"call":…}` lines beside the state
  lines and reads `engine {"id":N,"result":…}` answers and `engine-event` /
  `engine-download` lines back.

  One shared write end (`SharedStdin`) holds one lock across a whole line and
  its flush, so a state and a call never interleave.

  The reader thread routes an answer to the call waiting for it by id and queues
  events and download reports for the host's next drain.

  A call that is not answered within 30 s is a sentence naming the deadline, not
  a hang; a window that ends wakes every call in flight with the disconnection.

  The window decodes the same values the contract carries
  (`anansi-chrome::engine_wire`), because the engine contract's types are not
  serializable and should not be: the module owns the encoding and converts at
  each end, as `page_input` does for the other direction (ADR-045).
- **The window's poll is faster when it hosts an engine.**

  The host's calls wait for the window's GTK loop to pick them up, and a call is
  what a keypress turns into, so a hosting window polls every 4 ms instead of
  every 16 ms (ADR-046's slot and writer thread are unchanged: a state is still
  last-one-wins).
- **No frames cross in this shape.**

  `take_frame` answers `None` for a pane-hosted view, `take_bitmap` is never
  reached, and the page surface stays empty: the widget paints itself, so there
  is nothing to snapshot and no `v<id>.bgra` file to write.

  The `frame` display backend, the conformance suite, the probe and the budget
  bench keep the *off-screen* adapter, which is where their frames come from
  (ADR-064, ADR-072).
- **Input keeps ADR-045's path.**

  The window's controllers still send `PageInput` lines to the host, the host
  still routes a bound key to the core and an unbound one to the engine
  (ADR-048), and the adapter still synthesises the page's events (pointer and
  key through DOM dispatch, text and IME commits through `InsertText`).

  The native widget is neither a pointer target nor a focus widget
  (`can_target(false)`, `can_focus(false)`): it renders the page and nothing
  else, so a click on the pane reaches the controllers that report it and a key
  never reaches the widget before the core's keymap.

  What the native shape changes is *where the page is drawn*, and with it the
  snapshot, the resample and the hidden window that the off-screen shape pays
  for.
- **One host, one vocabulary for the rest.**

  The host's `Engines` gains a `Hosted(Box<WindowEngine>)` arm beside `WebKit`;
  it answers the same capabilities (the adapter's own table, handed over at open
  time), the same save-page formats, the same download reports and the same
  intercept rules.

  A windowless session — `maak webkit`, the conformance suite, the probe, the
  bench, the headless `frame` backend — is unchanged and still drives the
  off-screen adapter.
- **The feature gates what needs WebKit.**

  `anansi-chrome` grows a `webkit-runtime` feature that forwards to the
  adapter's, and `anansi-host`'s forwards to both: a build without it still
  compiles the window's hosting code (the overlay, the poll, the pane
  visibility, the wire) and refuses to host an engine by name.

  `maak ci` needs no WebKitGTK, as it never did.

## What this costs, and what it does not fix

- **A new wire, and it is the price of the process boundary.**

  Every engine call a windowed session makes is now a line across a pipe instead
  of a call in the same process: one round trip per input event and per command,
  and none per frame tick (events and downloads are pushed; `take_frame` is
  `None` in the host's own process).

  A call waits for the window's 4 ms poll, so a keystroke's journey is the
  window's poll, the host's 16 ms tick and the window's poll again — tens of
  milliseconds rather than the two-snapshot round trip the off-screen shape
  made.

  Issue #48's harness (`host/crates/chrome/examples/webkit_native_bench.rs`,
  `maak bench-webkit-native`) measured that shape on 2026-12-17 (1280x720, scale
  1.0, WebKitGTK 2.50.3, release build): one `evaluate` across the wire p95 6.4
  ms, typed text from the wire's `text` call to the page's repaint p95 32.4 ms,
  and first frame p95 251.3 ms, over seven release runs whose p95s ranged
  251.3-578.0 ms (first frame; one run at 578.0 ms while the host was busy, the
  others under 282 ms), 32.4-37.3 ms (input to paint) and 6.4-7.2 ms (call round
  trip).

  Adding the host's 16 ms tick before the wire call gives roughly 50 ms p95 for
  the host-to-paint part; the core's keymap and command routing stay outside the
  sample, as the artifact's gap list says.

  The rows are gated as `webkit-native-scenarios`; the full table is in
  `docs/quality.md` the gates.
- **A pane-hosted view's accessibility export is found by its pane's label.**
  Off screen a view's window carries the name `anansi webkit view <n>`, and
  `accessibility_tree` walks the AT-SPI bus to it (ADR-067).

  In the chrome window a pane-hosted view has no window of its own, so the
  `gtk::Fixed` wrapping its `WebKitWebView` is an accessible group labelled with
  that same name (`gtk::AccessibleRole::Group`, `Property::Label`).

  The walk searches the application's accessible tree for the name and then
  takes the WebKit subtree beneath it, so two views in a split return their own
  pages without guessing: `host/crates/chrome/tests/native_engine.rs` loads two
  pages with different headings in one window and requires each export to carry
  its own heading and not the other's (a session with no accessibility bus
  prints a named skip, and `dbus-run-session` is enough).  v1.1.0 refused this
  shape by name until #45 closed that gap.
- **IME is what ADR-075 said it is.**

  The native widget does not own the keyboard (the core's keymap does, ADR-048),
  so composition is still the adapter's commit path and a pre-edit is still
  named as not drawn; the window's own input-method question (ADR-078) is
  unchanged.
- **No DMA-BUF and no GPU import.**  The widget composites through what GTK does
  for a `WebKitWebView` in a window; there is no second path.
- **The off-screen shape is not dead code.**

  Every machine with no window, and every CI job, drives it: the WebKit budget
  bench (ADR-072), the conformance suite, the probe and the `frame` backend all
  measure and assert it, and those numbers remain the ones the adapter's budgets
  are held to.

## Consequences

- **The page a person looks at is the engine's own widget**, at the window's
  scale, with no snapshot, no resample and no page surface in between.

  A windowed WebKit session no longer leaves one undecorated window per view in
  a window manager's list (ADR-064's cost note), because there are no per-view
  windows to leave.
- **`maak window` with `ANANSI_ENGINE=webkit` is the native session**;
  `ANANSI_WINDOW=1 maak demo` (the scripted double) and a Chromium session are
  unchanged: the window hosts an engine only when the session's engine is WebKit.
- **One test proves the shape end to end**, with a display and the real adapter:
  `host/crates/chrome/tests/native_engine.rs` opens `anansi-window` with
  `--engine webkit`, attaches a 640×480 pane, loads a `data:` page, requires the
  load's events to arrive pushed, types into the page's field and reads the
  value back, reads the window's pixels off a private Xvfb (the page's red
  inside the pane, the page area's dark outside it), requires `take_frame` to be
  `None`, shrinks the pane to prove the widget follows it, and loads a second
  page in the split to require each view's `accessibility_tree` export to carry
  its own heading and not the other's (a session with no accessibility bus
  prints a named skip; `dbus-run-session` is enough).

  `maak conformance-webkit` runs it beside the off-screen conformance and
  frame-backend checks; a machine with no Xvfb prints a named skip.
- **The engine crate learns one thing: where its views live.**

  `host_in_panes`, `set_pane_origin`, `show_only` and `take_events` are the
  adapter's own API (not the contract's): a pane host is a property of where the
  widget is put, not of what an engine is.

  `anansi_view::Engine` is unchanged, and so is the core.
- **`maak ci` stays browserless.**  Without `webkit-runtime` the window compiles
  the wire, the poll, the pane visibility and the refusal; only the adapter is
  behind the feature.

  Clippy and the tests run in both configurations.

## Amendment: the pane-hosted shape beyond attach and pixels (issue #47)

`v1.1.24` closes the coverage gap [#47](https://github.com/jjba23/anansi/issues/47)
named: the one session test (`host/crates/chrome/tests/native_engine.rs`, run by
`maak conformance-webkit`) now also asserts, in the pane-hosted window shape:

- `save_page(kind: "pdf")` writes a `%PDF-` file and `save_page(kind:
  "screenshot")` writes a 24-bit BMP of the 640×480 pane, while the window's own
  main loop is running;
- a `find`'s `FindChanged` event arrives pushed (one active match for the page's
  heading), and `set_zoom(2.0)` changes the pane's pixels (the zoom page's green
  square moves over a pixel that was red, and resetting to 1.0 moves it back);
- a page's microphone request is denied (`perm:NotAllowedError`) and then allowed
  through `apply_permission`, with the page seeing each answer; and a download
  report arrives as a pushed `engine-download` line, with the report's path under
  `ANANSI_DOWNLOAD_DIR` and its bytes on disk;
- a window asked for `--engine chromium`, an engine it cannot host, fails the
  open with a sentence naming the engine and the one it hosts.

What the list needed from the code was the nested pump's guard.  The adapter's
synchronous calls (`print_pdf`, `save_screenshot`, `evaluate`) pump the default
context themselves, so a window poll tick fires inside that pump while
`EngineHost` is borrowed by the call on the stack.

The timer now reads the host's busy cell through a shared `Rc<Cell<bool>>`
before borrowing the host and skips the tick when a call is on the stack, so a
print operation's nested GTK loop neither re-enters the host nor panics on a
second borrow.

The refusal sentence a window gives for an unhostable `--engine` name is also
built once (`not_hostable`) and unit-tested without a display.

No refusal remains from issue #47's list: the print path, the find and zoom
calls, the permission decision and the download report all run in the window and
are tested by the one task, `maak conformance-webkit`.

A machine with no WebKitGTK 6.0 development files skips that task by name; a
machine with WebKitGTK and no `Xvfb` prints `native_engine`'s named skip and
passes.
