# ADR-082 — the experimental Servo adapter is opt-in and never a release gate

- Status: accepted
- Date: 2026-12-17
- Milestone: M12 (#21, post-1.0 — pulled forward as an opt-in experiment) and M7
  (the engine feature presets)
- Related: ADR-041 (the pinned CEF distribution), ADR-042 (the engine that owns the
  thread), ADR-044 (page pixels reach the window through the page surface), ADR-064
  (the WebKit adapter and its `webkit-runtime` feature)

## Context

The engine portfolio (README.md the engine portfolio) reserves the experimental open-engine
slot for Servo: runtime-detected, version-pinned, never a release gate.  Issue #21
(M12) asks for a Servo adapter through `libservo`, honest about every gap, with the
adapter removable without touching the browser.

The tree also had no one-word way to say which engine a build carries.

Chromium is `cef-runtime` on `anansi-engine-chromium-cef`, WebKit is
`webkit-runtime` on `anansi-engine-webkit` (forwarding to `anansi-chrome` too),
and neither name says "Chromium" or "WebKit" without reading ADR-041/ADR-064; a
person wanting a CEF-only or WebKit-only or all-three build had to assemble the
feature list by hand.

Two facts shaped the Servo slice:

- **`servo` 0.9.0 is one crate with a 1,039-package lock graph** (LibWeb, LibJS,
  WebRender, Stylo, a bundled SpiderMonkey, aws-lc-rs, freetype).

  Its embedding API is young: `libservo` is `Rc`-based, driven on the thread
  that created it, and its `WebView` has no native find, no stop-loading call,
  and no print-to-PDF.
- **`servo-net` depends on `rusqlite 0.38`** (`libsqlite3-sys 0.36`), while
  `anansi-store` pinned `rusqlite 0.44` (`libsqlite3-sys 0.41`).  Cargo refuses two
  packages that both `links = "sqlite3"` in one dependency graph, even when no
  binary uses both, because the workspace resolves one graph for all members.

## Decision

**The Servo adapter is a crate behind an off-by-default feature, and it is never a
release gate.**

- `host/crates/engine-servo` (`anansi-engine-servo`) implements the view
  contract for Servo.

  Its always-compiled half is the capability audit (`capabilities.rs`),
  `UNAVAILABLE_REASON`, `unavailable_reason()` and `version()` (the pin);
  nothing compiles `libservo` unless `servo-runtime` is on.
- `servo-runtime` pulls in `servo = "=0.9.0"` with `default-features = false`
  and the smallest feature set that renders and runs a page: `aws-lc-rs`
  (rustls's TLS provider, installed once in `bootstrap`), `bundled` (user-agent
  resources and freetype), `js_jit`, `harfrust`.

  Devtools, the clipboard, multiprocess and the optional web features are left
  out; the gaps they leave are named refusals.
- **Embedding: one off-screen `WebView` per view on a software surface.**  One
  `libservo` `Servo` per process, one `SoftwareRenderingContext` per view sized
  to the view's device pixels, and a `WebViewBuilder` per view.

  The adapter owns the renderer the way the other adapters do (invariant 1):
  events come from a `WebViewDelegate` (URL, title, load status, new frame,
  crash), `evaluate` waits on the callback while pumping `spin_event_loop`, zoom
  is `set_page_zoom`, input is `notify_input_event` (pointer, wheel, keyboard,
  composition), text is an input-method commit (libservo's
  `InputEvent::EditingAction` carries only clipboard actions), a frame is
  `WebView::paint` + `read_to_image` converted from straight RGBA to the
  contract's premultiplied BGRA, and `save_screenshot` writes that bitmap as a
  24-bit BMP.
- **The WebView's own `about:blank` load settles in `attach`.**
  `WebViewBuilder` always queues one; a `load` sent while it is in flight can be
  lost.

  `attach` spins with the delegate's events suppressed until the blank reports
  complete, then takes the core's navigations.
- **What is honest about the gaps.**

  The engine capability matrix's Servo column and `EngineCapabilities` answer
  the measured truth: navigate, reload, URL/title/load events, zoom, evaluate,
  forwarded input, frames, create/destroy and screenshot are `yes`;
  navigate/reload/stop/back/forward, find and print/PDF/screenshot are
  `negotiated` (back/forward are the visit tree, `libservo` 0.9 has no stop and
  no native find, and the host's content-script find counts through evaluate; a
  BMP screenshot works and there is no PDF writer); evaluate/preload, inject CSS
  (`document.adoptedStyleSheets` is absent in libservo 0.9, which is how the
  host's content script inserts a sheet), request rules, downloads, permissions,
  cookies/ storage/proxy, devtools and the accessibility tree are `no` with
  their reasons.

  `stop`, `find`, `set_proxy`, `clear_storage`, a non-empty preload set,
  devtools and the accessibility export refuse with the capability's name.
- **Experimental, on every report and on first use.**

  `--engines` marks Servo `experimental: true` (and no other engine); `--doctor`
  carries a `servo` object with `experimental: true`, the pin and the adapter's
  absence/version; the host prints one sentence on the session that first uses
  Servo naming the engine as experimental and never a release gate.

  `maak ci` does not enable the feature, and the CI `Servo` job is
  `continue-on-error: true` and runs `maak servo-probe` (the adapter's own
  evidence, also available as `maak servo-probe` locally).
- **Engine presets: one word each.**  `anansi-host` gains feature presets over
  its three runtime features: `chromium` (= `cef-runtime`), `webkit` (=
  `webkit-runtime`), `servo` (= `servo-runtime`) and `all-engines` (all three).

  The defaults are still no engine at all, so the gate and a distribution
  package link none; `maak build-chromium`, `maak build-webkit`,
  `maak build-servo` and `maak build-all-engines` build the workspace with one
  preset and name the missing prerequisite (a CEF root, `webkitgtk-6.0.pc`)
  before cargo starts.
- **One SQLite for the workspace.**  `anansi-store`'s `rusqlite` pin moves from 0.44
  to 0.38 so `servo-net` and the index share one `libsqlite3-sys`; the store's SQL
  and its tests are unchanged by the move.
- **Exit ramp.**  If `libservo`'s embedding API stabilises, the adapter is
  promoted (multiprocess, devtools and native find become the next slice); if it
  does not, it stays a lab engine and `--engines` says so.

  Removing `engine-servo` and its feature leaves the browser, the core and the
  gate intact.

## Alternatives rejected

- **A helper process with an engine-control wire.**

  It is the crash-boundary shape M12-01 mentions, and it is the right promotion
  when Servo stops being experimental; for the first slice it would add a second
  wire and a process model before anything needs the boundary, and the existing
  off-screen surface already carries frames (ADR-044).
- **Enabling `servo-runtime` by default or making it a conformance gate.**
  Servo fails capabilities the required engines pass; a gate that depended on it
  would either fail the branch or make the capability matrix a lie.

  It is opt-in, marked experimental and non-blocking by construction.
- **Putting the Servo crate outside the workspace to dodge the SQLite link
  conflict.**

  A path dependency still enters the workspace graph when enabled, and a
  separate project would mean a second lockfile and a second build command for
  one optional engine; aligning `rusqlite` keeps one lock and one build.
- **Using `libservo`'s `take_screenshot` for frames.**

  It is a screenshot API that waits for a fully settled page and timed out on a
  simple `data:` page in the probe; the software rendering context's `paint` +
  `read_to_image` is the frame path the contract needs and the BMP writer is the
  screenshot.
- **Pretending `inject CSS` works through `evaluate`.**  The host's content script
  inserts an adopted stylesheet (chosen to survive strict CSP); libservo 0.9 has no
  `document.adoptedStyleSheets`, so the row is `no` rather than a silent miss.

## Consequences

- A CEF-only, WebKit-only, Servo-only or all-three build is one cargo feature or one
  `maak` task away; the default build still links no engine.
- `maak ci` stays browserless and libservo-free; the `Servo` CI job is informative
  and non-blocking, and `maak servo-probe` passes all its checks against libservo
  0.9.0 on a machine with no display.
- `servo-probe` is the audit's evidence: attach, load started/finished, URL, title,
  evaluate, zoom (layout shrinks and restores), a frame with more than one colour, a
  typed key, committed text, a pointer click, a 24-bit screenshot BMP, and the named
  refusals of stop and document-start preload.
- The dependency graph includes Servo's crates only when `servo-runtime` is on; the
  lockfile names them, the gate does not build them.
