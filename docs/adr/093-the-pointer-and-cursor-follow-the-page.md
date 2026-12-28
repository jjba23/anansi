# ADR-093 — the pointer lands on the pixel it points at, and pages show their cursor

- Status: accepted
- Date: 2026-12-18
- Milestone: page input (input and cursor across the three adapters)
- Related: ADR-045 (page input crosses the window), ADR-075 (WebKit video, IME and
  scale), ADR-080 (the window hosts the WebKit widget), ADR-083 (the editor client
  wire and M7-04's scale), ADR-087 (smooth scrolling is eased in the host)

## Context

Three kinds of mouse problem were visible in a real window.

**Chromium landed on the wrong pixel.**  The CEF adapter's `GetViewRect`
answered `device_size(rect, scale)` and its `GetScreenInfo` was not implemented,
so Chromium believed the view was `rect * scale` DIPs wide with a device scale
factor of one.

It laid the page out at that size, the host drew the frame scaled down into the
logical pane, and every mouse event -- which CEF takes in DIPs relative to the
view -- hit a page point half its screen position on a 2x display.

`SetViewRect` on a rescale never told Chromium the screen information changed
either.  Nothing reported the page's cursor shape, and a click's count was
always 1, so a double click could not select a word.

**Servo's points were logical, and its wheel had no position.**  The adapter
passed the contract's logical point to `WebViewPoint::Device`, which is device
pixels relative to the view, so a 2x view's click arrived at half its position.

`wheel` sent `WheelDelta` at `DevicePoint::new(0.0, 0.0)`, so an inner scroller
under the pointer could not be turned, and `scroll` evaluated `window.scrollBy`
instead of sending an input event.  The adapter never asked `libservo` for its
cursor.

**WebKit's DOM path was a press that clicked.**  A `Pressed` event dispatched
`pointerdown`, `mousedown`, `mouseup`, `pointerup` and `element.click()` all at
once; the later `Released` dispatched a second `pointerup`/`mouseup`.

Moves carried `buttons: 0` and never tracked the held button, so a drag was not
a drag.  There were no hover transitions, no focus or caret placement, no
selection on click, double click or drag, no click count, and an anchor was
activated on press.

Wheel and gesture events scrolled the window by 40 pixels per notch regardless
of the scrollable element under the pointer, the page zoom was not reflected in
`clientX` coordinates, and no cursor was reported.

In the pane host the wrapper around the `WebKitWebView` was a pointer target, so
clicks over the page could stop at the wrapper instead of reaching the page
area's controllers.

A page's CSS `cursor` is engine state, while the toolkit cursor belongs to the
window process; no engine-to-window path carried it.

## Decision

**The contract keeps logical view points and gains two small values.**

- `PointerEvent` gains `click_count: u8` (1 by default, 2 for a double click, 3
  for a triple click).  It crosses the window's `input` line only when it is not
  1, so ordinary motion stays short.

  The window takes the count from GTK's `GestureClick` press/release count.
- `anansi-view::Cursor` is a closed vocabulary whose `name()` is both the CSS keyword
  and the cursor-theme name (`pointer`, `text`, `col-resize`, `grab`, ...).
  `Engine::cursor(view)` answers the shape a page asked for, or `None`; it is a query
  beside the frame and not a protocol event because the core has no policy over it.
- The window state's pane carries an additive optional `cursor` name, and the
  window applies it under the pointer (`apply_cursor`/`refresh_cursor`) without
  waiting for another motion.

  A hosted WebKit view pushes `engine-cursor {"view":id,"cursor":…}` only when
  its shape changes, and `WindowEngine::cursor` reads the cached value.

**CEF is told the truth about its view.**

`GetViewRect` returns the contract's logical rectangle (CEF's screen DIPs);
`GetScreenInfo` answers `device_scale_factor = scale`, a 32-bit depth and the
DIP rectangle, so Chromium paints `device_size(rect, scale)` pixels and expects
pointer events in the same DIP space the contract uses.

A scale change calls `NotifyScreenInfoChanged` before the resize and
invalidation.  Click counts go to `SendMouseClickEvent`; `OnCursorChange`
records the shape.  The wheel/gesture/click arithmetic lives in an
always-compiled `pointer` module with its own tests.

**Servo receives device pixels and real wheel events.**  Pointer positions
multiply by the view's scale; wheel and scroll send `InputEvent::Wheel` with
`DeltaPixel` and the screen's sign at the last pointer position, scaling the
logical notch (100 points) and gesture points by the view's scale.

`Engine::cursor` maps `libservo`'s own `Cursor` to the contract's.  The
arithmetic has an always-compiled `input` module and tests.

**WebKit dispatches the DOM as a browser would.**

The page-side `window.__anansiInput` state remembers the hovered element, the
press and the selection anchor, and a press dispatches only
`pointerdown`/`mousedown` while the release dispatches `pointerup`/`mouseup` at
its own point and then `click` (and `dblclick` on a double click), activating
links, checkboxes/radios, labels and submit/reset buttons after the event is not
cancelled.

Moves carry the held button's `buttons` mask, fire hover transitions when the
element under the point changes and extend a selection during a drag; a press
focuses the focusable ancestor and places an input's caret at the point's
proportion of the field; click count 2 selects the word and 3 the line.

Wheel and gesture events find the scrollable ancestor under the pointer (falling
back to the document) and scroll it by the logical deltas, with Ctrl+wheel
zooming the page and Shift+wheel turning vertical notches horizontal; a notch is
100 points.

DOM coordinates are CSS pixels and are divided by the page's user zoom.  The
script answers the computed cursor under the point so one evaluation updates
both the page and `Engine::cursor`.

In a pane host, the wrapper and the pane layer have `can_target(false)` so the
page area's controllers keep receiving the pointer.

**One shared pointer value in the window.**  The controllers and the window's poll
loop share a `Pointer { hovered, cursor }` value instead of separate handles, and
the canvas keeps the last applied cursor so repeated motion with the same shape
costs no toolkit call.

## Alternatives

- **Keep logical input and scale CEF's pointers by `device_size`.**

  That hides the mismatch for mouse events but leaves Chromium's page laid out
  at the wrong CSS size and its wheel deltas in the wrong units; reporting the
  DIP rectangle and the scale factor is what the CEF headers ask for and what
  keeps CSS and input honest.
- **Report the cursor as a `ViewEvent`.**  The protocol is the core's vocabulary and
  the core has no cursor policy; a new event would need a schema version, core
  handling and fixtures for one value the host reads beside the frame.
- **Drive WebKit with synthetic `GdkEvent`s.**  GTK 4 has no `gtk_widget_event`
  and the widget is deliberately not the pointer target, so the adapter's
  contract path stays DOM dispatch.

  The DOM path can be made faithful for everything but text input selection's
  native caret dragging, which is built from caret ranges.
- **Let the WebKit widget take pointer events natively.**  That would bypass the
  host's context-menu and mouse-back/forward policy and the core's key claims for
  every pane-hosted session.
- **A larger `Cursor` enum mirroring every toolkit cursor.**  The CSS keyword set is
  the common vocabulary of the three engines and of GTK's theme names; anything
  outside it is the default arrow.

## Consequences

- **The pointer reaches the page at the pixel it points at** on scaled and
  fractional displays in all three adapters, and a click's count, drag state and
  release point are the gesture the page saw.
- **Pages can select text, focus fields, follow links, toggle controls and scroll
  inner panels** through the same input path in WebKit, and a page's CSS cursor is
  shown over the pane and cleared when the pointer leaves.
- **The window's `input` line gains optional `click_count`, its pane state gains
  optional `cursor`, and the engine-control wire gains `engine-cursor`.**

  All are additive within their versions; an older peer ignores or omits them
  and still works.
- **Nothing crosses into Lisp**: the cursor query and the click count stay on the
  host's and window's input path (ADR-045).
- **A `Cursor` name that no toolkit knows falls back to the default arrow**, and a
  page that sets a custom URL cursor shows the arrow rather than an invented bitmap.

## What this does not decide

Touchscreens as `TouchEvent`s or CEF's raw touch path (GTK's tap and drag still reach
a page as pointer events); pen pressure and tilt; click-to-focus of a pane in the
core (ADR-045's open question); hover tooltips; drag-and-drop between the page and
other applications; and a Chromium pixel-level probe for the scale fix, which stays
a named row in the M7-04 matrix until a real CEF frame check is added.
