# ADR-064 — the WebKit adapter is an in-process GTK view, off-screen in a minimized window

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (M9-01's spike, and 0.43.0's first slice)
- Related: ADR-034 (view backend default), ADR-042 (the CEF thread owns the main
  loop), ADR-043 (the window is a process), ADR-044 (page pixels in the window),
  ADR-058 (the engine's version is probed before it loads), ADR-059 (content
  rules are applied after a load)

## Context

M9 is "WebKit on Linux", the release line's 1.1.0.  Section 3.6 has had a WebKit
column since the matrix was written, but it was a *target*: this tree had no
WebKit adapter, so `--capabilities` printed WebKit absent with a sentence
(ADR-058's amendment applied the rule to the whole table) and the column was a
claim about an engine the build could not drive.  The first slice of M9 is an
adapter that answers the column, and `anansi_engine_webkit` implements
`anansi_view::Engine` over WebKitGTK 6.0.

Four facts constrain where such an adapter can live and how it behaves.

- **WebKitGTK 6.0 is GTK 4, and GTK 4 wants the process's main thread and its
  default GLib main context.**  That is the same requirement that put the window
  in a process of its own (ADR-043) and the reason CEF has its own thread rule
  (ADR-042).  A WebKitWebView is a GTK widget; it cannot be created on an
  arbitrary worker without the toolkit's thread checks failing, and the default
  context has to be iterated where GTK was initialised.
- **WebKitGTK has no external message pump.**  CEF asks the host to call
  `do_message_loop_work`; WebKit is driven by a GLib loop it shares with GTK.
  A host that already runs a current-thread tokio runtime (ADR-042) has to say
  what turns that loop instead.
- **WebKitGTK is a distribution's library, not a pinned artefact we fetch.**
  `webkitgtk-6.0.pc` is present or it is not, and the gate must not require it:
  `maak ci` needs no WebKit, precisely as it needs no CEF (ADR-041).
- **The host is engine-agnostic about pixels.**  ADR-044 put the engine's
  premultiplied BGRA frames in the chromium adapter's own `Bitmap`; a second
  adapter with the same output shape would either copy that type or duplicate it.

## Options

1. **A WebKit helper process with a control socket** (what Section 6.3 and
   `docs/repository.org` originally sketched: `webkit-helper/`, a helper protocol
   with its own version).  It would give a crash boundary and keep WebKit out of
   the host's thread, but it adds a wire, a supervision path and a second
   process model before there is a second implementation that needs one.  The
   window is already the process that proves GTK can be kept out of CEF's way
   (ADR-043); paying the same cost twice, for an engine that needs no message
   pump, buys nothing in this slice.
2. **An in-process GTK 4 WebKitWebView owned by the host on its main thread.**
   One WebView per view, each in a fixed-size, undecorated, minimized window so
   the GTK surface exists off-screen and is not in the user's face; the host
   pumps the default GLib context from its frame clock.  Frames reach the window
   through the path that already exists (ADR-044).
3. **Embed the widget in the chrome window process.**  It is the natural end
   state for `native`, and it is a much larger change: the window is another
   process (ADR-043), so a widget would have to be handed across it, which is a
   cross-process widget transfer and its own decision.
4. **`WebKitWebDriver` for everything.**  Section 6.3 already says why not: the
   driver exposes a subset (no content blockers, no native permission or download
   policy, no inspector control) and would put a second browser stack between the
   host and the page.  It stays what it is for, CI and headless runs, if it is
   ever needed.

## Decision

**Option 2 for this slice, option 3 explicitly deferred.**

- **A crate of its own.**  `host/crates/engine-webkit`, package
  `anansi-engine-webkit`, crate name `anansi_engine_webkit`, implements
  `anansi_view::Engine` over WebKitGTK 6.0 through the `webkit6` 0.6.1 bindings
  on GTK 4.  It is a library crate with a probe binary, like the chromium
  adapter's.
- **A feature gates the runtime, exactly like `cef-runtime`.**  `webkit-runtime`
  is off by default: without it the crate still compiles and exposes its
  capabilities and its availability with a named reason (the feature), and
  `maak ci` needs no WebKitGTK.  With it, the real adapter is compiled and the
  distribution's library is what availability also asks about.
- **One WebView per view, in a fixed-size, undecorated, minimized GTK window.**
  The window exists so the GTK surface is mapped (the spike's first finding
  below) and is minimized and undecorated so that surface is not in the user's
  face.  It is not the browser window: the browser window is still
  `anansi-window` (ADR-043), and the page reaches it on the page surface.
- **The host turns the loop itself.**  A current-thread tokio runtime, as
  ADR-042 chose for Chromium, and the default GLib main context pumped from the
  host's frame clock and from the engine calls that need progress.  There is no
  CEF-style external message pump to call.
- **Frames come from a snapshot.**  `webkit_web_view_get_snapshot` answers a
  `GdkTexture` in `B8g8r8a8Premultiplied`; the adapter downloads it to
  premultiplied BGRA and resamples it to the contract's
  `device_size(rect, scale)`.  From there it is the *existing* path: the host
  writes the frame into the view's page surface and the window composites it
  (ADR-044).
- **The sandbox stays on.**  WebKitGTK's bubblewrap sandbox is never disabled;
  `WEBKIT_DISABLE_SANDBOX` is not set by this tree anywhere.  A distribution
  whose sandbox cannot run is reported unavailable, not papered over.
- **An ephemeral `NetworkSession` per view.**  Each view gets its own session,
  so a per-view proxy (`WebKitNetworkProxySettings`) and per-view cookies and
  storage are the engine's own facilities rather than a shared jar with a
  filter in front of it.  `ANANSI_CACHE_DIR` is honoured as the data directory
  when the session is not ephemeral.
- **`Bitmap` moves to the seam it is part of.**  `Bitmap` and `BitmapError`
  leave `anansi-engine-chromium-cef` for `anansi-view` (premultiplied BGRA
  being what the engine contract's frames *are*), and the chromium crate
  re-exports them so nothing that named them breaks.  The host is then
  engine-agnostic about engine pixels.
- **The host knows WebKit as a name, not as a branch.**  `anansi-host` grows a
  `webkit-runtime` feature that forwards to
  `anansi-engine-webkit/webkit-runtime`, an `Engines::WebKit` arm,
  `ANANSI_ENGINE=webkit`, and `--engines`, `--doctor` and `--capabilities`
  report WebKit's availability from the build feature plus the library.  The
  capability table's WebKit rows are the adapter's own audit, compiled in with
  or without the feature -- the same shape Chromium's rows have, so the report
  can print them from a browserless build.  With the feature off WebKit is
  absent with a sentence naming the feature.
- **The widget does not go into the chrome window yet.**  This slice is the
  host-side off-screen view and the page surface; embedding a native WebKit
  widget in the window process is follow-up work and, per option 3, a decision
  of its own.

The adapter's answers to Section 3.6's rows, which is the honest part of this
record:

| Row | WebKit | Why |
|-----+--------+-----|
| create/destroy view | yes | a WebView in its own GTK window |
| navigate/reload/stop/back/forward | negotiated | back and forward are the core's visit tree, as for Chromium |
| URL/title/load events | yes | WebKit's own signals |
| evaluate script, preload scripts | no | `evaluate` works; a document-start content rule is refused by name by the host (ADR-059) and there is no preload-script call yet |
| inject CSS | yes | the host's content rule is applied by an `evaluate` script that appends a style element; the probe reads the changed computed colour back |
| find with match count | yes | `WebKitFindController`'s search and `found-text`, which counts |
| zoom / viewport / device scale | yes | `set_zoom_level` |
| request blocking / header rewrite | negotiated | block rules are applied through `WebKitUserContentManager`/`WebKitUserContentFilter`; upgrade, redirect and header rewrite are refused by name |
| downloads | yes | the session's download-started signal and `WebKitDownload`'s decide-destination, received-data, finished and failed; the probe downloads a real attachment and reads the bytes back |
| permissions | negotiated | a request is queued and resolved by `apply_permission`, but no real permission prompt is tested in this slice |
| cookies / clear storage / proxy | yes | `WebKitCookieManager`, `WebKitWebsiteDataManager`'s per-origin removal, and the per-view session's proxy |
| print / PDF / screenshot | negotiated | the snapshot writes a 24-bit BMP; PDF needs WebKit's print dialog and this adapter has no headless PDF writer |
| devtools | no | no inspector window is hosted |
| accessibility tree | no | not exported yet |

`EngineCapabilities` answers `Video` and `Permissions` as negotiated (GStreamer's
codecs are the system's, not ours, and the permission prompt has no test yet) and
*yes* to every other view-seam capability except accessibility and devtools, which
are `no`.

## Spike findings

The M9-01 spike ran the adapter's pieces against the machine's WebKitGTK 6.0
before any of the above was written.  These are what it measured, and each
looked like something else first.

1. **A snapshot needs a mapped, realized surface.**  An unmapped window's
   WebView loads, evaluates script and reports its title and URL, and
   `webkit_web_view_get_snapshot` fails.  That is why a view is a fixed-size
   child in a GTK window that is realized and minimized, rather than a widget
   with no toplevel: the widget must have a surface, and the window must not be
   on screen.
2. **The snapshot is a `GdkTexture` in `B8g8r8a8Premultiplied`.**  That is not
   the contract's layout by accident -- premultiplied BGRA is what the page
   surface already holds (ADR-044) -- so the adapter downloads it, resamples to
   `device_size(rect, scale)` and hands it to the same writer.
3. **`load-failed` returning `true` does not mean "the load was handled".**
   WebKit then reports `Started`, then `load-failed`, then `Finished` *with an
   empty URI*.  The trailing empty-URI `Finished` looks like a successful load
   of nothing.  The adapter reports `Failed` by name and ignores the empty-URI
   `Finished` that follows its own failure.
4. **`stop_loading` yields `Finished` with an empty URI too.**  The same shape,
   for a different reason: a stopped load has no URL to report.  The adapter
   answers the terminal load event the contract promises and does not read the
   empty URI as the page's address.
5. **`WebKitFindController::count_matches` with a maximum of 0 answers
   `G_MAXUINT`.**  Zero reads as "no limit" to a C API and as a number to a Rust
   one.  The adapter takes the count from `search`/`found-text`, which reports
   the real number of matches.
6. **`InsertText` is the editing command that types.**  The spike's input check
   focuses a field and types into it with the `InsertText` editing command, and
   reads the value back -- the same proof the Chromium probe makes.
7. **The `create` signal carries the new-tab URL.**  A page that asks for a new
   tab arrives as WebKit's `create` signal, and the signal names the URL the new
   tab wants -- the same fact CEF's `on_before_popup` gave the host's popup path.
   Every run of the spike had the sandbox on: bubblewrap enabled, and
   `WEBKIT_DISABLE_SANDBOX` unset, as everywhere else in this tree.

## Consequences

- **WebKit has rows in `--capabilities` from a build that has no WebKitGTK.**
  The adapter's capability audit is always compiled, like Chromium's, so the
  WebKit column is the adapter's declaration and `available` is the runtime
  probe.  The two are separate fields for the reason they always were.
- **`maak ci` still needs no engine.**  `webkit-runtime` is off by default;
  GTK 4.18's development files are still needed to build the tree, and
  WebKitGTK 6.0's are optional.  `maak conformance-webkit` names its skip when
  `webkitgtk-6.0.pc` is absent, exactly as `maak conformance-chromium` does for
  a missing distribution.
- **A second engine made the seam say what it means.**  `Bitmap` in
  `anansi-view` is the visible half: the engine contract's frames are
  premultiplied BGRA whoever produced them.  The chromium crate re-exports the
  two names, so the move cost no caller a change.
- **The gaps are named, not implied.**  No document-start shim, no header
  rewrite, no headless PDF, no devtools, no accessibility tree and no native
  widget in the chrome window are all refusals with a reason and a sentence in
  the report -- not silent no-ops, and not rows that say yes.
- **The minimized window is a host-side detail, and it is visible to a window
  manager.**  A user who lists windows may see one undecorated entry per view.
  That is the cost of a mapped GTK surface, and the alternative (option 3) is
  the follow-up that removes it.
- **Availability is two questions and two answers.**  The feature says whether
  this binary carries the adapter; the library says whether this machine can run
  it.  A build with the feature and no library is unavailable with the
  library's reason, and a build without the feature is unavailable with the
  feature's name -- the same sentences Chromium prints (ADR-058).
- **Nothing about CEF changes.**  The chromium adapter's thread rule, its
  distribution and its rows are untouched; the two adapters share the seam, the
  page surface and the pixel type, and nothing else.

## What this does not decide

Embedding a native WebKitGTK widget in the chrome window process (option 3),
the macOS WKWebView adapter (M10), any WebKit helper protocol (option 1, should a
crash boundary ever be worth a wire), a headless PDF writer, a document-start
preload path, and WebKit's budgets on Linux (Section 7, M9's own gate).  Those
are tasks and later decisions.
