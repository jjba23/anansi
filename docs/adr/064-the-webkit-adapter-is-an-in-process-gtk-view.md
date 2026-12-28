# ADR-064 — the WebKit adapter is an in-process GTK view, off-screen in a minimized window

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (M9-01's spike, and 0.43.0's first slice)
- Related: ADR-034 (view backend default), ADR-042 (the CEF thread owns the main
  loop), ADR-043 (the window is a process), ADR-044 (page pixels in the window),
  ADR-058 (the engine's version is probed before it loads), ADR-059 (content
  rules are applied after a load), ADR-065 (the engine runs document-start
  preloads)

## Context

M9 is "WebKit on Linux", the release line's 1.1.0.  The engine capability matrix
has had a WebKit column since the matrix was written, but it was a *target*:
this tree had no WebKit adapter, so `--capabilities` printed WebKit absent with
a sentence (ADR-058's amendment applied the rule to the whole table) and the
column was a claim about an engine the build could not drive.

The first slice of M9 is an adapter that answers the column, and
`anansi_engine_webkit` implements `anansi_view::Engine` over WebKitGTK 6.0.

Four facts constrain where such an adapter can live and how it behaves.

- **WebKitGTK 6.0 is GTK 4, and GTK 4 wants the process's main thread and its
  default GLib main context.**

  That is the same requirement that put the window in a process of its own
  (ADR-043) and the reason CEF has its own thread rule (ADR-042).

  A WebKitWebView is a GTK widget; it cannot be created on an arbitrary worker
  without the toolkit's thread checks failing, and the default context has to be
  iterated where GTK was initialised.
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

1. **A WebKit helper process with a control socket** (what WebKit and
   `docs/repository.md` originally sketched: `webkit-helper/`, a helper protocol
   with its own version).

   It would give a crash boundary and keep WebKit out of the host's thread, but
   it adds a wire, a supervision path and a second process model before there is
   a second implementation that needs one.

   The window is already the process that proves GTK can be kept out of CEF's
   way (ADR-043); paying the same cost twice, for an engine that needs no
   message pump, buys nothing in this slice.
2. **An in-process GTK 4 WebKitWebView owned by the host on its main thread.**

   One WebView per view, each in a fixed-size, undecorated, minimized window so
   the GTK surface exists off-screen and is not in the user's face; the host
   pumps the default GLib context from its frame clock.

   Frames reach the window through the path that already exists (ADR-044).
3. **Embed the widget in the chrome window process.**

   It is the natural end state for `native`, and it is a much larger change: the
   window is another process (ADR-043), so a widget would have to be handed
   across it, which is a cross-process widget transfer and its own decision.
4. **`WebKitWebDriver` for everything.**

   WebKit already says why not: the driver exposes a subset (no content
   blockers, no native permission or download policy, no inspector control) and
   would put a second browser stack between the host and the page.

   It stays what it is for, CI and headless runs, if it is ever needed.

## Decision

**Option 2 for this slice, option 3 explicitly deferred.**

- **A crate of its own.**

  `host/crates/engine-webkit`, package `anansi-engine-webkit`, crate name
  `anansi_engine_webkit`, implements `anansi_view::Engine` over WebKitGTK 6.0
  through the `webkit6` 0.6.1 bindings on GTK 4.  It is a library crate with a
  probe binary, like the chromium adapter's.
- **A feature gates the runtime, exactly like `cef-runtime`.**

  `webkit-runtime` is off by default: without it the crate still compiles and
  exposes its capabilities and its availability with a named reason (the
  feature), and `maak ci` needs no WebKitGTK.

  With it, the real adapter is compiled and the distribution's library is what
  availability also asks about.
- **One WebView per view, in a fixed-size, undecorated, minimized GTK window.**
  The window exists so the GTK surface is mapped (the spike's first finding
  below) and is minimized and undecorated so that surface is not in the user's
  face.

  It is not the browser window: the browser window is still `anansi-window`
  (ADR-043), and the page reaches it on the page surface.
- **The host turns the loop itself.**  A current-thread tokio runtime, as
  ADR-042 chose for Chromium, and the default GLib main context pumped from the
  host's frame clock and from the engine calls that need progress.

  There is no CEF-style external message pump to call.
- **Frames come from a snapshot.**

  `webkit_web_view_get_snapshot` answers a `GdkTexture` in
  `B8g8r8a8Premultiplied`; the adapter downloads it to premultiplied BGRA and
  resamples it to the contract's `device_size(rect, scale)`.

  From there it is the *existing* path: the host writes the frame into the
  view's page surface and the window composites it (ADR-044).
- **The sandbox stays on.**  WebKitGTK's bubblewrap sandbox is never disabled;
  `WEBKIT_DISABLE_SANDBOX` is not set by this tree anywhere.

  A distribution whose sandbox cannot run is reported unavailable, not papered
  over.
- **An ephemeral `NetworkSession` per view.**

  Each view gets its own session, so a per-view proxy
  (`WebKitNetworkProxySettings`) and per-view cookies and storage are the
  engine's own facilities rather than a shared jar with a filter in front of it.

  `ANANSI_CACHE_DIR` is honoured as the data directory when the session is not
  ephemeral.
- **`Bitmap` moves to the seam it is part of.**

  `Bitmap` and `BitmapError` leave `anansi-engine-chromium-cef` for
  `anansi-view` (premultiplied BGRA being what the engine contract's frames
  *are*), and the chromium crate re-exports them so nothing that named them
  breaks.

  The host is then engine-agnostic about engine pixels.
- **The host knows WebKit as a name, not as a branch.**

  `anansi-host` grows a `webkit-runtime` feature that forwards to
  `anansi-engine-webkit/webkit-runtime`, an `Engines::WebKit` arm,
  `ANANSI_ENGINE=webkit`, and `--engines`, `--doctor` and `--capabilities`
  report WebKit's availability from the build feature plus the library.

  The capability table's WebKit rows are the adapter's own audit, compiled in
  with or without the feature -- the same shape Chromium's rows have, so the
  report can print them from a browserless build.

  With the feature off WebKit is absent with a sentence naming the feature.
- **The widget does not go into the chrome window yet.**

  This slice is the host-side off-screen view and the page surface; embedding a
  native WebKit widget in the window process is follow-up work and, per option
  3, a decision of its own.

The adapter's answers to the engine capability matrix's rows, which is the honest part of this
record:

| Row | WebKit | Why |
|-----+--------+-----|
| create/destroy view | yes | a WebView in its own GTK window |
| navigate/reload/stop/back/forward | negotiated | back and forward are the core's visit tree, as for Chromium |
| URL/title/load events | yes | WebKit's own signals |
| evaluate script, preload scripts | yes | `evaluate` works, and a document-start preload is a `WebKitUserScript` added at `Start` to the view's `WebKitUserContentManager` (ADR-065); the probe proves the preload ran before the page's inline script |
| inject CSS | yes | the host's content rule is applied by an `evaluate` script that appends a style element; the probe reads the changed computed colour back |
| find with match count | yes | `WebKitFindController`'s search and `found-text`, which counts |
| zoom / viewport / device scale | yes | `set_zoom_level` |
| request blocking / header rewrite | negotiated | block rules go through `WebKitUserContentManager`/`WebKitUserContentFilter` and match the host a rule names, subresources included; the content blocker's `make-https` and `modify-headers` are parsed by WebKitGTK 2.50.3 and not applied, so upgrade, redirect and header rewrite are refused by name (ADR-068) |
| downloads | yes | the session's download-started signal and `WebKitDownload`'s decide-destination, received-data, finished and failed; the probe downloads a real attachment and reads the bytes back |
| permissions | yes | a `permission-request` queues a `WebKitPermissionRequest` and `apply_permission` resolves it; the probe loads a `getUserMedia({audio:true})` page on two local origins, denies it with `NotAllowedError` and then lets it past the permission step |
| cookies / clear storage / proxy | yes | `WebKitCookieManager`, `WebKitWebsiteDataManager`'s per-origin removal, and the per-view session's proxy |
| print / PDF / screenshot | yes | the snapshot writes a 24-bit BMP and `print_pdf` drives `WebKitPrintOperation::print()` to GTK's "Print to File" backend for a headless PDF (ADR-066) |
| devtools | yes | developer extras are enabled and `open_devtools` calls `WebKitWebInspector::show()`, which needs WebKit to create an inspector view; the probe opens it and requires that view |
| accessibility tree | yes | read from the session's AT-SPI bus, where WebKit publishes the page: the window's nodes are served by this process and the page's by the web content process, and the probe requires a heading, a link and a button by role and name (ADR-067) |

`EngineCapabilities` answers `Video` as negotiated (GStreamer's codecs are the
system's, not ours) and *yes* to every other view-seam capability, the
accessibility tree included since v0.46.0 (ADR-067).

Print/PDF/screenshot and request blocking are the engine capability matrix and
not `EngineCapabilities`; print is `yes` since v0.45.0 (ADR-066) and request
blocking stays `negotiated`, for the reason its row gives.

## Spike findings

The M9-01 spike ran the adapter's pieces against the machine's WebKitGTK 6.0
before any of the above was written.  These are what it measured, and each
looked like something else first.

1. **A snapshot needs a mapped, realized surface.**  An unmapped window's
   WebView loads, evaluates script and reports its title and URL, and
   `webkit_web_view_get_snapshot` fails.

   That is why a view is a fixed-size child in a GTK window that is realized and
   minimized, rather than a widget with no toplevel: the widget must have a
   surface, and the window must not be on screen.
2. **The snapshot is a `GdkTexture` in `B8g8r8a8Premultiplied`.**

   That is not the contract's layout by accident -- premultiplied BGRA is what
   the page surface already holds (ADR-044) -- so the adapter downloads it,
   resamples to `device_size(rect, scale)` and hands it to the same writer.
3. **`load-failed` returning `true` does not mean "the load was handled".**
   WebKit then reports `Started`, then `load-failed`, then `Finished` *with an
   empty URI*.

   The trailing empty-URI `Finished` looks like a successful load of nothing.
   The adapter reports `Failed` by name and ignores the empty-URI `Finished`
   that follows its own failure.
4. **`stop_loading` yields `Finished` with an empty URI too.**  The same shape,
   for a different reason: a stopped load has no URL to report.

   The adapter answers the terminal load event the contract promises and does
   not read the empty URI as the page's address.
5. **`WebKitFindController::count_matches` with a maximum of 0 answers
   `G_MAXUINT`.**  Zero reads as "no limit" to a C API and as a number to a Rust
   one.

   The adapter takes the count from `search`/`found-text`, which reports the
   real number of matches.
6. **`InsertText` is the editing command that types.**  The spike's input check
   focuses a field and types into it with the `InsertText` editing command, and
   reads the value back -- the same proof the Chromium probe makes.
7. **The `create` signal carries the new-tab URL.**  A page that asks for a new
   tab arrives as WebKit's `create` signal, and the signal names the URL the new
   tab wants -- the same fact CEF's `on_before_popup` gave the host's popup
   path.

   Every run of the spike had the sandbox on: bubblewrap enabled, and
   `WEBKIT_DISABLE_SANDBOX` unset, as everywhere else in this tree.

## Consequences

- **WebKit has rows in `--capabilities` from a build that has no WebKitGTK.**
  The adapter's capability audit is always compiled, like Chromium's, so the
  WebKit column is the adapter's declaration and `available` is the runtime
  probe.

  The two are separate fields for the reason they always were.
- **`maak ci` still needs no engine.**  `webkit-runtime` is off by default; GTK
  4.18's development files are still needed to build the tree, and WebKitGTK
  6.0's are optional.

  `maak conformance-webkit` names its skip when `webkitgtk-6.0.pc` is absent,
  exactly as `maak conformance-chromium` does for a missing distribution.
- **A second engine made the seam say what it means.**  `Bitmap` in
  `anansi-view` is the visible half: the engine contract's frames are
  premultiplied BGRA whoever produced them.

  The chromium crate re-exports the two names, so the move cost no caller a
  change.
- **The gaps are named, not implied.**

  At the time of this decision no document-start shim, no header rewrite, no
  headless PDF, no devtools, no accessibility tree and no native widget in the
  chrome window were refusals with a reason and a sentence in the report -- not
  silent no-ops, and not rows that say yes.

  Devtools, document-start preloads, the headless PDF and the accessibility tree
  are no longer gaps: the updates below are where they closed.
- **The minimized window is a host-side detail, and it is visible to a window
  manager.**  A user who lists windows may see one undecorated entry per view.

  That is the cost of a mapped GTK surface, and the alternative (option 3) is
  the follow-up that removes it.
- **Availability is two questions and two answers.**  The feature says whether
  this binary carries the adapter; the library says whether this machine can run
  it.

  A build with the feature and no library is unavailable with the library's
  reason, and a build without the feature is unavailable with the feature's name
  -- the same sentences Chromium prints (ADR-058).
- **Nothing about CEF changes.**  The chromium adapter's thread rule, its
  distribution and its rows are untouched; the two adapters share the seam, the
  page surface and the pixel type, and nothing else.

## What this does not decide

Embedding a native WebKitGTK widget in the chrome window process (option 3), the
macOS WKWebView adapter (M10), any WebKit helper protocol (option 1, should a
crash boundary ever be worth a wire), and WebKit's budgets on Linux (the
performance chapter, M9's own gate).  Those are tasks and later decisions.

The document-start preload path asked about here is ADR-065's decision
(v0.44.0), and the headless PDF writer is ADR-066's (v0.45.0).

## Update 2026-12-15: v0.44.0 closes the first gaps

The rows above were written for the slice that shipped in v0.43.0, and the
sentence that followed them named its gaps.  v0.44.0 keeps M9 going and closes
the first of them: devtools and permissions stop being `no` and `negotiated`, a
fifteenth engine capability makes a document-start preload a real path instead
of a refusal, download cancellation gets its check, and the WebKitGTK the
machine holds gets a version report.

Each one is recorded here because the table and the paragraph above had to
change with it.

**Devtools on WebKit is `yes`.**  The adapter enables WebKit's developer extras
on every view, and `open_devtools(view)` calls `WebKitWebInspector::show()`.

The call needs WebKit to create an inspector view, so the adapter holds the
`WebViewBase` wrapper alive while it checks for one: a `show()` that answers
nothing is a refusal, not a success.

The probe has a check of its own -- "the Web Inspector opens and creates an
inspector view" -- and `EngineCapability::Devtools` is `yes` for WebKit.

Chromium's devtools row is still `no` and its capability is still `no`: nothing
about CEF changed in this release, and the `anansi-host` refusal for
`M-x devtools` on Chromium is the one v0.43.0 had.

**Permissions on WebKit is `yes`, and it used to be `negotiated`.**  The row
said negotiated because nothing proved a request was resolved; v0.44.0 proves
it.

The adapter enables the media stream, `permission-request` queues a
`WebKitPermissionRequest` and `apply_permission` resolves that queue --
including a decision that was stored before the request arrived, which is the
ordinary case when the host answers a prompt the core already knows about.

The probe loads a `getUserMedia({audio:true})` page on two local origins:
denying `microphone` makes the page reject with `NotAllowedError`, and allowing
it lets the request past the permission step, where it may then fail for missing
hardware -- a machine with no microphone is not a permission denial, and the
probe says so by checking the step and not the device.

The engine capability matrix's `permissions` row and
`EngineCapability::Permissions` are both `yes`.

**A new engine capability, `EngineCapability::Preload` (ADR-065).**

The report names it `preload` and it means "the engine can run a script in a
document before the document starts"; it joins the engine contract in
`anansi-view`, which now has fifteen capabilities, and the `Engine` trait gains
a defaulted `set_preload_scripts(view, scripts)`.

The host no longer refuses every `document-start` content rule:
`Browser::set_policy` checks the capability, compiles the rules into preload
scripts (reading their files at policy-set time), installs them on existing
non-suspended views, on new views in `view.create` and again on `view.resume`,
and sends an empty list when the bundle drops the rule.

An engine without the capability still gets the same `capability-missing` with
`content` as the reason and the same "must use document-end" sentence, so
ADR-059 still stands for Chromium, which answers `Preload` `no`.

WebKit implements it with the view's `WebKitUserContentManager`:
`remove_all_scripts()` and then one
`UserScript::new(source, AllFrames, Start, ...)` per script; the probe proves a
preload ran before the page's inline script (`preload:yes`) and that clearing it
makes the next load report `preload:undefined`.

The mock answers `Preload` yes by default and records
`Received::PreloadScripts { view, scripts }`, and a mock built with
`anansi_engine_mock::without(EngineCapability::Preload)` still refuses -- so
both halves of the host's rule have a test.

The engine capability matrix's `evaluate script, preload scripts` row is `yes`
for WebKit and stays `no` for Chromium.

**Download cancellation is tested.**  The adapter already connected
`WebKitDownload`; what was missing was a proof that cancelling one ends the way
the contract says.

The probe starts a slow `Content-Disposition` attachment, waits for an
in-progress report, cancels by id, requires a `Cancelled` terminal report, and
requires a second cancel to be refused.

The adapter only attaches a URL to the cancel report when it has one, because a
cancelled download may have no URL to name.

**The WebKitGTK version is reported.**

`anansi-engine-webkit::version()` asks the library this build links --
`webkit_get_major_version`, `webkit_get_minor_version`,
`webkit_get_micro_version` -- and answers `None` in a build without the
`webkit-runtime` feature, so the answer is what the machine that renders the
page holds and not a pin or a `.pc` file, the rule ADR-058 set for CEF.

`anansi --doctor` gains a `"webkit"` object -- `adapter`, `version` and
`reason`, the last two omitted when they do not apply -- and the WebKit entry of
`--engines` and `--doctor` carries `version` when there is one.

The CLI tests are feature-aware: a build with `webkit-runtime` reports WebKit
available, and one without reports it absent naming the feature.

What the update does *not* change: a headless PDF writer is still absent at that
point (the snapshot writes
a BMP; a PDF needs WebKit's print dialog, so `print/PDF/screenshot` stays
`negotiated` -- closed by ADR-066 in v0.45.0), the accessibility tree is still
`no` at that point (closed by ADR-067 in v0.46.0, from the AT-SPI bus),
request rules stay block-only (`WebKitUserContentFilter`; upgrade, redirect and
header rewrite are refused by name), the native widget is still not in the chrome
window, Chromium still has no preload path, and WebKit's budgets on Linux and the
macOS WKWebView are still M9's and M10's own work.

## Update 2026-12-15: v0.45.0 adds the headless PDF

`print_pdf` drives `WebKitPrintOperation::print()` -- no dialog -- to GTK's
"Print to File" backend, with `GtkPrintSettings` naming the printer, the `pdf`
format and a `file://` output URI, and requires the written file to begin with
`%PDF-` (ADR-066).

The engine capability matrix's `print / PDF / screenshot` row is `yes`, the
probe's "a headless print writes a PDF" check proves it, and the accessibility
tree, request rules beyond block, the native widget and WebKit's budgets remain
the gaps above.

## Update 2026-12-16: v1.1.0 decides option 3 (ADR-080)

The native widget this record deferred is M9-07's decision, and v1.1.0 settles
it in ADR-080: a *windowed* WebKit session hosts the adapter in the window,
where each view's `WebKitWebView` is a child of the page area at the pane's
rectangle, and the host drives it over an engine-control wire on the window's
own pipe.

The off-screen adapter described here is unchanged and stays the shape for every
session with no window -- conformance, the probe, `maak bench-webkit`, the
`frame` backend -- so the snapshot path, its page surface and its named scale
and IME limitations are still the ones a windowless run is measured against.

What a windowed session no longer pays is the snapshot, the resample, the page
surface and the minimised window per view.  At v1.1.0 it also refused the
accessibility export by name, whose walk needed a window of the view's own; #45
closed that by labelling each pane wrapper as the view's accessible group.

## Update: Chromium's devtools (ADR-086)

The refusal above described the tree when only WebKit had an inspector.  Since
ADR-086, Chromium's devtools row is `yes`: `open_devtools` calls CEF's
`CefBrowserHost::ShowDevTools` and pumps the message loop until `HasDevTools`
reports the native DevTools window.  No remote debugging endpoint is opened.
