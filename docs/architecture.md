# anansi — Architecture and invariants

*the invariants and the architecture of the anansi spec*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the IPC", "the object model" -- it means that
> chapter, wherever it now lives.

# Invariants

Violating one of these is a design bug, not a style issue.

1. **The engine renders.**  No HTML/CSS parsing or layout outside the engine.

   The only exception is a test double that replays scripted events.
2. **No Lisp in the frame loop.**  The view backend never calls the core to
   draw, route a normal keystroke, or scroll.

   The core handles commands and state changes.
3. **Input has a fast path.**  Pointer, wheel, text, IME and unbound keys go
   from the view backend to the engine directly.
4. **One writer per state.**  The core owns browser state; the host owns
   platform state.

   Neither writes the other's.
5. **No blocking cross-process call on the UI thread.**  Every engine and
   storage call is asynchronous, with a timeout and a cancellation path.
6. **Capabilities, not assumptions.**  An engine advertises what it can do; the
   UI degrades explicitly and tests assert the degradation.
7. **Security is the engine's.**  Sandbox on, site isolation on, no silent
   certificate or permission bypass; the bridge is typed and allowlisted.
8. **Standards before invention.**  CEF/WebKit embedding APIs, SQLite, AT-SPI,
   XDG portals, WebDriver.

   We invent only the browser policy layer.
9. **Measured or it did not happen.**  Performance budgets are CI gates.
10. **One public API.**  User code imports `anansi/api`; internal modules
    are named internal and may change between minors.
11. **Policy is compiled, not interpreted per event.**  Scheme produces the
    policy bundle; the host executes the data.

    The core is also the only place a user-facing table or rule is written
    (ADR-095): a Rust constant is a build limit, a platform or engine fact, or
    the default a host uses before a core has spoken, and says which at its
    definition.
12. **Portability is structural.**  No OS conditional outside `platform/`,
    `view/` and engine adapters.

    The lint of M0-04 enforces it over the whole tree, and it reads
    **conditionals**, not OS **APIs**: the two permission calls that used to
    live outside those crates -- the socket's mode in `ipc`'s transport, and the
    launcher's own runtime directory -- now go through the `Platform` trait
    (`anansi-platform`, M8-02), so `platform-linux` is the only crate that sets
    a file mode.

    The launcher's process model goes through the same trait since v0.39.0
    (`exec`, `stop_request`, `connect_local`), and the protocol's socket since
    v0.41.0 (`bind_local`, `connect_local_stream` over a `LocalStream`), so
    neither `anansi-host` nor `anansi-ipc` names an OS type.

    What is still the tier's own answer is `anansi-chrome`, which links GTK 4 on
    every tier: that is the macOS (M10) and Windows (M11) ports' work.
13. **Trees are the model; indexes are derived.**  Visits, bookmarks and site
    outlines are trees whose canonical form is an s-expression.

    SQLite is a rebuildable index of them: deleting the database must not lose a
    node.
14. **Background work never borrows the page.**  A crawl or a link check is a
    supervised job process with its own HTTP client, user agent and budget.

    It never drives an engine view, never shares the profile's cookies, never
    blocks the core loop and never touches the frame path.

# Architecture

## The three planes

| Plane | Owner | Carries | Never carries |
| --- | --- | --- | --- |
| Render/input | host + engine view | surfaces, pointer/key/text/IME, resize, scale | browser policy, Lisp evaluation |
| Control | host <-> engine (CEF, WebKit APIs, `libservo`) | navigate, JS, events, network, permissions, downloads, find, screenshots | per-frame compositing |
| Operate | core (Scheme) <-> host (IPC) | commands, state diffs, events, queries, persistence | per-frame work, page rendering |

Each plane can fail, restart or be replaced without taking the others down.

## Processes

```
anansi                launcher: paths, env, engine probe, restart policy
├── anansi-core       Guile 3: buffers, windows, frames, modes, commands,
│                        hooks, prompt, visit and bookmark trees, session,
│                        config, REPL.  Restartable.  OS-neutral.
├── anansi-host       Rust: the browser, the frame clock, the input router, the
│   │                    compiled keymap, the engine supervisor, the IPC server,
│   │                    the derived SQLite index, downloads, jobs; starts
│   │                    anansi-window when ANANSI_WINDOW=1.
│   ├── anansi-window     the window program (anansi-chrome's binary): GTK 4
│   │                    chrome, page area, input controllers -- and, for a
│   │                    windowed WebKit session, the hosted WebKit adapter
│   │                    and its engine-control wire (ADR-080)
│   ├── anansi-chrome     the chrome state and its native/headless backends
│   ├── anansi-view       the ViewBackend contract and the engine contract
│   ├── anansi-view-native / anansi-view-texture / anansi-view-frame
│   │                    the three display backends
│   ├── anansi-engine-chromium-cef   the CEF adapter (the 1.0 engine); starts
│   │                    CEF's browser, renderer, GPU and utility processes
│   ├── anansi-engine-webkit         the WebKitGTK 6.0 adapter (M9, Linux)
│   ├── anansi-engine-mock           the scripted double (tests)
│   ├── anansi-conformance           the engine conformance suite
│   ├── anansi-ipc        the host/core socket: codec, transport, schema
│   ├── anansi-input      the compiled keymap router, chord snapshots
│   ├── anansi-store      the derived SQLite index
│   ├── anansi-jobs       spawns and supervises the job children
│   ├── anansi-prompt-rank           the fuzzy scorer, top-N (internal, not on the wire; ADR-098)
│   ├── anansi-guile-safe            the audited libguile boundary
│   └── anansi-platform, anansi-platform-linux   the Platform trait and the
│                        Linux tier (the macOS and Windows crates are
│                        compile-checked stubs, M10/M11)
├── jobs (on demand)     anansi crawl | check-bookmarks | import-history | fetch-list:
│                        supervised Guile children.  Own HTTP client, own user
│                        agent, no cookies, no engine, cancellable by signal.
└── clients (opt-in)     anansi-emacs: Emacs Lisp over the core's client
                         socket; reads the browser and runs its commands, and
                         renders nothing (M13, ADR-049).
```

Why more than one process: the core can crash or be reloaded from source without
the window disappearing, Guile's GC never pauses a view, native chrome gets the
platform's text shaping and accessibility, and each side is replaceable (SBCL
core, headless host for tests).

The cost is IPC latency, which is acceptable because **commands are
human-scale**: normal typing never crosses into Lisp.

The window is a third process while it is open (ADR-043), for a reason of its
own: GTK 4 requires the default GLib main context on the process's main thread,
and CEF's Linux pump needs that same thread, so the window cannot live in the
host and the host cannot live in the window.

An engine is not a branch in the core.  It is a process plus an adapter that
implements the renderer interface; adding one adds a crate and a capability
table, not a condition in `buffer-load`.

*WebKit is the second adapter, and it is an in-process view in a minimized
window* (ADR-064).

`anansi-engine-webkit` implements `anansi_view::Engine` over WebKitGTK 6.0 (the
`webkit6` bindings on GTK 4) on the host's main thread, with a current-thread
tokio runtime and the default GLib context pumped from the frame clock instead
of CEF's external message pump.

Each view is a WebView in a fixed-size, undecorated, minimized GTK window,
because a snapshot needs a mapped surface and the surface must not be in the
user's face; frames come from `webkit_web_view_get_snapshot` and travel on the
page surface like any other engine's.

The `webkit-runtime` feature gates the real adapter, exactly as `cef-runtime`
gates Chromium's, so the gate needs neither engine.  The two adapters share
`anansi_view::Bitmap` (premultiplied BGRA, which is the layout of a frame) and
nothing else.

Since `v1.1.0` a **windowed** WebKit session puts the widget in the chrome
window instead (ADR-080): the window process hosts the adapter, each view's
`WebKitWebView` is a child of the page area at its pane's rectangle, and the
host drives it over an engine-control wire on the window's own pipe
(`anansi-chrome::engine_wire`, `WindowEngine`/`EngineHost`) -- so the page a
person looks at is the engine's widget, with no snapshot, no page surface and no
minimised window.

The off-screen shape above stays the one every windowless run -- conformance,
the probe, the budget bench, the `frame` backend -- measures.  The WKWebView
half is still M10's.

A client is not a branch in the core either.  An editor connects to the core's
client socket, is fed a projection of the state the chrome already computes, and
runs commands by name through the same `call-interactively` a keypress reaches
(ADR-049).

It owns no page, gets no pixels, reads no page text and writes no tree, and its
pipe cannot block: a slow or wedged client is a stale client, never a slow
browser.  That is why the Emacs Lisp client (M13) costs an endpoint and a
directory of Elisp, and not a renderer.

## Display backends

| Backend | Where | How | Performance |
| --- | --- | --- | --- |
| `native` | all | CEF child view, WebKitGTK widget, WKWebView view: the engine owns its GPU surface | best |
| `texture` | all | host owns the window; engine renders off-screen and its pixels reach the pane through a page surface (CEF OSR today, ADR-044; a GPU texture at the end of ADR-034) | good |
| `frame` | CI/SSH/fallback | headless engine, CDP screencast or screenshots | functional only |

A `ViewBackend` contract: attach/destroy a view and its engine; present a frame
at a rectangle, scale and damage; resize and focus a view; forward native input
or, for `frame`, send it through the engine's input protocol; poll the events
the engine produced; and report what the backend itself can do -- GPU import,
overlays, video, HDR, a11y, damage rectangles, per-view scale, and whether input
has to travel through the engine's own input API.

A capability is answered `yes`, `negotiated` or `no` with a reason, never left
implicit, so a caller can see what is absent instead of discovering it at run
time.  `native` is the default; `texture` is the portable fallback; `frame` is
for tests and remote use.

The core sees a view and a capability set, nothing else.

The first half of `texture` is in place for the window.

An off-screen engine paints into the host, the host writes each frame into a
**page surface** (one `v<id>.bgra` file per view, a header naming the frame
followed by its pixels, in the session's owner-only runtime directory), and the
window process imports the file as a cairo surface and composites it into the
pane (ADR-044, ADR-046).

A windowed WebKit session takes the `native` path instead since `v1.1.0`
(ADR-080): the window hosts the adapter and the `WebKitWebView` is the pane, so
no surface file is written for that session at all.

The file is a portable shared buffer: it needs no `unsafe` and no platform code
in the host, and it keeps the window a process of its own (ADR-043).  The second
half -- a dma-buf or a shared texture imported into the window instead of a file
-- is ADR-034's remaining work, and the pane's serial is the handshake it keeps.

Input travels the other way on the window's own pipe: the window names the view
and the event in an `input` line, and the host forwards it to that view's engine
on its frame clock, after the chrome's key grammar has had the key (ADR-045).

Neither a click nor a keystroke is a core request, which is what keeps the input
plane free of Lisp; the engine's events go the other way on the same clock, so
the mode line follows a page whose title changes under the person's fingers.

## Chrome: one state, three renderers

In M0 the walking skeleton's mode line was composed in the chrome crate from the
facts the host already has (the URL, the title and the load state the view
events carried), because the core sent no chrome rows then.

M1-09's `tab.strip`, M2-01's `prompt`/`prompt.close` and M3-06's `chrome.rows`
now carry core-owned chrome state (the tab strip, the prompt and the echo area);
the rest moves to the core with the chrome message that arrives beside modes
(M1/M3).

The renderer does not change when it does: the state is the same shape either
way.  Prompt **ranking** is the core's: the prompt ranks over the rows its
sources answer with `(anansi orderless)`, and a source larger than one line
belongs to the host index (`tree.search`, M4-03).

The `prompt.rank` wire method is retired (ADR-098); the host's scorer crate
remains an internal, benchmarked library and not a request.

Chrome is not a toolkit.  It is a declarative tree from the core: rows of text
and spans, mode lines, echo area, prompt list, hint badges, and the tab strip in
any of its four layouts (horizontal, vertical-left, vertical-right, off),
including group headers, tree indentation and collapse triangles.

A `ChromeBackend` draws it.

| Backend | Where | Why |
| --- | --- | --- |
| `native` | GTK 4 in the window process (Linux, M1) | best IME/a11y, works with no engine loaded |
| `page` | any engine: a `anansi:ui` HTML page from Scheme/SXML | portable and hackable; the cross-platform path for macOS/Windows |
| `headless` | tests | deterministic, no display |

The chrome page is a page, but it lives in a separate engine context and
origin with a typed, allowlisted bridge: web content cannot reach the core
and the chrome page cannot navigate the browser.

**The window is a process of its own** (ADR-043).

GTK 4 requires the default GLib main context to be iterated on the process's
main thread, and the `gtk4` crate's `gtk_init` acquires that context and leaks
the acquisition; CEF's Linux message pump runs on the thread CEF was initialised
on (ADR-042) and is GLib-based too.

One process cannot give both toolkits the same owner, so the host starts
`anansi-window` beside itself and writes it one `WindowState` per line: the same
chrome state the bar draws, plus the frame's panes as rectangles.

The window writes `ready` once, `closed` when the user closes it, and one
`input` line per page event it takes (ADR-045); a window that cannot open is a
session that does not start, with the toolkit's own sentence.

The line is offered to a writer thread with one pending state, so a window that
stops reading leaves a stale picture when it returns instead of freezing the
session (ADR-046).  The window's own reader keeps one pending state and one
ending as well, so a GTK loop that wedges cannot grow its memory (ADR-047).

**The tab strip is chrome geometry.**  In `horizontal` it is a row of the chrome
area; in the vertical layouts it is a resizable column and the content region is
what remains.

The core sends rows, spans, indentation depth, group headers, group colours and
collapse state; the host places views in the resulting rectangle and routes
input.  Collapsing a node hides views and destroys nothing: a live hidden tab
keeps its engine view, an unloaded one releases it.

Drag and drop (reorder, re-parent, drop into a group) is a host gesture that
becomes a core command, and every such command is also bound to a key, because
the strip is never the only way to do it.  The strip is exposed to accessibility
as a tab list with selected and expanded state, never as a canvas.

## Platform model and tiers

- `platform-linux`, `platform-macos`, `platform-windows` implement one trait:
  paths, clipboard, IME, notifications, menus, URL scheme, single instance, file
  dialogs, fonts, dark mode, power events, signing hooks -- and the four
  capabilities the host used to reach an OS for on its own: the private
  filesystem, replacing this process with the core (`exec`), hearing the session
  ask for a stop (`stop_request`) and connecting to a local socket
  (`connect_local`).

  `anansi-platform` holds the portable vocabulary (`Service`, `ServiceError`,
  `Clipboard`, `Notifications`, `Paths`, `PathError`, `LocalConnection`,
  `StopFuture`, and the local transport's `LocalStream`, `BoxedStream` and
  `LocalListener`), the trait (identity, service inventory, path resolution and
  creation, the private-filesystem, process and local-transport capabilities,
  extending both service traits) and the `doctor` module, which derives the
  `--doctor` report from those answers so one report prints on every tier;
  `platform-linux` implements it; `platform-macos` implements the four
  directories in Apple's Library layout and the private-filesystem, process and
  local-transport capabilities over POSIX calls, and refuses the twelve macOS
  framework services by name until M10 fills them (ADR-096); `platform-windows`
  is a compile-checked stub that refuses every capability and every service by
  name until the Windows port (M11).
- Which crate the host answers with is a build feature, not a conditional: one
  of `platform-linux` (the default), `platform-macos` or `platform-windows`,
  named where `anansi-host` names its dependencies, with `anansi_host::platform`
  as the one seam and a compile error for a build that names none or two.

  `maak tiers` compiles the host against each tier's crate.
- A missing service is a runtime error with a reason, reported by
  `--doctor`, never emulated by a different service with different semantics.
- Core/host protocol is OS-neutral: newline-delimited JSON, UTF-8, explicit
  paths, no pointer-sized fields.

| Tier | Platform | Engines | Milestone |
| --- | --- | --- | --- |
| 1 | Linux (Wayland; X11 supported with a performance caveat) | Chromium (CEF); WebKit (1.1); Servo experimental | 1.0 |
| 2 | macOS | Chromium (CEF), WebKit (WKWebView); Servo experimental | 1.2 |
| 3 | Windows | Chromium (CEF, WebView2 optional); no WebKit; Servo experimental | 1.3 |
| 4 | BSD | whatever builds | source build |

A port is accepted only when the platform crate has a test per service, the
view backends present/resize/scale, an engine is discovered and supervised,
the chrome backend renders the same declarative state, packaging and signing
exist, CI runs, and the conformance suite passes.

The table is unchanged by M9, and `v0.43.0` is M9's first Linux slice: WebKit is
still a 1.1.0 column, not a 1.0 requirement, and what landed is the host-side
adapter -- an off-screen WebKitGTK view, its frames on the page surface, its
capability rows and its conformance driver.

A native WebKit widget in the chrome window, WebKit's budgets and the macOS
WKWebView are what the rest of the tier's row still asks for.  `v0.44.0`
continues the same slice: devtools, permissions, document-start preloads,
download cancellation and a WebKitGTK version report are in.

`v0.45.0` adds a headless PDF writer (ADR-066), so the print row is `yes`;
`v0.46.0` reads the page's accessibility tree from the session's AT-SPI bus
(ADR-067), so that row is `yes` too.

`v0.47.0` to `v0.53.0` close the rest of the adapter's gaps (ADR-068, ADR-069,
ADR-072, ADR-075, ADR-076, ADR-078), and `v1.1.0` puts the widget in the chrome
window for a windowed session (ADR-080), which is the last thing M9's tier row
asked for.

`v1.1.11` settles Chromium's last named refusal: devtools is `yes` because
`open_devtools` calls CEF's `ShowDevTools` for the view and pumps CEF's message
loop until `HasDevTools` answers, and the probe and `cef_capture` open it
(ADR-086).

That release also makes the context menu a pointer menu by default with a
configurable Emacs + Vertico style (ADR-085).

`v1.1.12` eases wheel notches and page-key scrolls over the host's 16 ms frame
clock (ADR-087), binds `C-v` / `M-v` in emacs and `PGDN` / `PGUP` in every
scheme to `scroll-page-down` / `scroll-page-up`, and gives the prompt the
completion-list movement, paging, abort and reverse-find keys (ADR-087).

`v1.1.28` adds `scroll-to-top` / `scroll-to-end` bound to `HOME` / `END` in
every scheme (`M-<` / `M->` in emacs, `C-HOME` / `C-END` in cua, `gg` / `G` in
vi), fixes the host chord so shifted characters are not given a second `S-`
modifier, and styles the prompt panel itself with the `prompt` face so its
background is opaque.

`v1.1.13` makes the pinned CEF runtime a package of its own (`anansi-cef`,
ADR-088): the chromium column of the matrix below is what an **installed**
browser answers, not only what a checkout with a filled cache does, because both
recipes compile the adapter in and name the distribution as `ANANSI_CEF`.

`v1.1.14` makes the demo film browse (ADR-090): it visits live sites, records a
scroll frame by frame on the host's frame clock, and the manual embeds a clip
per feature -- the film is what the matrix above looks like in a window.

`v1.1.15` adds the chrome to that film and quickens its pace: the tab strip
walked, M-x's `ui-preset` applying a shape, the frosted glass over a live page,
a split to the right and the windmove chords across three panes, all recorded;
and `README.md` replaces `README.org`, with the docs-consistency gate reading
its Markdown links.

`v1.1.16` converts every document in the tree to Markdown (ADR-091) -- the
chapters, the ADR index, the generated API reference and the fixture and golden
notes -- and a link's text is the document's title rather than its file name.

`v1.1.17` unnumbers the chapters and cites them by name (ADR-092): the headings
lose their `1.` / `3.6` prefixes and every citation in the tree names the
heading; the README's figure is the animated GIF linking the long film, because
a forge strips a raw `<video>` (ADR-089's update).

## Engine capability matrix

| Capability | Chromium (CEF) | WebKit | Servo |
| --- | --- | --- | --- |
| create/destroy view | yes | yes | yes: a libservo WebView on a software rendering surface |
| navigate/reload/stop/back/forward | negotiated: back and forward are the visit tree | negotiated: the same | negotiated: back and forward are the visit tree, and libservo 0.9 has no stop-loading call |
| URL/title/load events | yes | yes | yes: libservo's WebViewDelegate notifications |
| evaluate script, preload scripts | no: `evaluate` works, a document-start preload is refused by name | yes: `evaluate`, and a document-start preload through `WebKitUserScript` at `Start` | no: `evaluate` works, a document-start preload is refused by name |
| inject CSS | yes | yes | no: libservo 0.9 has no `document.adoptedStyleSheets`, which the host's content script needs |
| find with match count | yes | yes: native (`WebKitFindController`) | negotiated: libservo 0.9 has no native find; the host's content-script find counts through `evaluate` |
| zoom / viewport / device scale | yes | yes | yes: `set_page_zoom`, resize and hidpi scale |
| request blocking / header rewrite | yes: request interception, all five actions with path, page-domain, party and resource-type matchers | negotiated: content filters apply block and allow rules with path, page-domain, party and resource-type triggers, compiled once and stored by content; upgrade, redirect, header rewrite and rules mixing included and excluded page domains refused by name | no: no request interception rules |
| downloads | yes: a download handler | yes: native | no: no download delegate |
| permissions | yes: a permission handler holds CEF's callback and resolves it through `apply_permission` | yes: a queued request resolved by `apply_permission` | no: no permission delegate |
| cookies / clear storage / proxy | yes: request contexts, cookie manager, page stores | yes: data manager, per-view session with Intelligent Tracking Prevention on | no: no per-view store, proxy or clear |
| print / PDF / screenshot | yes | yes: BMP snapshot and a headless PDF through `WebKitPrintOperation` | negotiated: a BMP screenshot works, there is no print-to-PDF path |
| devtools | yes: CEF's `ShowDevTools` window (ADR-086) | yes: `WebKitWebInspector`, developer extras on | no: built without devtools |
| accessibility tree | yes: CEF's accessibility handler applies Chromium's AX tree updates per view | yes: read from the session's AT-SPI bus, where WebKit publishes the page -- off-screen under the view's window, in a window under its labelled pane wrapper | no: no export path yet |

Each adapter column starts with its answer -- `yes`, `negotiated` or `no` -- and
`maak docs-consistency` compares that first word with the adapter's own
capability audit in `capabilities.rs`; a row whose cell or audit disagree, or a
row missing here, fails the gate.

All three columns are checked: Chromium's and WebKit's against their adapters,
and the experimental Servo's against its own audit (ADR-082), which is honest
about a young embedding API.

Everything outside this table is optional and negotiated.  An unsupported
command fails with a reason and a test, never a crash.  Capabilities are per
engine **version** and are probed at startup, not assumed.

`anansi --capabilities` is the authority on a row's answer in a given build:
this table is what the two adapters declare today, row for row, one row per line
of that report.

`anansi --capabilities` prints this table as **this build** answers it, one row
at a time, with evidence for a `yes` and a sentence for a `no` or a
`negotiated`.  Every row has a test: the tests live beside the adapter and one
of them asserts each answer, so a row cannot disappear into a default.

The report also says whether the engine can actually run here; the rows are the
adapter's declarations, and `available` is the runtime probe.

**WebKit has an adapter, and therefore rows, since `v0.43.0`** (ADR-064):
`anansi-engine-webkit`, over WebKitGTK 6.0 and GTK 4, behind a `webkit-runtime`
feature that is off by default.

Its rows come from the adapter's own capability audit, which is compiled whether
or not the feature is on -- the shape Chromium's rows already have -- so a build
with no WebKitGTK still prints what the adapter declares, and `available`
answers the other question: whether this binary and this machine can drive it.

*Servo has an experimental adapter and therefore rows since `v1.1.8`* (M12,
ADR-082): `anansi-engine-servo`, over `libservo` 0.9 on a software rendering
surface, behind a `servo-runtime` feature that is off by default, and its row in
`--engines` is marked `experimental` (as is the `servo` object in `--doctor`).

Its audit is compiled whether or not the feature is on, so a build with no
libservo still prints what the adapter declares and says what the feature needs;
an engine with no adapter at all would be one sentence and no rows.  A row an
adapter does not implement is a named gap, not a blank.

The engine contract's own vocabulary is narrower than this table and is a
different list: `EngineCapability`, the view-seam capability an adapter declares
and a caller negotiates.

It has fifteen names since `v0.44.0`, in the order a report prints them:
navigate, reload, stop, zoom, evaluate, **preload**, find, forwarded-input,
frames, video, accessibility-tree, permissions, devtools, proxy, storage.

`preload` is the new one (ADR-065): "the engine can run a script in a document
before the document starts".  A capability-matrix row may bundle more than one
capability with behaviour that is not a capability at all, which is why the
table and the set are not the same list.

WebKit's answers are in its own column, and its gaps are named in them rather
than in a footnote.

Since `v0.44.0` the preload half of the script row is real:
`EngineCapability::Preload` (report name `preload`) says an engine can run a
script in a document before the document starts, `Engine` carries
`set_preload_scripts(view, scripts)`, and WebKit runs each script as a
`WebKitUserScript` at `Start` through the view's `WebKitUserContentManager`
(ADR-065); the probe proves a preload ran before the page's inline script, and
clearing it makes the next load see nothing.

Devtools is `yes` because the adapter enables developer extras and
`open_devtools` calls `WebKitWebInspector::show()`, which needs WebKit to create
an inspector view -- the probe opens it and requires that view.

On Chromium devtools is `yes` since `v1.1.11`: `open_devtools` calls
`CefBrowserHost::ShowDevTools` for the view's browser and pumps CEF's message
loop until `HasDevTools` reports the window; the probe requires the opened
handle and the host's `cef_capture` check opens DevTools through `view.command`
`devtools` (ADR-086).

Permissions is `yes` because a `permission-request` queues a
`WebKitPermissionRequest` and `apply_permission` resolves it, which the probe
proves on two local origins: denying the microphone makes a
`getUserMedia({audio:true})` page reject with `NotAllowedError`, and allowing it
lets the request past the permission step.

Print is `yes` since `v0.45.0`: a snapshot writes a 24-bit BMP and `print_pdf`
drives `WebKitPrintOperation::print()` to GTK's "Print to File" backend, with
the settings naming a `file://` URI, so there is no dialog; the probe requires
the file to begin with `%PDF-` (ADR-066).

The accessibility tree is `yes` since `v0.46.0`, and it is not a WebKit call:
the library has no accessibility API at all, and WebKit publishes the page on
the session's AT-SPI bus for assistive technology, so the adapter reads it from
there the way a screen reader does -- the window's nodes from this process, the
page's from the web content process, with the probe requiring a heading, a link
and a button by role and name (ADR-067).

The pane-hosted shape labels each pane wrapper with the same per-view name, so a
split exports each view's own tree; the native session test requires two pages'
headings to stay in their own exports
(`host/crates/chrome/tests/native_engine.rs`, ADR-080).

Request rules stay `negotiated` since `v0.47.0`, and for a measured reason
(ADR-068, amended by issue #57): the adapter applies `block` and `allow` rules
through `WebKitUserContentManager`/`WebKitUserContentFilter` with the request's
host and literal path in the `url-filter`, page domains in `if-domain` or
`unless-domain`, party in `load-type` and resource kinds in `resource-type`;
`allow` compiles after every block as `ignore-previous-rules`, so an allow rule
wins regardless of order.  A rule combining included and excluded page domains
is refused by name because the format allows one top-document condition per
trigger.  The content blocker's `make-https` and `modify-headers` actions are
parsed by WebKitGTK 2.50.3 and **not applied**, and the format has no redirect
action, so upgrade, redirect and header rewrite are refused by name.

Permissions, cookies, clear-storage and the per-view proxy are `yes`, and since
`v0.48.0` each view's session carries WebKit's Intelligent Tracking Prevention
(ADR-069), which the probe asserts beside the cross-view cookie isolation that
makes per-view sessions worth having.

Everything else in the column is `yes` on the adapter's own evidence.

The navigation row is `negotiated`, and the condition is the design; both
adapters answer it the same way.

`back` and `forward` are the session's visit tree, not the engine's history list
(the trees): the core moves the buffer's cursor and navigates every pane to that
visit's URL, so the adapter has no back or forward call and needs none.

An engine history kept beside Guile's tree would be a second writer of the same
state, which invariant 2 forbids.

The two rows that bundle a working half with a missing one name the missing half
rather than hiding it: a `document-start` content rule on an engine that answers
`Preload` `no` is refused with `capability-missing` and `content` as the reason
(ADR-059, and ADR-065 for the engines that do answer it), and an intercept
action outside `block`, `allow`, `upgrade`, `redirect` and `headers` is refused
at `intercept[0].action`.  Chromium's request row is `yes`: all five actions are
applied in the resource handler with the path, page-domain, party and
resource-type matchers, and the M6-01 check proves the block, the allow rule and
the matchers against local listeners as well as the header rewrite -- the header
rule sets its pair on a navigation and replaces the value the page set exactly
once.

WebKit's is `negotiated` for the reason its row gives: block and allow rules
through a content filter with the supported trigger fields, while upgrade,
redirect, header rewrite and rules mixing included and excluded page domains
are refused by name.

Chromium's permissions row is `yes` since `v1.1.7` (M6-01c): the adapter
installs CEF's `PermissionHandler`, holds the prompt or media callback, sends
`view.permission-request` with the canonical origin and each protocol kind, and
resolves the matching pending request through `apply_permission` when the core's
`view.permission-decision` arrives.

A multi-kind prompt waits for every kind and denies if any answer denies; an
unknown mask or non-http origin is denied rather than handed to CEF's default
UI, and CEF's own content setting is reset before the next visit or reload so
the core's store answers every visit.

The `m6_01` real-browser check denies and then grants geolocation on a real page
and the same origin asks again on the second visit; the host's `cef_permission`
check seeds a privacy file with an `always` denial and proves two real visits
get the stored decision with no prompt.

Chromium's accessibility row is `yes` since `v1.1.8` (M7-03, #10, ADR-081): the
adapter installs CEF's accessibility handler on each view's render handler, with
`--force-renderer-accessibility` so a windowless renderer builds the tree with
no screen reader present, and applies Chromium's own `AXTreeUpdate` stream to a
per-view tree (main frame and iframes kept apart by their `ax_tree_id`).

The export is JSON with the same node shape the WebKit walk uses -- `role`,
`name`, `description`, `children` -- and names its source `cef-ax` and the
engine `chromium`; the `m7_03` real-browser check requires a page's heading,
link and button by role and name, and a second navigation to replace the first
page's tree.

The chrome's own accessible tree is read over the accessibility bus by the
screen-reader smoke test in `host/crates/chrome/tests/native.rs` (named skip
without a session or accessibility bus).

`anansi --doctor` (the host's report, forwarded by the launcher) names the CEF
release this build pins, the oldest release the adapter loads, the root it
probed and the version that distribution states; a version below the floor is
refused by name before its library is loaded (M6-03).

A named root that holds nothing, an engine with no adapter and a cache nobody
named are absent, each with its own sentence: the report answers what the loader
can use, not what exists on disk.

A distribution without `include/cef_version.h` is loaded with its version
reported as unknown, because a missing header is not evidence of an old engine.

The same report has a `webkit` object since `v0.44.0`: `adapter` (whether this
build carries the adapter), `version` (the WebKitGTK the linked library reports,
omitted when there is none) and `reason` (why it is absent, omitted when the
version is there).

The version is asked of the library itself -- `webkit_get_major_version` and its
two companions -- and not read from a pin or a `.pc` file, which is ADR-058's
rule applied to the second engine; the WebKit entry of `--engines` carries the
same `version` when the library answers.
