# ADR-075 — WebKit's video, IME and fractional scale are probed, and their limits named

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#41, M9-10; the first half of the verification, parked with the
  rest noted below)
- Related: ADR-064 (the WebKit adapter is an in-process GTK view), ADR-045 (page
  input crosses the window), ADR-072 (the WebKit budgets)

## Context

M9's exit criteria say "Load, type, scroll, video, find, zoom, print, download
and a permission prompt work through the same commands as Chromium; IME,
fractional scaling and DMA-BUF are verified".

Three of those claims had no WebKit-side check when v0.51.0 shipped: video (the
capability is `negotiated` because WebKitGTK plays through the system's
GStreamer pipelines), IME (the adapter accepts `Commit` through `InsertText` and
ignores `Preedit`/`Cancelled`, and the chrome window had no `GtkIMContext`), and
fractional scaling (the snapshot is resampled to `device_size(rect, scale)`,
which was exercised at 1.0 and 2.0 but never with a click at a fractional
scale).

What this machine's pinned Guix shell actually holds decided what could be
proven here:

- `WebKitWebDriver` and MiniBrowser work with a display (a session navigated,
  evaluated, found an element, typed into it and returned a PNG screenshot), so
  the absence of GStreamer plugins is a property of the shell's WebKitGTK and not
  of the driver.
- `video.canPlayType('video/webm; codecs="vp8"')` answers the empty string in
  this WebKitGTK: the store has GStreamer 1.28.9 and its base/bad plugins, but no
  `libgstmatroska.so` or `libgstvpx.so` (the good plugins), and a page that names
  a WebM source **crashes the Web Process** rather than playing or reporting an
  error (measured through MiniBrowser: `GStreamer element appsink not found`,
  `WebProcess CRASHED`).

## Decision

- **The probe asks before it plays.**

  `webkit-probe` navigates to a page with no video source, evaluates
  `document.createElement('video').canPlayType('video/webm; codecs="vp8"')`, and
  when the answer is empty prints a named skip naming GStreamer's matroska and
  vpx plugins and keeps `EngineCapability::Video` `negotiated` — it does not
  load a page whose `<video src>` would take the web process down on this
  machine.

  On a WebKitGTK with the plugins the check loads the generated VP8 WebM (the
  same fixture `maak cef` generates) and requires `readyState` 4 and an
  advancing `currentTime`.

  `maak webkit-probe` generates the fixture with `ffmpeg` and passes it in
  `ANANSI_VIDEO`.
- **An IME commit is checked at the adapter, and a pre-edit is named.**

  The probe focuses a field and calls `ime(Commit("にほん"))` and requires the
  field to hold the committed text; a following `Preedit` and `Cancelled` must
  leave it unchanged.

  That second requirement is the named limitation: the adapter does not draw an
  uncommitted composition in the page (it is not the GTK widget whose input
  method context owns one), and `InsertText` is how a commit lands.
- **Fractional scaling is checked for the frame size and the hit test.**

  A second view attaches at 800×600, scale 1.25, loads a page with a button at a
  known logical point, and requires a frame and resampled bitmap of exactly
  `device_size(rect, scale)` (1000×750); a click at that logical point must
  still reach the button (`document.title` becomes `clicked`); a resize to
  640×480 at scale 1.5 must deliver a 960×720 frame.

  The named limitation is the sharpness: the page is rendered at the widget's
  logical size (the Xvfb GTK scale is 1) and `texture_to_bitmap` resamples it up
  to the device size, so a fractional scale upscales the snapshot and blurs it —
  the same class of named bug the Chromium arm of the M7-04 matrix carries.
- **The storage probe waits for its origin's Cache API write.**

  The check's page now sets a `ready` marker after `cache.put` resolves and the
  probe waits for it before clearing, so a stale cache profile from an earlier
  run cannot make the second clear look non-empty (`data_name_matches_origin`
  matches the host name across origins on one machine).

## What is parked

The rest of M9-10, recorded in #41 rather than half-built here:

- the chrome window's `GtkIMContext` producer (`IMMulticontext` on the key
  controller, commit and pre-edit events on the pipe; the `page_input` wire and
  the Chromium adapter already carry all three);
- drawing a pre-edit in a WebKit page (no WebKitGTK API does it from outside the
  widget);
- the bounded attach/destroy churn soak (the navigation soak of `webkit.json`
  and its 15% threshold already exist from M9-09);
- the two decisions that follow the measurements: the off-screen view (#36) and
  `webkit-webdriver` (#40).

## Consequences

- Three M9-10 claims are now checks or named limitations, each in `webkit-probe`
  and in `docs/quality.md`'s M7-04 matrix; the video check skips by name rather
  than crashing the web process on a WebKitGTK without the GStreamer good
  plugins.
- The pinned Guix shell's plugin gap is recorded (video stays `negotiated`, not
  `yes`); adding `gst-plugins-good` to `manifest.scm` is follow-up packaging work,
  not an adapter change.
- The probe's remaining two failures on this machine are environment, not code:
  no AT-SPI accessibility bus and no audio capture device (the permission check's
  `getUserMedia` answers `OverconstrainedError` before the permission step).

## What this does not decide

The window's input-method producer or the pre-edit rendering above; whether the
snapshot should be rendered at the device scale instead of resampled (that is
#36's native-widget question as much as a scale one); or any Chromium row.
