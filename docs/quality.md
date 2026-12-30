# anansi — Performance, security, testing

*performance, security, testing and CI of the anansi spec*

> This is part of the anansi spec, whose entry point is [the README](../README.md).  The
> documentation map in the README says which chapter holds what; when the source
> names a chapter's heading -- "the IPC", "the object model" -- it means that
> chapter, wherever it now lives.

# Performance

## Budgets

| Metric | Budget | Measured by |
| --- | --- | --- |
| shell window visible, cold / warm | <= 300 ms / <= 120 ms | launcher timestamps |
| command dispatch (core) | p95 <= 5 ms | core benchmark |
| chrome update (prompt at 10k items) | p95 <= 16 ms | chrome benchmark |
| key-to-page (native input path) | p95 <= 16 ms | view backend timestamp pair |
| native view frame, 1080p, 1 view | p95 <= 4 ms CPU | frame histogram |
| texture frame, 1080p, 1 view | p95 <= 6 ms CPU | frame histogram |
| engines' scroll/video | display refresh rate | dropped-frame counter |
| memory, empty browser | <= 150 MB | cgroup/proc sampling |
| memory, 20 tabs | documented, not promised | benchmark report |
| engine crash recovery | <= 1 s to a usable buffer | e2e test |
| prompt ranker, 100k rows | p95 <= 16 ms | host benchmark (internal scorer, not on the wire; ADR-098) |
| visit append (core, with parent link) | p95 <= 1 ms | core benchmark |
| tab switch (core + host show/hide) | p95 <= 50 ms | timestamp pair |
| tab strip redraw, 100 tabs | p95 <= 16 ms | chrome benchmark |
| session restore, 20 tabs | <= 300 ms to a usable layout | launcher timestamps |
| memory, 100 unloaded tabs | <= 40 MB over the empty browser | benchmark report |
| visit subtree, 1k nodes | p95 <= 16 ms | host index benchmark |
| tree search over 1M nodes | p95 <= 16 ms | host benchmark |
| tree export/import, 1M nodes | <= 10 s, background | job benchmark |
| config reload | p95 <= 100 ms | core benchmark |
| policy bundle diff | p95 <= 10 ms | core/host benchmark |
| REPL round-trip | p95 <= 5 ms | core benchmark |

Measured in `v0.7.0` (one machine, debug-build numbers in the crate's test
output): a 10,000-node history rebuilds into the derived index in 200-234 ms,
and a search answering 100 rows takes about 1 ms; 10,001 appends to the core's
visit tree run inside the 5 s budget the suite asserts.

The 1M-node search row above is still a target, not a measurement: the largest
fixture the store suite builds is 10,000 nodes.  The numbers live in the tests
that produce them, so a change that loses them is a red build rather than a
paragraph nobody rereads.

Budgets are per tier and per view backend; `native` and `texture` are never
compared with each other.

## The three paths

Every event belongs to exactly one path.  Mixing them is how a browser
becomes slow.

| Path | Budget | Handled by | Scheme? |
| --- | --- | --- | --- |
| Input fast path | p95 <= 16 ms to the engine | view backend + engine | never |
| Command path | p95 <= 5 ms to dispatch | core | once per human action |
| Background path | seconds; never blocks input | host + engine + core events | subscribed events only |

A feature that needs Scheme on the input path is redesigned.  A feature that
needs the engine synchronously on the command path is redesigned.  A background
operation without cancellation is a bug.

Crawls, link checks and imports are the background path at its heaviest: they
run in their own process, report coalesced progress and are cancelled with a
signal.

## Compiled policy, not interpreted policy

The core compiles `define-command`, `define-mode`, `define-hook`,
`define-key`, prompt sources, intercept rules, chrome rows and content
scripts into a versioned, schema-validated **policy bundle** sent to the host
on load, mode change and reload.

| Bundle section | Compiled from | Host uses it for |
| --- | --- | --- |
| `keys` | `define-key`, mode keymaps | per-key lookup, prefix state |
| `events` | `define-hook`, mode event declarations | which events to forward, coalescing |
| `prompt` | prompt sources and filters | source descriptors, Rust ranking, top-N |
| `intercept` | blocklist/adblock/header/HTTPS rules | request interception, no per-request Lisp |
| `chrome` | mode line, prompt and hint producers | rows and spans to draw |
| `content` | user scripts/styles, reader mode, adblock sheets | preload scripts and CSS injection |
| `capabilities` | mode declarations | what the mode may ask the platform for |

The host never evaluates Scheme.  Only events with a handler in `events`
cross into the core; everything else is handled in the host or the engine.
`anansi --dump-policy` prints the effective bundle, and a test asserts
that a mode with no host artifacts still works (its commands run in the
core).

## The Scheme playbook

- **Compile ahead of time**: ship `.go` modules on the installed compiled path;
  user config is read as source with auto-compilation off (a stale cache is
  worse than a compile).
- **No `eval` per command**: macros expand at load; a command is a procedure
  call; a keymap is data.
- **Right data structure**: records/vectors for hot state, hash tables for
  indexes, GOOPS only at the user-facing boundary.
- **Batch IPC**: one request per page of results, vectors for arrays, ranking
  in Rust.
- **Keep page data out of Scheme, and the tree small.**  The page lives in the
  engine; the core holds the live session's visit tree and queries the index for
  the long tail.

  A Scheme list is never the search engine over 1M nodes.
- **Cache derived state**: mode line, matches, completion metadata, keymap
  snapshot are computed on change, not on read.
- **Stream and cancel**: superseded queries are cancelled, not awaited.
- **Budget hooks**: a deadline, a report, and strict-mode disable.
- **Profile first**: `statprof`, `time`, the host's tracing spans.

Rule of thumb: if it must be fast it is Rust; if it must be changeable it is
Scheme; if it must be both, compile Scheme into data and execute the data in
Rust.

## Gates

Benchmarks are scenarios, not microbenchmarks: cold/warm start, first paint,
navigate, back/forward, reload, command dispatch, prompt at 100k and 1M rows, a
branch-heavy visit tree, tree export/import/rebuild, config reload, policy diff,
mode enable, tab switching with 100 tabs, session restore of 20 tabs and 20
buffers, engine switch, crash recovery, scroll/video pacing, memory after 1,000
navigations, and one state publication with ten editor clients attached.

Method: 30+ runs, p50/p95/p99 plus histogram, cold and warm, hardware and
governor recorded, JSON artifacts committed by CI.  A >10% regression fails the
gate unless the PR re-approves the budget.

## The gate as it runs today

M7-01's gate is `maak budget`: it runs `maak bench` (the scenario artifact in
`reports/bench/walking-skeleton.json`) and then `scripts/budget-gate.scm`, which
compares every scenario separately against `config/budgets.scm`.  The baseline
is a ceiling per scenario, not the current measurement; a pull request that
means to move a ceiling edits that file, which is the re-approval above.

The three paths are separate rows: startup and the IPC round trip (input and
command), prompt ranking and its handler (input), the chrome seam
(`chrome_render`: a state with ten tabs and a ten-row prompt built, compared
with the last one and rendered through the headless chrome, not GTK's paint),
and each present backend: `native`, `texture` and `frame` -- the last being the
headless backend's presentation record (the `view-frame` crate, M6-04's first
slice), not a screencast, and it measures the seam the way the other two do.

A scenario the artifact skipped fails as `UNMEASURED`: a skip is not a pass.

`maak budget-seed` runs the gate over a synthetic artifact at 1.11x the baseline
and succeeds only when the gate refuses every scenario -- for the walking
skeleton's `scenarios` list, with `--webkit` for M9-09's `webkit-scenarios` list
and with `--webkit-native` for
#48's `webkit-native-scenarios` list in the same file.

M9-09's gate is the same rule on the other engine: `maak bench-webkit` builds
`host/crates/anansi-host/examples/webkit_bench.rs` in release with
`webkit-runtime`, measures the real WebKitGTK adapter into
`reports/bench/webkit.json`, and runs `scripts/budget-gate.scm --webkit`, which
compares every `webkit.<path>.p95_ms` row against `webkit-scenarios`.

The harness's paths, its memory soak and this machine's numbers are recorded
under **The WebKit budgets (M9-09)** below and in ADR-072.

#48's gate is the windowed shape's side of the same rule: `maak
bench-webkit-native` builds `host/crates/chrome/examples/webkit_native_bench.rs` and `anansi-window` in release with `anansi-chrome/webkit-runtime`, opens the real `anansi-window
--engine
webkit` over a private Xvfb, measures first frame, input to paint and one `evaluate` round trip into `reports/bench/webkit-native.json`, and runs `scripts/budget-gate.scm
--webkit-native` against `webkit-native-scenarios`.

Its numbers and named gaps are under **The windowed WebKit session's latency
(#48)** below and in ADR-080.

The artifact is attached to a run by the **Frame and input budgets** job in
`.github/workflows/ci.yml`: it runs `maak-budget` and names
`reports/bench/walking-skeleton.json` in the job's `artifacts` field, so the
byggsteg deployment packs it after the job whether it passed or failed and
offers the tarball on the run's page.

That job runs in the same toolchain as the gate, and `maak ci` now starts with a
`toolchain` preflight that names every program missing on the image it lands in
(cargo, rustc, sift, veritas, timeout, pkg-config, GTK 4.18) instead of dying at
the first shell command with `command not found` (#28).

The numbers recorded on 2026-12-14 (Void Linux, x86_64), from a warm run of
`maak budget`: startup host-listening 35.1 ms and core-connect 56.1 ms; IPC
round trip p95 0.008 ms; prompt ranking at 100k rows p95 4.77 ms (the ceiling is
16; the wire handler retired with `prompt.rank`, ADR-098); the chrome render
seam p95 0.001 ms (ceiling 1); present `native` p95 0.00008 ms and `texture` p95
0.00006 ms (the seam only -- a mock frame, not a renderer).

The `v0.31.0` run the same day, over the widened baseline: startup 34.4 / 54.8
ms, IPC 0.013 ms, prompt ranking 4.61 ms, chrome render 0.004 ms, and the three
present seams `native` 0.00011 ms, `texture` 0.00011 ms and `frame` 0.00009 ms
-- the `frame` number is the headless backend's presentation record (the
`view-frame` crate, M6-04's first slice), measured the same way as the other
two.

`maak budget-seed` refuses all nine at 1.11x.  The bench warms the core once
before it measures, because the first launch after a core change compiles it and
that cold number is the compiler's work, not the launcher's.

The same day's palette work recorded M-x at 20 ms to open and 0.3 ms per
keystroke, gated by `(veritas unit palette)`.  Those are the numbers
`config/budgets.scm`'s ceilings sit beside, with roughly three times the startup
headroom a slower mid-range machine needs.

## The soak (M7-02)

`maak soak` performs the thousand-navigation soak: two views navigated a
thousand times through real Chromium, a sample of the whole host process tree's
resident set and process count every fifty navigations, and a suspend-and-resume
of the background view at 250, 500 and 750 navigations.

The verdict is `(anansi-host soak)`: growth from the first sample (taken after
the first fifty navigations, so Chromium's warm-up is not counted as a leak) to
the last, in MiB and percent, against a **15% threshold** (`THRESHOLD_PERCENT`).

A run over it writes `reports/bench/soak-1000.json` and exits non-zero naming
the growth (`memory grew X MiB (Y%) from A MiB to B MiB across N processes...`);
a suspend round that releases less than the MiB M1-10 asks for fails the same
way.

Two artifacts are compared on `verdict.within_budget`, `verdict.growth_mib` and
the per-sample list, which shows where a regression started rather than only
that it did.

The nightly schedule and the attachment to a run wait on #28's runner; the
verdict's arithmetic is unit-tested in `maak ci`, and `ANANSI_SOAK_NAVIGATIONS`
shortens a development run and names its artifact after the count it did.

The 2026-12-14 run on this machine: 1,000 navigations, 1,075.8 MiB after the
warm-up and 998.1 MiB at the end -- memory **fell** 77.7 MiB (7.2%), inside the
15% threshold, with 9 processes at the last sample.

The three suspend rounds at navigations 250, 500 and 750 released 186.6, 189.1
and 183.8 MiB; each resumed at 894.3, 895.0 and 808.3 MiB (a resumed view has no
page until the next navigation reloads it) and climbed back to its before-sample
on that navigation.

The artifact's samples are every 50 navigations, so two runs can be compared
point by point and not only on the verdict.

## The WebKit budgets (M9-09)

`maak bench-webkit` is M9-09's gate: the walking-skeleton artifact measures the
host seams with the scripted double, and this one measures the real WebKitGTK
adapter (ADR-064, ADR-072) and writes `reports/bench/webkit.json`.  The harness
is `host/crates/anansi-host/examples/webkit_bench.rs` (an `[[example]]` with
`required-features = ["webkit-runtime"]`), built in release.

Every timing is taken at 1280×720, scale 1.0, with the adapter's minimized
off-screen GTK window and the snapshot resampled to the contract's size:

| Scenario | One sample | Samples |
| --- | --- | --- |
| `webkit.first-frame` | a fresh view attached, navigated to a `data:` page, its load finished and its first snapshot frame delivered | 20 |
| `webkit.snapshot` | a loaded view marked dirty with the frame path's `set_view_rect` to the snapshot `take_frame` delivers | 30 |
| `webkit.input-to-frame` | typed text or a press/release click delivered on the host's 16 ms frame clock to the next `take_frame` | 20 |
| `webkit.attach` | attaching one fresh view: a GTK window, a WebView and a network session | 30 |
| `webkit.destroy` | destroying one attached view | 30 |

The input-to-frame samples emulate `serve::pump` on
`anansi_host::serve::FRAME_INTERVAL` (16 ms): the input is delivered after a tick,
the ticks that follow drain events and call `take_frame`, and the field's value is
checked at the end, so the number is the frame clock plus the engine's snapshot
and not a tighter loop the browser never runs.

The artifact also carries `memory`: two views navigated `ANANSI_SOAK_NAVIGATIONS`
times (200 by default) in alternation with a frame after each load, the whole
process tree sampled with `anansi_host::soak::sample_tree` every 50 navigations,
and the growth judged by `soak::evaluate` against M7-02's 15% threshold.

Beside it, `churn` is M9-10's bounded attach/destroy soak (ADR-078): 60 cycles
of attaching a fresh view, navigating it to a `data:` page, waiting for its
load, taking its frame and destroying it, with a fresh view id every cycle,
sampled every 10 cycles with the same sampler and judged by the same 15%
threshold (`Verdict::sentence_over "cycles"`).

A run over the threshold fails the task the way the memory soak does.  The two
soaks leak differently: the navigation soak keeps views alive and moves them,
the churn soak opens and closes tabs.

`scripts/budget-gate.scm --webkit` compares the five rows against
`config/budgets.scm`'s `webkit-scenarios` with the 10% tolerance, the same
`UNMEASURED` rule and the same seeded proof as the walking skeleton;
`maak budget-seed` seeds both suites and `host/crates/anansi-host/tests/budget.rs`
proves the WebKit comparisons on every `maak ci`.

The 2026-12-15 run on this machine (Void Linux, x86_64, WebKitGTK 2.50.3, rustc
1.98.1 (the pinned Guix shell), Guile 3.0.11) against those ceilings:

| Scenario | p50 ms | p95 ms | p99 ms | ceiling ms |
| --- | --- | --- | --- | --- |
| `webkit.first-frame` | 220.8 | 228.6 | 357.8 | 1000 |
| `webkit.snapshot` | 46.4 | 49.0 | 52.3 | 160 |
| `webkit.input-to-frame` | 63.8 | 66.1 | 85.4 | 220 |
| `webkit.attach` | 12.3 | 15.5 | 16.6 | 80 |
| `webkit.destroy` | 4.0 | 7.2 | 17.1 | 40 |

The memory soak in the same run: 200 navigations over two views, 658.4 MiB after
the warm-up to 659.4 MiB at the last sample, 14 processes, growth 0.95 MiB
(0.14%) from the first sample -- inside the 15% threshold.

The ceilings are ceilings for the path with three to five times the headroom a
slower mid-range machine needs, not a claim that a WebKit snapshot costs what
this machine measured.

The 2026-12-15 run that added the churn soak measured the same five rows at
`webkit.first-frame` p95 246.7 ms, `webkit.snapshot` p95 51.6 ms,
`webkit.input-to-frame` p95 65.6 ms, `webkit.attach` p95 26.3 ms and
`webkit.destroy` p95 9.7 ms, with 200 navigations growing 1.2 MiB (0.2%) to
660.4 MiB across 14 processes.

Its churn soak did 60 attach/destroy cycles in 7 processes: 455.3 MiB at the
first sample (after ten cycles) to 454.1 MiB at the last -- 1.2 MiB **down**
(0.3%), inside the 15% threshold, with no process growth.

`maak bench-webkit` skips by name when `webkitgtk-6.0.pc` is not on pkg-config's
path or when there is neither a display nor `xvfb-run`; the harness prints
`skipped:` and writes no artifact when GTK cannot open its display, and the task
then compares no budget.

The CI job (`maak-bench-webkit`) runs with the same skip rule, so a green run
without a skip line means WebKit ran.

## The windowed WebKit session's latency (#48)

`maak bench-webkit-native` is issue #48's follow-up to M9-09: where
`maak bench-webkit` measures the off-screen adapter (each view in a minimized
GTK window, every frame a resampled snapshot), this task measures the windowed
native shape ADR-080 ships -- `anansi-window --engine webkit` hosting the
`WebKitWebView` in the pane, with every engine call crossing the engine-control
wire.

The harness is `host/crates/chrome/examples/webkit_native_bench.rs`, built in
release with `anansi-chrome/webkit-runtime`; it opens a private Xvfb
(re-executing itself under it, as `native_engine.rs` does), reads pixels with
Xlib's `XGetImage` and `XGetPixel` loaded at run time, and writes
`reports/bench/webkit-native.json`:

| Scenario | One sample | Samples |
| --- | --- | --- |
| `webkit-native.first-frame` | a fresh view attached, shown in a 1280×720 pane and navigated to a `data:` page, the first red pixel painted | 20 |
| `webkit-native.input-to-paint` | typed text through the wire's `text` call to the page's `input` handler flipping its body from red to blue, observed as the painted pixel | 20 |
| `webkit-native.call-round-trip` | one `evaluate` across the wire and back, including the window's 4 ms poll | 30 |

The harness requires every typed input to reach the page (an `input` counter and
the field's value), so a fast number cannot come from a page that ignored the
text.

The pixel poll is a sub-millisecond `XGetImage` round trip; the artifact's gap
list names what is outside each sample: GTK's own frame-clock timestamp, the
core's keymap and command routing (the text call is sent straight to the
engine), fractional scale and multiple monitors, and network access (every page
is a `data:` URL).

`scripts/budget-gate.scm --webkit-native` compares the three rows against
`config/budgets.scm`'s `webkit-native-scenarios` with the same 10% tolerance,
`UNMEASURED` rule and seeded proof; `maak budget-seed` seeds all three suites
and `host/crates/anansi-host/tests/budget.rs` proves the comparisons on every
`maak ci`.

The ceilings sit beside a measured release run of the 1.1.10 tree on 2026-12-17
(Void Linux, x86_64, WebKitGTK 2.50.3, in the pinned Guix shell):

| Scenario | p50 ms | p95 ms | p99 ms | ceiling ms |
| --- | --- | --- | --- | --- |
| `webkit-native.first-frame` | 218.9 | 251.3 | 270.4 | 1000 |
| `webkit-native.input-to-paint` | 30.4 | 32.4 | 32.5 | 160 |
| `webkit-native.call-round-trip` | 6.2 | 6.4 | 6.5 | 40 |

Seven release runs on the same tree measured p95 first-frame 251.3–578.0 ms (six
under 282 ms and one at 578.0 ms while the machine was busy), input-to-paint
32.4–37.3 ms and call round trip 6.4–7.2 ms.

The claim #48 set out to test holds: typed input reaches the page's paint at p95
32.4 ms in the windowed shape.

That sample starts at the wire's `text` call; the off-screen shape's
`webkit.input-to-frame` p95 66.1 ms (ceiling 220 ms) also includes the host's 16
ms frame clock, so the like-for-like comparison is about 48 ms against 66.1 ms
and the windowed shape is still faster.

The windowed first frame's p95 251.3 ms includes the window's own paint rather
than a snapshot's delivery and keeps the same 1000 ms ceiling with room for the
slow run.

One `evaluate` across the wire costs p95 6.4 ms -- the window's 4 ms poll plus
the pipe and GTK answer -- so ADR-080's "tens of milliseconds" for a keystroke's
journey stands, and the measured input-to-paint number supports it.

A machine without WebKitGTK development files, without a display and `xvfb-run`,
or without `Xvfb` or Xlib prints a named skip and writes no artifact, and the
task compares no budget.  The CI WebKit budgets job runs
`maak bench-webkit-native` beside `maak bench-webkit` with the same skip rule.

## The M7-04 matrix (IME, bidi, scaling, monitors)

M7-04 asks for verification, and its own rule is that a failing case is a
named skip or a bug, never an untested claim.  This is the matrix as the code
stands after ADR-084 (M7-04, #11) -- each row that changed names the record
that changed it -- and each row says what proves it and where.

| Case | Result | Evidence |
| --- | --- | --- |
| Preedit, commit and cancel reach the engine through the backend contract | **verified**, all three backends | `host/crates/view-native/tests/harness.rs` sends pointer, wheel, key, text, `ImeEvent::preedit_at`, `ImeEvent::commit` and `ImeEvent::Cancelled` through `native`, `texture` and `frame` and asserts each arrived, in order, compared value-for-value |
| The composition crosses the window→host wire | **verified** at the wire and host | `host/crates/chrome/src/page_input.rs` has `PageEvent::Ime(ImeEvent)` with the three phases as a `kind: "ime"` line (round-trip test); `Browser::input` forwards it to `Engine::ime` (`host/crates/anansi-host/src/browser.rs`, `an_input_event_reaches_the_engine_of_the_view_it_names`) |
| Preedit and commit on Wayland | **verified** (ADR-084) | the host derives `KeyClaims` from `Router::claimed_next` and carries them in the window state; the window filters a `GtkIMMulticontext` by hand in its key controller, so a chord the core claims cancels the composition and reaches the host as a key. `host/crates/chrome/tests/wayland_ime.rs` runs a private headless `labwc` with `wtype` (XKB `intl` dead acute) and requires `Ime(Preedit)` then `Ime(Commit "é")`; it skips by name without `labwc` or `wtype`, and loads `GTK_IM_MODULE=simple` because the headless compositor runs no input-method service (a real ibus or fcitx session drives the same multicontext with its own module) |
| Preedit and commit on X11 | **verified** (ADR-084) | `host/crates/chrome/tests/windowed.rs` on a private Xvfb with XTest maps a spare key code to `dead_acute` and requires the pre-edit, a claimed `g` cancelling it and arriving as a key, the commit `é`, and an unclaimed `t` reaching the page as a key press and its text (the ADR-078 regression guard).  The library `libXtst` is in `manifest.scm` so the gate runs this half |
| Fractional scaling does not blur the page | **verified** (ADR-084) for the window page path | the window writes `display <json>` with its `GdkSurface` scale and monitors; the host attaches, re-rects and presents every view at that scale.  Off-screen WebKit sizes the widget to `device_size(rect, scale)` and zooms the page by the scale, so the snapshot is already device pixels and is not resampled; `host/crates/engine-webkit/src/bin/webkit-probe.rs` requires a one-CSS-pixel line at scale 1.25 to reach full black in one or two device columns.  A pane-hosted widget is scaled by GTK, and `textures.rs` draws a device frame into the logical pane under the scaled cairo context.  Chromium’s adapter receives the same scale through the engine contract; a Chromium pixel check is not in this matrix |
| Fractional scaling does not misplace input | **verified** for the hit test and the adapters' arithmetic (ADR-093) | `window::Placement` and `input.rs`'s `pane_at` work in logical points; the placement tests cover a centred frame.  CEF's `view_rect_size`/`screen_scale` report CEF's DIP rectangle with the display's device scale factor, Servo's `device_point` scales logical points to device pixels, and WebKit's `css_point` divides by the page zoom; each is unit-tested in its adapter's always-compiled input module.  A real Chromium pixel-level hit-test under a scale factor remains a named gap rather than a verified row |
| A page's pointer shape reaches the window | **verified** at the contract, wire and window | `anansi_view::Cursor` and `Engine::cursor` carry the CSS/cursor-theme name; `host/crates/chrome/src/engine_wire.rs` parses `engine-cursor`, `host/crates/chrome/src/page_input.rs` round-trips `click_count`, and `host/crates/chrome/src/window.rs` carries an optional `cursor` on a pane.  The CEF/WebKit/Servo mappings and the WebKit DOM scripts (button masks, hover transitions, drag selection, double/triple click, scroller-aware scrolling) are unit-tested without a display |
| A second monitor | **model verified; a physical second monitor not in CI** (ADR-084) | `anansi_chrome::display::{Monitor, DisplayInfo}` is a value with a two-monitor unit test (1920×1080 at 1x beside 2560×1440 at 1.5x: largest overlap picks the monitor and its scale, the primary is the fallback); the window enumerates `GdkMonitor`s and re-reports on scale, enter/leave-monitor, monitor-list and geometry changes; `host/crates/chrome/tests/monitors.rs` requires scale 2.0 from the window and its monitor under `GDK_SCALE=2`; `Browser::display_changed` re-tells every view the new scale (browser unit test).  This machine has one monitor, so a hardware dual-monitor run is a named skip |
| Bidi | **verified** (ADR-084) | `resources/fixtures/bidi.html` (RTL row, mixed Hebrew/Latin/Arabic with digits, `dir=auto` Arabic, LTR pair, RTL input) is loaded by `host/crates/engine-webkit/src/bin/webkit-probe.rs` via `ANANSI_BIDI`; the probe asserts the computed directions and the visual order from `getBoundingClientRect` (the first logical RTL span is to the right of the second), and commits Arabic into the RTL field through `Engine::ime`.  `ChromeCapability::TextShaping` still names what Pango gives the chrome |
| WebKit IME commit | **verified** at the adapter and the pane-hosted wire | `host/crates/engine-webkit/src/bin/webkit-probe.rs` focuses a field, calls `ime(Commit("にほん"))` and requires the field to hold it; the commit goes through the page-owned `WebKitInputMethodContext`’s `committed` signal (ADR-084).  `host/crates/chrome/tests/native_engine.rs` commits through the engine-control wire into a pane-hosted view’s field |
| WebKit IME pre-edit | **verified** (ADR-084) | a page-owned `WebKitInputMethodContext` (`host/crates/engine-webkit/src/ime.rs`) returns the pre-edit from `get_preedit`, and WebKit draws it in the focused editable element.  The probe compares pixels of a focused field across a pre-edit, its cancellation and a commit: the pre-edit changes them, the cancellation removes the change, and the commit fills the field (with the field-value check waiting for the web process) |
| The chrome window’s `GtkIMContext` | **verified** (ADR-084): the window consults the core’s claims before its input method | the host sends the chords `Router::claimed_next` claims in the current prefix state with every window state; the window offers a key to its `GtkIMMulticontext` only when the claim set does not hold it, cancels a composition on a claimed key and passes the key to the host, and treats GTK’s commit of a key’s own character with no pre-edit as the key and text it always was.  `tests/windowed.rs` (X11) and `tests/wayland_ime.rs` (Wayland) prove it, and the `t` key from ADR-078 is still a key press and its text |
| WebKit fractional scaling: frame size and hit test | **verified** | the probe attaches a view at 800×600 at scale 1.25 and requires a 1000×750 frame and bitmap from `device_size`, clicks a logical point and requires the button to receive it, then resizes to 640×480 at scale 1.5 and requires a 960×720 frame (ADR-075) |
| WebKit fractional scaling is blur-free | **verified** (ADR-084) | an off-screen view at scale `s` is sized `device_size(rect, s)` with the page zoomed by `s` (times the user’s zoom), so CSS stays the logical rectangle and the texture is already device pixels; `texture_to_bitmap` no longer resamples it.  The probe requires a one-CSS-pixel line at 1.25 to reach full black in one or two device columns, where a bilinear upscale of a logical bitmap never reaches black (ADR-084) |
| WebKit video | **named skip** on this machine's WebKitGTK: `canPlayType('video/webm; codecs="vp8"')` answers empty | the pinned Guix shell has GStreamer 1.28.9's base and bad plugins but not the good plugins' `libgstmatroska.so`/`libgstvpx.so`; a page with a WebM source crashes the Web Process there, so the probe asks `canPlayType` first and names the missing codec instead, keeping `EngineCapability::Video` `negotiated` (ADR-075) |
| The native WebKit widget in the window (M9-07) | **verified** at the window, the pixels, input and the control plane | `host/crates/chrome/tests/native_engine.rs`, run by `maak conformance-webkit`: `anansi-window --engine webkit` hosts the adapter, a 640×480 pane is attached and loaded, the load’s events arrive pushed, typed text and an IME commit (ADR-084) reach the page’s field, the page’s red is read off a private Xvfb inside the pane and the page area’s dark outside it, `take_frame` answers `None`, the pane’s shrink moves the widget, two views in a split export their own accessibility trees (ADR-080), `save_page` writes a `%PDF-` file and a 24-bit BMP of the 640×480 pane while the window’s loop runs (the timer skips a tick that fires inside the print’s nested GTK pump), a `find` arrives as a pushed `FindChanged` with one active match, `set_zoom(2.0)` moves the zoom page’s green over a pixel that was red and resetting to 1.0 moves it back, a microphone request is denied (`perm:NotAllowedError`) and allowed through `apply_permission`, a download report arrives as a pushed `engine-download` line and writes its bytes under `ANANSI_DOWNLOAD_DIR`, and a window asked for `--engine chromium` fails the open with a sentence naming the engine it cannot host |
| A pane-hosted view's accessibility export | **verified** in the native split | each pane's wrapper is a labelled group `anansi webkit view <n>` around its `WebKitWebView`, and `accessibility_tree` searches the application's AT-SPI tree for that name before taking the WebKit subtree; `host/crates/chrome/tests/native_engine.rs` loads two pages with different headings in one window and requires each export to carry its own and not the other's (a session with no accessibility bus prints a named skip; `dbus-run-session` is enough), and the pane wording is in ADR-080 |
| The chrome read over the accessibility bus (M7-03) | **verified** in the smoke test | `host/crates/chrome/tests/native.rs` walks the accessibility bus the way an assistive technology does -- `org.a11y.Bus.GetAddress`, the registry's applications, this process's own root -- and requires the `tab list` named `Tabs` with its two `tab` nodes (`Selected` and `Expanded` states included), the `status` mode line, the echoed `alert` and the `Prompt rows` list with its one selected list item; a session with no session bus, no accessibility bus service or an unreachable advertised address prints a named skip and passes (ADR-081) |
| Chromium's page accessibility tree (M7-03) | **verified** against real Chromium | `host/crates/engine-chromium-cef/tests/m7_03.rs`, run by `maak conformance-chromium`: a page with a heading, a link and a button has each by role and name in `Engine::accessibility_tree`, the export names `cef-ax`/`chromium` and is not truncated, and a second navigation replaces the first page's tree; the `cef-probe` check requires the local page's heading, and `host/crates/anansi-host/tests/cef_capture.rs` requires `view.command accessibility-tree` through the host (ADR-081) |

Where a row says verified, the test names the layer it proves.  Every M7-04
row is now a check or a named, tested limit; what stays outside CI is named in
its row — a physical second monitor, a real ibus or fcitx service, and a
Chromium pixel check — and the screen-reader run remains ADR-081’s.

| Gate | What must hold |
| --- | --- |
| M0 | startup, input and frame budgets on Linux `native` and `texture` |
| M1 | command dispatch, chrome update, buffer switch, tab switch, strip redraw at 100 tabs |
| M2 | prompt ranking at 100k; hint correctness under scroll and zoom; all strip layouts and unload/restore |
| M3 | config reload, policy diff, hook budget, REPL round-trip |
| M4 | visit append and subtree at 1M, s-exp/SQLite round trip, session restore, downloads |
| M6 | crawl of a 5k-page fixture site inside its rate budget; bookmark check of 1k links; a real WebKit page driven through the `frame` backend with its bitmap and screencast asserted |
| M7 | the baseline gate (`maak budget`) passes, a seeded 1.11x artifact fails every row, M-x opens under 20 ms with a keystroke under 1 ms, the chrome's accessible tree names the tab strip, mode line, echo and prompt, the 1,000-navigation soak (`maak soak`) stays inside 15% growth with its artifact written, and the security follow-ups hold: the socket refuses a peer from another user, a mode's capability is asked for and granted, and the configuration language is an allow-list with a wall-clock bound |
| M9 | WebKit budgets on Linux: `maak bench-webkit` measures the real WebKitGTK adapter into `reports/bench/webkit.json` and passes its `webkit.<path>` rows against `config/budgets.scm`'s ceilings, a seeded 1.11x WebKit artifact fails every row, its memory soak stays inside M7-02's 15%, and a browserless runner takes a named skip; the windowed native session: `ANANSI_ENGINE=webkit maak window` hosts the WebKit widget in the pane, proved by `host/crates/chrome/tests/native_engine.rs` (ADR-080); and its latency is measured and gated by `maak bench-webkit-native` into `reports/bench/webkit-native.json` (first frame, input to paint, call round trip; #48) |
| M10 / M11 | `native`/`texture` budgets and page-chrome latency on macOS / Windows |
| M12 | Servo budgets reported separately, never promised |
| M13 | the client socket delays nothing: a state publication to ten attached clients inside the chrome budget, and a client that stops reading provably free (no keypress, command or load waits on it) |

# Security and privacy

| Component | Trust | Can do | Cannot do |
| --- | --- | --- | --- |
| engine | untrusted page content, sandboxed | render, run page JS | touch browser files or core memory |
| content scripts | privileged bridge code | read/write the page, report to the host | call arbitrary Lisp |
| core | trusted browser logic | every browser command | bypass the engine sandbox |
| mode/extension | user-installed code | what its declared capabilities allow | silently gain filesystem or network access |
| host | trusted platform layer | the OS calls it implements | evaluate untrusted payloads |

Rules:

- Never disable the engine sandbox, site isolation or certificate
  validation.  A certificate exception is explicit, per origin and expiring.
- A Chromium CVE is a release blocker; the CEF bump is release work.
- Servo is unprivileged, not for credentials by default, and makes no sandbox
  claim until proven.
- Page chrome lives in a separate engine context and origin with a typed,
  allowlisted bridge; web content cannot reach it.
- Modes declare capabilities (`network`, `filesystem`, `clipboard`,
  `page-write`, `process`); the core prompts on first use, records the grant,
  and `describe-mode` shows it.
- IPC is a private socket with peer credentials and a random token; every
  message is schema-validated and size-bounded.
- Permissions are prompted per origin in an engine-neutral UI, stored, and
  revocable.  Downloads are host-written, with safe names; executable content
  is never auto-opened.
- Privacy defaults: HTTPS-first, third-party cookie policy from the chosen
  profile, blocklists available, no telemetry, logs local with URLs redacted.
- Background jobs are unprivileged children: their own user agent, no cookie
  jar, no cached credentials, no engine, a rate limit and a URL budget, and they
  obey robots.txt for crawls.

  They fetch only URLs the user named or that a named page links to on the same
  site.
- History and bookmark files are user data: created `0600` in the user's data
  directory, written atomically, and never uploaded.  An outline from a crawl
  is data in the same directory, not a shared index.

# Testing and CI

| Layer | What is tested | Tooling |
| --- | --- | --- |
| unit (Scheme) | buffers, windows, modes, hooks, prompt, keymaps, config | veritas |
| unit (Rust) | geometry, key routing, codec, storage, URL handling | cargo test |
| docs consistency | links and images, ADR numbers, tree paths, `maak` tasks, `ANANSI_*` variables, `anansi` CLI flags, layout completeness, manual settings/key tables, the engine capability matrix, ADR headers | guile + `scripts/docs-consistency.scm` |
| protocol | schema round-trip, versioning, malformed input | generated corpus + fuzz |
| fake host | core behaviour under scripted engine events | test double over a socket |
| policy bundle | Scheme -> bundle -> host: schema, diff, hot swap | golden tests |
| config language | real Guile eval, diagnostics, includes, round-trip | Guile test binary (harness = false) |
| guile-safe | pointer ABI, caught exception, bounded walk, escaping | cargo tests |
| trees | tree -> s-expression -> SQLite -> tree round trip; branches, dupes, unicode; index rebuild | Guile + Rust golden tests |
| sibling libraries | `anansi/internal/` wrappers against pinned `lenkesamler`/`araneola` tags | vendored upstream tests |
| jobs | crawl and link-check fixtures: robots, redirects, HEAD/405, rate limits, cancellation | local fixture site, no network |
| engine conformance | navigate/reload/evaluate/events/input/find/download per engine | scripted scenarios |
| platform conformance | paths, clipboard, IME, notifications, menus, URL scheme | per-OS suite |
| view backends | present, input, resize, scale, damage | backend harness + real engine e2e |
| chrome backends | native/page/headless on one declarative state; the real window's chrome states | headless state golden files + display-backed golden-image check (`host/crates/chrome/tests/golden.rs` against `host/crates/chrome/tests/golden/*.png`, run by `maak unit`/`maak ci`, named skip without Xvfb, ImageMagick or the pinned chrome font) |
| tabs | tab forest shape, new-tab routing, unload/restore, reopen subtree, group moves, strip layouts | core tests + chrome golden-image check for the vertical-left strip |
| e2e | real Chromium (CEF), WebKit, Servo | one scenario suite, engine matrix |
| performance | budgets and regressions | criterion + histogram gates |
| soak | 1,000 navigations, crashes, restarts, no leaks | nightly |

Principles:

- The fake renderer is a test double with scripted URL/title/events; it never
  grows an HTML parser.  Never test a reader against pages: test the *browser
  contract* against engines.
- Engine tests assert semantics (title, URL, JS result, event order, element
  click), not pixels.
- Every capability has a "missing capability" test asserting a clear error,
  and every adapter has a capability-profile test.
- Config tests run Guile for real; a mocked settings language tests the mock.
- Tree tests own a fixture corpus (branches, duplicate URLs, 10k nodes,
  non-ASCII titles, quotes) and assert the round trip and the rebuild, never
  the SQL text.
- The crawl and link-check tests run against a local fixture site (the one
  `araneola` already ships), so CI needs no network; politeness, robots and
  cancellation are asserted there.
- A test that cannot run on a runner is skipped with a named reason, never
  silently passed.  Every crash path has a recovery test.

## The gate's own bound and its hardening steps

The Veritas run inside `maak unit` is bounded in wall-clock time (issue #33): it
is wrapped in coreutils' `timeout`, its output goes to `reports/veritas.log` and
a run that exceeds the bound (1200 s by default, `ANANSI_VERITAS_TIMEOUT`
overrides it) is a named failure that prints the last lines the runner wrote --
the file and test it was on -- and the seed line, and says how to replay it
(`veritas --only-failed`, `VERITAS_SEED`).

The hang on 2026-12-14 did not reproduce; it is recorded as a runner flake, and
a run that hangs now fails naming where it stopped instead of holding the gate's
pipes.

M7-05's hardening lives in `maak ci` as tests rather than as a separate step:
`host/crates/ipc/tests/fuzz.rs` is the protocol fuzz smoke (a fixed seed printed
with the test, 5,000 mutations of every valid fixture line, each one either
decoded and re-encoded or refused with a named `DecodeError`, never a panic) and
the core's bounded reader is tested in `core/tests/veritas/unit/ipc.scm`;
`host/crates/anansi-host/tests/crash.rs` drills a killed core (the real
launcher ends by itself, reports the signal and leaves no socket) and a dead
window (the windowed session ends as `Ended::Window`); the config sandbox and
include confinement are proven in `core/tests/veritas/unit/config.scm`; and the
threat model with its findings is `docs/security.md` (no P0).

CI, in the order the gate runs it:

- format and lint (rustfmt, clippy deny warnings, Scheme linter);
- the toolchain preflight;
- the docs gate: every command documented, reachable and named in the manual,
  every public export documented, `docs/api.md` compared with the live module;
- the docs consistency gate (`maak docs-consistency`): the documents against the
  tree -- links and images, ADR numbers, paths, `maak` tasks, `ANANSI_*`
  variables, the manual's settings and key tables, the engine capability matrix
  and the ADR headers;
- unit tests;
- protocol fuzz smoke;
- `guile-safe` ABI checks;
- config round-trip (`--check-config`, `--dump-default-config`,
  `--print-config`);
- the tree round trip and index rebuild;
- the job fixture suite (crawl, robots, link check) against a local site;
- engine conformance against the scripted double, real Chromium where a
  distribution is pinned (`maak conformance-chromium`; it names its skip
  otherwise) and real WebKitGTK 6.0 where the development files are there
  (`maak conformance-webkit`; it prints a named skip when `webkitgtk-6.0.pc` is
  absent, the same shape as the Chromium task), including the real popup request
  through the host and core, on Linux (macOS from M10, Windows from M11).

That task, `maak webkit-probe` and `maak bench-webkit` are the whole WebKit CI
and headless story: M9-04 retired a `webkit-webdriver` fallback after a spike
measured one (ADR-076), because it needs a display anyway and has no endpoint
for any of the rows M9 was measured on; the `frame` display backend with a real
engine behind it (M6-04, #4): `host/crates/anansi-host/tests/view_frame.rs` runs
inside =maak conformance-webkit= and drives a real WebKit page through
`FrameBackend` over the `Screencast` surface -- attach, load, present the
engine's frame, assert the downloaded bitmap's size and the page's own
background colour, drive pointer, key and text through the backend and read the
field back, resize and assert the new frame's size, and require one screencast
line per presentation.

- The scripted double's half: `view-frame/tests/backend.rs` in `maak ci`.
- The **windowed** native session (M9-07, ADR-080): `maak conformance-webkit`
  also runs `host/crates/chrome/tests/native_engine.rs`, which opens
  `anansi-window --engine webkit`, attaches a pane, loads a page, types into it
  and reads the window's pixels off a private Xvfb, saves the page as PDF and
  BMP, requires a pushed `FindChanged` and a zoom visible in the pane's pixels,
  denies and allows a microphone request, drains a pushed `engine-download` line
  to its file, requires a window asked for an engine it cannot host to fail its
  open with a sentence, and loads a second page in the split to require each
  view's accessibility export to carry its own heading (a named skip when the
  session has no accessibility bus; `dbus-run-session` is enough).  The window
  hosts the WebKit widget and the host drives it over the engine-control wire.
- e2e WebKit from M9.
- The experimental Servo adapter's probe (`maak servo-probe`, M12/ADR-082) in an
  opt-in CI job (the repository variable `ANANSI_SERVO_CI`) that builds libservo
  0.9 from the pinned crates and runs a real page on the software rendering
  surface.
- Platform conformance per tier.
- Chrome backends against the same state: the headless state golden files plus
  the display-backed golden-image check `host/crates/chrome/tests/golden.rs`,
  whose states, regions and regeneration are named in
  `host/crates/chrome/tests/golden/README.md`.
- Policy golden files and hot-swap tests.
- Tab golden images for all four strip layouts and the tab-forest model tests.
- Packaging (Guix, Nix, Debian, RPM, Arch, Void, Flatpak; .app/Homebrew;
  MSIX/winget).
- Nightly soak and benchmarks.

Neither real engine is a **build** requirement of the gate.

`cef-runtime` and `webkit-runtime` are off by default, so `maak ci` compiles
both crates without linking either engine's library, and both adapters'
capability audits are always-compiled: WebKit's rows and availability are
printed from a build that has no WebKitGTK (v0.43.0, ADR-064).

The experimental Servo adapter's `servo-runtime` is off by default for the same
reason (ADR-082): `maak ci` links no libservo, the adapter's audit and absence
are always compiled, and its probe (`maak servo-probe`) and opt-in CI job are
its only proofs.

The real-engine proofs are the two optional tasks above, and each names what it
skipped: a green `maak ci` says the contract and the declarations hold, and a
green `maak conformance-chromium` or `maak conformance-webkit` with no skip line
in its output says the engine ran.

The packaged tree is held to the same rule (M8-06, ADR-088).  =maak
guix-package= and `maak nix-package` build the installed program and ask it four
questions -- the launcher's version, the host's version, `--doctor`, and =anansi
--engines= answering Chromium available out of the store, with no cache in the
picture -- and `maak packaged-conformance` drives the Chromium conformance suite
against the distribution the recipes built rather than a developer's cache, with
CEF's sandbox on.

Both print a named skip on a machine without their tool: a green run **without**
the skip is the proof, and the gate still runs neither.

`v0.44.0`'s additions are held to the same split.

The new engine capability (`EngineCapability::Preload`, ADR-065) has host tests
that the gate runs against the scripted double -- the refusal, the forwarding on
`view.create`, the absence of a second evaluation after the load, and the
clearing when the bundle drops a rule -- and a mock built with
`anansi_engine_mock::without(EngineCapability::Preload)` for the refusal half;
the WebKit adapter's proof is the probe's preload check, and devtools, the
permission deny/allow pair and a cancelled download are one probe check each.

The WebKitGTK version report has feature-aware CLI tests: a build with
`webkit-runtime` reports WebKit available, one without reports it absent naming
the feature.  `maak webkit-probe` passed 23 checks and =maak conformance-webkit=
13 with its one named skip in the release that added them.

`v0.45.0`'s additions are the headless PDF path for WebKit (ADR-066).

The adapter's `print_pdf` drives `WebKitPrintOperation` to GTK's "Print to File"
backend and the probe's new check, "a headless print writes a PDF", requires the
file to begin with `%PDF-`; the host's `save_page` WebKit arm forwards the `pdf`
kind to the adapter, and the CLI test pins the WebKit print row at `yes` with
evidence naming both the BMP screenshot and the PDF writer.

`v0.46.0` adds WebKit's accessibility export (ADR-067).

The tree is read from the session's AT-SPI bus, where WebKit publishes the page
for assistive technology, and the probe's check "a page's accessibility tree
carries the heading, the link and the button" requires a `heading` named
`Hello heading`, a `link` named `A link` and a `button` named `Press me` in a
real page's export, with the export naming its source and not truncated;
`maak webkit-probe` now passes 25 checks.

The check asks until the page appears (WebKit publishes a moment after a load
finishes) and the walk is capped at 1200 nodes and depth 40, so a large page
answers with `truncated` rather than blocking a frame's thread.

`v0.47.0` turns WebKit's request-rule row from a claim into a measurement
(ADR-068).

The probe's block check now carries a control: with no rule in force it loads a
page on `localhost` that embeds one image from `127.0.0.1` and requires the
image's listener to be reached, then installs a block rule for the image's host
and requires the listener to stay empty while the page still loads.

Each load embeds a fresh image URL, so the page cache cannot answer for the
engine, and the two hosts are two origins on one machine, so the check uses no
network.  A second check requires an `upgrade`, `redirect` and `headers` rule to
be refused with its action's name in the sentence.

`maak webkit-probe` passes 26 checks.

`v0.48.0` closes M9-03's remaining slice (ADR-069) with four more probe checks.

"an unchanged rule set reuses its saved filter and a changed one replaces it"
reads the filter store directory before and after each install -- one file, the
same length and modification time after installing the same rules again and
after handing them to a **fresh** engine (which is the load path), one different
file after a changed rule set, and an empty directory after clearing.

"a block rule keeps a request to its host from reaching its listener, and
clearing it lets the request through again" adds the clearing half to the block
check.

"the view's network session has tracking prevention on" asks the session itself,
and "a cookie set in one view is not visible in another" sets a cookie through
one view's page and reads `document.cookie` back from a second view on the same
origin.  `maak webkit-probe` passes 29 checks.

`v0.51.0` adds M9-09's WebKit budgets (ADR-072).

`maak bench-webkit` measures the real WebKitGTK adapter into
`reports/bench/webkit.json` and `scripts/budget-gate.scm --webkit` compares its
five rows against `config/budgets.scm`'s `webkit-scenarios`; the method, this
machine's numbers and the ceilings are recorded under **The WebKit budgets
(M9-09)** above.

`host/crates/anansi-host/tests/budget.rs` proves the WebKit half of the gate --
the baseline pass, an 11% artifact failing with the row named, `UNMEASURED`, and
the 1.11×/1.05× seeded pair -- on every `maak ci`, and `anansi_host::bench`'s
`Histogram` and `soak::sample_tree` are now shared with the walking-skeleton and
Chromium-soak harnesses.

`v0.52.0` lands the first half of M9-10 (ADR-075).

`maak webkit-probe` gains three checks and generates a one-second VP8 WebM
fixture for the video one: an IME commit is inserted into a focused field (a
pre-edit and its cancellation are accepted and leave the text unchanged, a named
limitation); a view at scale 1.25 and 1.5 delivers frames and bitmaps of exactly
`device_size(rect, scale)` and a click at a logical point still reaches the page
(the upscaled-snapshot blur is a named limitation); and video playback is probed
only after the engine's own `canPlayType` answers — on this machine's WebKitGTK
it answers empty (GStreamer's matroska and vpx plugins are missing from the
pinned shell), so the check names the missing codec and `Video` stays
`negotiated`.

The storage check now waits for its page's Cache API write before clearing, so a
reused profile cannot leave a second clear looking non-empty.  The window's
`GtkIMContext` producer, pre-edit rendering, the churn soak and the two
decisions (#36, #40) stay parked in #41.

`v1.1.4` makes tabs and buffers independent.

A `split-buffer` config row picks whether a split gives its new pane the focused
buffer (`same`, the default) or a clone with its own buffer id (`independent`);
a navigation away from a buffer that another pane or tab shares forks a new
buffer for the focused pane first, so the other panes keep the page they were
reading; and `new-buffer`, `open-url-new-buffer` and `switch-buffer-here` under
the new `C-x 4` prefix reach the same combinations directly.

`view.show` gained an optional `buffer` id, the window stores it per pane and
draws the gold accent border when two visible panes name different buffers, and
the state-line fixture and port contract record the field.

The demo film grows to twenty scenes (the `C-x 4` which-key panel, the narrowed
M-x, a fork with the accent, the new buffer commands and the two tabs' frames
kept) and the manifest lists every scene.

The manual, core, design and port-contract docs are updated, the key and policy
fixtures are regenerated, and `maak docs` reads 94 commands and 371 public
exports.

`v1.1.5` adds two gates for risks #27 listed.

`scripts/docs-consistency.scm` reads README.md, the docs chapters and the 48 ADR
records against the live `(config key-specs)` and `(anansi keys)` modules and
the tree -- file links (Org links then, Markdown links from `v1.1.15` and every
document from `v1.1.16`), ADR numbers and numbering gaps, inline tree paths, the
repository layout, `maak` tasks, `ANANSI_*` variables, the manual's settings and
key tables, the engine capability matrix cells against the adapters' audits, and
ADR headings, headers and index rows -- and runs as `maak docs-consistency`
inside `maak ci`; `core/tests/veritas/unit/docs-consistency.scm` adds fixture
tests for each finding kind, the clean pass and the usage error (22 tests, 43
assertions in the current tree, after the follow-up added cases for an omitted
layout entry, a missing settings row and an unknown CLI flag).

The first run fixed the engine capability matrix cells to start with their
answer, dropped a stale `host/cef/` layout row, and updated the gate tables.

Separately, `host/crates/chrome/tests/golden.rs` is a display-backed check with
its own `main`: it starts a private Xvfb, stages the real `anansi-window`,
renders four fixed chrome states (full dark and light windows with active,
pinned and crashed tabs, every mode-line span, an echo row and the which-key
panel; the M-x palette with ten rows and one selected; the vertical-left strip)
and compares 12 named region crops against committed PNGs in
`host/crates/chrome/tests/golden/` with a per-channel tolerance of 8 and a 0.1%
differing-pixel budget.

A mismatch names the state, region and first differing pixel; the check skips by
name without Xvfb or ImageMagick and when the pinned chrome font
(`DejaVu Sans Mono`, 11pt) resolves to a different Fontconfig family or file
than `font.txt` records.

A follow-up pins that font in the states' stylesheet, records the resolved
family and file identity in `font.txt`, and `ANANSI_UPDATE_GOLDEN=1` regenerates
the goldens and font record.  The testing and CI chapter's table and the CI
paragraph name both checks.

`v1.1.8` closes M7-03 (#10): Chromium's page accessibility tree and the
screen-reader run.

The adapter installs CEF's `AccessibilityHandler` on each view's render handler,
appends `--force-renderer-accessibility` in `on_before_command_line_processing`
so a windowless renderer builds the tree with no screen reader present, and
applies Chromium's `AXTreeUpdate` stream to a per-view tree (the main frame's
tree chosen by its missing `parent_tree_id`, iframe trees kept by their
`ax_tree_id`, `node_id_to_clear` and `root_id` applied);
`Engine::accessibility_tree` exports it as JSON with `role`, `name`,
`description` and `children`, naming `source: "cef-ax"` and `engine: "chromium"`
and capped at 1,200 nodes and depth 40 (ADR-081).

The `m7_03` real-browser check requires a heading, a link and a button by role
and name and a second navigation to replace the first tree; the probe requires
the local page's heading, and `cef_capture` now requires
`view.command accessibility-tree` through the host to carry the page's heading
instead of asserting the refusal.

The engine capability matrix's accessibility row and
`EngineCapability::AccessibilityTree` are `yes` for Chromium with that evidence.

The chrome's smoke test in `host/crates/chrome/tests/native.rs` now also runs
the walk a real screen reader makes over the accessibility bus -- the `tab list`
named `Tabs` with its two `tabs` (`Selected` and `Expanded`), the `status` mode
line, the echoed `alert` and the `Prompt rows` list with its selected item -- on
a worker thread while the main thread pumps the GLib main context, with a named
skip when the session has no session bus, no accessibility bus service or an
unreachable advertised address.

The same release adds the experimental Servo engine and the engine build presets
(M12, #21; ADR-082).

`host/crates/engine-servo` implements the view contract for `libservo` 0.9 on a
`SoftwareRenderingContext` behind the off-by-default `servo-runtime` feature:
navigate/reload, URL/title/load events from a `WebViewDelegate`, `evaluate`,
zoom, resize and HiDPI scale, pointer/wheel/key/ composition input, frames read
back as premultiplied BGRA, and a 24-bit BMP screenshot; stop, find, preload,
request rules, downloads, permissions, cookies/ storage/proxy, devtools,
accessibility and inject CSS are named refusals with their reasons in the engine
capability matrix's Servo column (checked against the adapter's audit by
`maak docs-consistency`).

`maak servo-probe` is the evidence: it passes attach, load events, title, URL,
evaluate, zoom, a multi-colour frame, a typed key, committed text, a click, a
screenshot BMP and the stop/preload refusals against real libservo, with no
display.

Servo is marked `experimental` in `--engines` and `--doctor`, the host says so
on the session's first use, the CI Servo job runs only when the repository
variable `ANANSI_SERVO_CI` is `on` (`continue-on-error` is not legal on a job
that calls a reusable workflow, ADR-094's update), and `maak ci` links no
libservo.

`anansi-host` gains one-word engine presets -- `chromium`, `webkit`, `servo` and
`all-engines` -- with `maak build-chromium`, `build-webkit`, `build-servo` and
`build-all-engines`; the default build still carries no engine.

One SQLite for the workspace: `anansi-store` moves to `rusqlite` 0.38 so
`servo-net` and the index share one `libsqlite3-sys`.

`v1.1.12` eases wheel notches and `view.command` `scroll` over the host's frame
clock (ADR-087) and adds `scroll-page-down` / `scroll-page-up` with `C-v` /
`M-v` in Emacs and `PGDN` / `PGUP` in every scheme, plus the prompt's
completion-list, paging, abort and reverse-find keys.

Host tests pin the eased steps, their exact sum, the 72-point cap,
malformed-argument reasons and the drop on navigation; Veritas tests pin the
bindings, the registry, the step for a pane's height and the prompt keys; schema
fixtures pin the valid scroll request and two refusals.

The UI was not re-run by hand for this release's scrolling.

`v1.1.13` makes the pinned CEF runtime a package (M8-06, #43, ADR-088) and gives
that path its own two proofs: the packaging smoke in `maak guix-package` and
`maak nix-package` now asks a fourth question -- `anansi --engines` reporting
chromium available from the installed store path, with no cache in the picture
-- and `maak packaged-conformance` drives the whole Chromium conformance suite
against the distribution the recipe built (the Guix `anansi-cef` store path)
with CEF's sandbox on.

Neither is part of the gate: like every engine task it prints a named skip on a
machine without its tool, and `maak ci` still builds and tests with
`cef-runtime` off.

`v1.1.14` makes the published media a thing a release re-records (ADR-090): the
film visits live sites and records motion, so `maak reshot` is two film sessions
-- the README's long video and short GIF, then one clip per feature for
`docs/manual.md` -- and `maak ci` still runs neither.

A film that visits a live site is not reproducible to the byte, which is why
each output's manifest records the commit, the sites and the tools instead of a
promise.

`v1.1.15` adds the chrome to the film and quickens it (ADR-090's update): forty
scenes, nineteen in the short cut, three recorded motion scenes, and shorter
holds with a 0.3 s long-cut extra.

The script now proves its own typing before it presses Return -- the prompt's
last published snapshot must show the rows a line names, and a line that arrived
wrong is typed again up to three times -- which is what the find scene needed
after a burst of keys reached the engine as "Lpsi" and filmed "no match".

`README.org` becomes `README.md`, and `scripts/docs-consistency.scm` reads it
and checks its Markdown links -- org ones were all it knew before;
`core/tests/veritas/unit/docs-consistency.scm` gains the two fixture tests for
them (a broken Markdown link is refused, an external URL and a bare anchor are
not tree links).

The client spec asks for the version at run time, as the endpoint's
`core-version` already did, so a warm bytecode cache built before a bump no
longer fails the handshake assertion.  `maak docs` reads 101 commands and 382
public exports; `maak ci` stays browserless.

`v1.1.16` converts every document in the tree to Markdown (ADR-091): no `.org`
file is tracked, a link's text is the document's title rather than its file
name, and the docs gates read Markdown only -- `scripts/docs-consistency.scm`
loses its Org link reader, reads the layout block from a fenced code block and
strips backticks as well as `=`, `scripts/docs-gate.scm` generates
`docs/api.md`, and `scripts/release.scm` reads `docs/release-notes.md` and
carries an entry a heading level deeper with no Org pass.

The fixture suite gains a broken image case and edits Markdown links, backticked
table cells and an index row.  `maak docs-consistency` read 64 documents and 48
ADR records; `maak ci` stays browserless.

`v1.1.17` unnumbers the chapters and cites them by name (ADR-092): the 46
numbered headings of `design.md`, `architecture.md`, `core.md`, `host.md`,
`quality.md` and `repository.md` are unnumbered, every "Section N.M" citation in
the tree is the heading's name, and `scripts/docs-consistency.scm` loses its
numbered-heading reader and the "Section N.M has no numbered heading" finding
(its fixture tests drop the matching case; the capability-matrix findings say
"the capability matrix row").

The README's figure is the animated GIF linking the long MP4 now -- GitHub's
Markdown sanitizer strips a raw `<video>` tag (ADR-089's update) -- and the
comments the longer names overran were re-flowed to the 96-column limit.

`maak docs-consistency` read 65 documents and 49 ADR records; `maak ci` stays
browserless.

`v1.1.11` makes the right-click context menu configurable (ADR-085) and gives
Chromium its DevTools window through CEF's `ShowDevTools` (ADR-086).

The new `context-menu` setting row (choices `traditional` and `emacs`, default
`traditional`) is pinned in the config unit suite; prompt presentation, anchor
validation, the traditional pointer menu's hover selection and ignored typing,
the `emacs` bottom prompt's filtering and ignored hover, and
`M-x context-menu`'s ordinary prompt all have Veritas tests.

Host tests cover `prompt.input` kind `hover`, the refusal of a menu prompt
without an anchor and of an anchor on an ordinary prompt, and the core's hover
handling; the real-window layout test also checks that a menu opens at its frame
anchor, stays there after a hover republish and clamps inside the page area, and
the windowed input test sends a real pointer move and click to a menu row.

On Chromium the capability audit reports devtools `yes`, `cef-probe` opens
DevTools after its accessibility check, and `cef_capture` requires
`view.command devtools` to answer success.

The regenerated README demo GIF has 24 scenes, including the traditional menu at
the pointer, the Emacs + Vertico prompt after the config reload and the native
DevTools window.

`v1.1.10` is issue #48's measurement of the windowed WebKit session (ADR-080).

`maak bench-webkit-native` builds
`host/crates/chrome/examples/webkit_native_bench.rs` and `anansi-window` in
release with `anansi-chrome/webkit-runtime`, opens the real window over a
private Xvfb and measures first frame, input to paint and one `evaluate` round
trip across the engine-control wire into `reports/bench/webkit-native.json`; the
release run measured p95 251.3 ms, 32.4 ms and 6.4 ms, and `config/budgets.scm`
gains `webkit-native-scenarios` with ceilings 1000/160/40 ms that
`scripts/budget-gate.scm --webkit-native` (seeded by `maak budget-seed` too)
enforces.

The full table is in the gates.

`v1.1.9` pulls forward the first slice of the Emacs client (M13, #22, ADR-049,
ADR-083).

The core serves an opt-in editor client endpoint on `client.sock` beside the
host socket (mode 0600, its own protocol version 1, a launcher-minted token
published mode 0600 as `client.token`), with `client.hello`, `client.state`,
`client.registry`, `client.command` and `client.search` plus the two coalescible
projections (`client.state` and `client.registry`, one pending slot per client,
replaced never queued); the socket's threads only read and write, every request
is answered on the event loop that owns the session, and a command runs through
the same `call-interactively` a keypress reaches.

`core/tests/veritas/unit/client.scm` drives a real socket and session (9 tests,
41 assertions: the 0600 socket and token file, a wrong token and a wrong
protocol refused, the handshake, the projections and the named refusals, a
pushed coalesced state event, and a silent client that does not make the drain
wait).

`editors/emacs/anansi-client.el` and `anansi.el` are the Emacs client, and
`maak emacs` byte-compiles them with warnings as errors and runs their ERT suite
(10 tests) against an in-Emacs protocol double with no core, browser or display;
`maak ci` runs it and it skips by name without `emacs`.

M7-04 (#11) settles with ADR-084.

The window's input method is two-pass: the host sends the chords the core's
compiled grammar claims at the current prefix (`KeyClaims` from
`Router::claimed_next`) with every window state, and the window offers a key to
its `GtkIMMulticontext` only when the claim set does not hold it, cancelling a
pre-edit on a claimed key and treating GTK's ordinary commit of a key's own
character as the key press and text it always was.

WebKit draws the pre-edit and inserts the commit through a page-owned
`WebKitInputMethodContext`.

The window reports its surface scale and `GdkMonitor` layout (`display <json>`),
the host presents at that scale, off-screen WebKit renders at device pixels
instead of resampling, and `resources/fixtures/bidi.html` is the bidi fixture
the probe lays out.

The checks: `host/crates/chrome/tests/windowed.rs` (X11/XTest dead key),
`host/crates/chrome/tests/wayland_ime.rs` (headless `labwc` and `wtype`),
`host/crates/chrome/tests/monitors.rs` (`GDK_SCALE=2`),
`host/crates/chrome/tests/native_engine.rs` (a pane-hosted IME commit),
`host/crates/engine-webkit/src/bin/webkit-probe.rs` (pre-edit pixels, a crisp
one-pixel line at scale 1.25, the bidi fixture and its RTL commit), and the
matrix in the gates above.

`v1.1.7` closes M6-01c (#30): Chromium's `PermissionHandler` holds CEF's prompt
and media callbacks, reports `view.permission-request` to the core and resolves
`view.permission-decision` through `apply_permission`; the core answers from the
privacy store or opens the duration prompt, and closing or replacing a pending
prompt sends a deny.

The `m6_01` real-browser check denies then grants geolocation on the same
origin, the new `cef_permission` process-tree check seeds `privacy.scm` with an
`always` denial and proves two real visits get it with no prompt, and the engine
capability matrix's permissions row is `yes` with the capabilities audit and a
CLI assertion naming the evidence.

`v1.1.6` closes ADR-080's last named gap (#45).

A pane-hosted WebKit view's `gtk::Fixed` wrapper is now an accessible group
labelled `anansi webkit view <n>`, and `accessibility_tree` searches the
application's AT-SPI tree for that name before taking the WebKit subtree, so
`M-x accessibility-tree` answers in a windowed session and a split's two views
export their own pages.

`host/crates/chrome/tests/native_engine.rs` loads two pages with different
headings in one window and requires each export to carry its own and not the
other's (a named skip when the session has no accessibility bus;
`dbus-run-session` is enough), and ADR-080's limitation paragraph, ADR-064 and
ADR-067 updates, the engine capability matrix row, manual and other chapters
describe it.

`v1.1.3` adds the `C-x 8` character and emoji pickers.

A new internal module `(anansi characters)` owns two curated tables -- 327
characters across accents, dashes, quotations, spaces, combining marks,
currency, mathematics, arrows, Greek, fractions, box drawing, shapes and
symbols, and 409 emoji across smileys, gestures and people, animals and nature,
food and drink, travel and places, activities, objects, symbols and flags --
plus the code-point reader and the one JavaScript expression that inserts a
glyph at the page's caret.

The reader accepts Emacs's spellings (`#x2014`, `0x2014`, `U+2014`, `#d8212`)
and plain hex that holds a digit, so any Unicode scalar value reaches the page
even when no table holds it.

`insert-char` (`C-x 8 RET`) and `insert-emoji` (`C-x 8 e`) open prompts built
from the same orderless matcher and row vocabulary as `M-x` and `consult`; the
insert script edits an input or textarea through `setRangeText`, a
`contenteditable` element through a Selection range, and dispatches
`input`/`change` events, answering `inserted` or `no-editable` so a page with no
focused field refuses by name and keeps the prompt open.

The compiled emacs snapshot gains the `C-x 8` prefix, and the key and policy
fixtures, `docs/api.md` and the manual's key and completion tables were
regenerated; `maak docs` reads 91 commands and 367 public exports.

`v1.1.2` is a chrome and keymap release.

`(anansi preset)` ships ten presets instead of three -- `emacs`, `chrome` and
`vi`, each with a `-glass` variant (frosted surfaces at blur 12 and opacity 85)
and a `-vertical` variant (a strip down the left at 20 columns), plus `minimal`
-- and the `ui-preset` config row's closed set, the manual's table and the
prompt all name the ten.

The emacs scheme adds `C-x b` (`switch-buffer`) and `C-x C-s` (`save-page`),
keeps `C-x C-f` (`open`), and uses Emacs's `M-s` search prefix for `M-s l`
(`consult-open`: the buffers, bookmarks, history and downloads) and `M-s r`
(`consult-search`: all five consult sources plus a web-search row for the
query).

Eight appearance commands -- `enable-frosted-glass`, `disable-frosted-glass`,
`toggle-frosted-glass`, `set-blur`, `set-chrome-opacity`, `set-accent-color`,
`toggle-which-key` and `set-theme` -- change their rows through the same
`session-install-config!` path a reload uses.

`config-overlay` now copies the explicit alist before replacing a row, so an
overlay no longer mutates the configuration it was given -- the bug that made an
appearance command compare a row against itself and send no stylesheet.

The manual's key tables and presets table, the generated API reference,
`protocol/fixtures/keys-emacs.json` and `protocol/fixtures/policy.json` were
regenerated; `maak docs` reads 89 commands and 365 public exports, and the
Veritas and host suites are green.

`v1.1.1` is a documentation pass: no code changed, so nothing here changed
either.

Every document was scanned against the tree it describes -- links, ADR
references, paths, `maak` tasks, issue numbers, numbered sections, the manual's
settings table against the configuration inventory, its key tables against the
compiled schemes, the environment variables and the CLI flags -- and the
findings are fixed: the engine capability matrix rows for Chromium (preload,
permissions, devtools, accessibility) and the navigation row of both engines now
read what =anansi --capabilities= answers, `docs/adr/README.md` indexes the 38
records and explains the numbering gaps, `docs/repository.md`'s layout and
`docs/architecture.md`'s process diagram were rebuilt from the real tree, the
port contract documents the engine-control wire, and the manual, quality,
design, hacking, core, host, security and glossary chapters were brought back in
line.

`maak ci`, including the docs gate (79 commands, 355 public exports,
`docs/api.md` equal to the live module), is green.

`v1.1.0` settles M9's last task, the native WebKit widget (M9-07, #36, ADR-080).

A windowed WebKit session now hosts the adapter **in the window**: `anansi-host`
opens `anansi-window --engine webkit`, the window builds the `WebKitEngine` and
hands it the page area's `gtk::Fixed`, and every view's `WebKitWebView` is a
child of it at the pane's rectangle -- the page a person looks at, at the
window's own scale, with no snapshot, no resample, no page surface and no
minimised window per view.

Page control stays on the control plane, so `anansi-chrome::engine_wire` carries
every engine call across the window's pipe (one request line, one answer by id,
`engine-event` and `engine-download` lines pushed back, a 30 s deadline on the
answer, a shared write end so a state and a call never interleave) and
`anansi_chrome::WindowEngine` is the host's `Engine` over it.

Input is unchanged and still ADR-045's: the window's controllers report, the
host routes the core's compiled keymap and forwards the rest, and the native
widget is neither a pointer target nor a focus widget.

The off-screen adapter stays the shape for every session with no window --
conformance, probe, `maak bench-webkit` and the `frame` backend all still
measure it.

What the native shape refused by name in `v1.1.0` was the accessibility export:
the page's tree sat under the browser window, which carried no per-view name in
a split (#45).

That gap is closed: each pane's wrapper is a labelled group
(`anansi webkit view <n>`) around its `WebKitWebView`, so `accessibility_tree`
finds the view by its own name and two views in a split export their own trees.

`maak conformance-webkit` runs the native session too:
`host/crates/chrome/tests/native_engine.rs` opens the window with the engine,
attaches a 640×480 pane, requires the load's events to arrive pushed and typed
text to reach the page's field, reads the page's red inside the pane and the
page area's dark outside it off a private Xvfb, requires `take_frame` to be
`None`, shrinks the pane to prove the widget follows it, and loads a second page
in the split to require each view's accessibility export to carry its own
heading (a session with no accessibility bus prints a named skip, and
`dbus-run-session` is enough).

The engine crate's new API is its own (`host_in_panes`, `set_pane_origin`,
`show_only`, `take_events`): the `Engine` contract and the core are unchanged.

`v0.56.0` is UI presets.

`(anansi preset)` makes the chrome's shape a value: a preset is a name, a
docstring and an alist of the configuration inventory's rows, checked where it
is written against that inventory (a setting the table has not got, a value its
row refuses or a setting named twice is refused by name, and the string
spellings a config file accepts are normalised), and the registry is the
session's, as the mode and face registries are -- three ship (`emacs`, `chrome`,
`vi`) and a mode may add one with `define-ui-preset`.

`M-x ui-preset` is the prompt: a row per preset with its rows as detail and its
docstring as preview, the preset in force marked `current` and offered last so
Return flips the shape, and choosing one republishes the keymap, faces, layout
and policy through the same writer a reload uses while the buffers, tabs, visit
tree and an open prompt stay.

The `ui-preset` config row is a base layer under the file's own rows (which a
reload reads again, so a switched shape lasts until the next reload), and a name
the session has not got is a row in `*Messages*` rather than a failed start.

`v0.55.0` is the chrome's UI.

A tab row is a box of its title and a close mark (a `Button` named for the tab,
its own gesture, one per tab asserted by the strip's bounds test and the
accessible tree check); the mode line gains `zoom` and `find` spans (protocol
roles, faces, core spans that appear only when they have something to say); the
prompt's annotation and the close mark get faces and the window installs an
interaction sheet for hover; and `open` searches the engine a new
`search-engine` config row names (duckduckgo by default, startpage, wikipedia or
google).

`v0.54.0` closes M6-04 and M7-06 (ADR-079).

`host/crates/anansi-host/tests/view_frame.rs` drives a real WebKit page through
`FrameBackend` over the `Screencast` surface -- attach, load, the downloaded
bitmap's size and the page's own background colour, pointer/key/text through the
backend, a resize, and one screencast line per present -- and
`maak conformance-webkit` runs it with the same named skip, which is the check
M6-04 left open.

The socket reads `SO_PEERCRED` through `anansi-platform` and the handshake
refuses a peer from another user before it may say hello
(`HandshakeError::ForeignPeer`); `platform-linux` reports `peer-credentials` as
the one service row it answers.

A mode's capabilities are the closed five (`(mode-capability-vocabulary)`),
asked for on first enable and granted for the session, with `describe-mode`
printing what was granted.

And the configuration language is a positive allow-list (`%language-names`)
whose evaluation is bounded in wall-clock time, a loop being a fatal `timeout`
finding.

`v0.53.0` settles M9-10 and M9-04 (ADR-076, ADR-078).  `webkit_bench` gains the
attach/destroy `churn` soak of 60 cycles beside the navigation soak, judged by
M7-02's 15% threshold, and `Verdict::sentence_over` names the unit a soak's
samples counted.

The window's input method is a named, measured limitation rather than a
producer: a `GtkIMContext` on the key controller makes GTK 4.22 consume
printable keys as commits -- the gate's `tests/windowed.rs` caught a typed `t`
arriving as `Ime(Commit)` with no page key press -- and the core's compiled
keymap binds bare `g`, `R`, `H` and `L`, so the window attaches none and
composition waits for the page to own the method (#36).

And `webkit-webdriver` is retired: the spike under `reports/webdriver-spike/`
measured that it needs a display and has no endpoint for any row M9 was measured
on, so `maak conformance-webkit`, `maak webkit-probe` and `maak bench-webkit`
with their named skips are the CI and headless contract.
