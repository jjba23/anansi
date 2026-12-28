# ADR-072 — the WebKit budgets are measured on the host frame clock

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#38, M9-09; settles the performance chapter's WebKit budgets row for Linux)
- Related: ADR-064 (the WebKit adapter is an in-process GTK view), ADR-044 (page
  pixels in the window), ADR-045 (page input crosses the window), ADR-041 (the
  CEF distribution is pinned and fetched)

## Context

the performance chapter's M9 gate says "WebKit budgets on Linux", and the gates' gate as it
runs today measures only the host seams with the scripted double: startup, the
IPC round trip, prompt ranking, the chrome seam and the three present backends
(`maak bench`, `config/budgets.scm`, `scripts/budget-gate.scm`).  The WebKit
adapter landed in v0.43.0 with no budget row of its own, so a change that made
the real engine's snapshots or its frame clock slower had nothing to trip.

Three things are true of the real adapter and not of the scripted double, and
each decides how its number has to be taken:

- **A view is a GTK widget with a mapped off-screen surface** (ADR-064).  A
  frame comes from `webkit_web_view_get_snapshot`, is downloaded from a
  `GdkTexture` to premultiplied BGRA and resampled to the contract's
  `device_size`.

  None of that exists on the scripted engine, and its cost is the adapter's, not
  the host's.
- **Input is delivered on the host's frame clock.**

  `serve::pump` is a 16 ms `tokio::time::interval`: each tick pumps the engine,
  takes its frames and then drains the window's input, so ADR-045's promise is
  "at most one tick per event" plus the ticks a snapshot needs.

  A number taken by polling `take_frame` in a tight loop would report the
  snapshot alone and quietly discount the clock the user actually waits on.
- **The engine renders in helper processes.**

  Memory a leak would hold lives in the whole process tree, not in the host's
  own resident set, and M7-02 already settled how such a soak is shaped and
  judged (`anansi_host::soak`: samples every 50 navigations, the first one after
  warm-up, a 15% growth threshold).

## Options

1. **Measure the adapter inside `anansi-engine-webkit`.**

   The harness would need the host's frame interval and the M7-02 soak rule, and
   `anansi-host` already depends on the adapter: the dependency cannot run the
   other way, and copying the 16 ms and the 15% into a second crate would be two
   numbers with one name.
2. **Extend `maak bench` with a second artifact and a `--webkit` flag on the
   gate.**

   The walking skeleton is deliberately engine-free and runs on every machine;
   one artifact that may or may not hold WebKit rows would make the scripted
   gate's shape depend on whether a browser was installed.
3. **Put the WebKit harness in `anansi-host` as a second example and a second
   artifact, and give the gate a `--webkit` suite in the same baseline file.**

## Decision

**Option 3.**

- **The harness is `host/crates/anansi-host/examples/webkit_bench.rs`**
  (`[[example]]` with `required-features = ["webkit-runtime"]`), built in
  release by `maak bench-webkit`.

  It drives the real `WebKitEngine` at 1280x720, scale 1.0, and writes
  `reports/bench/webkit.json`:

  - `webkit.first-frame` -- a fresh view attached, navigated to a `data:` page,
    waited for its load to finish and for the first resampled snapshot;
  - `webkit.snapshot` -- one loaded view marked dirty with the frame path's own
    `set_view_rect` and the time until `take_frame` delivers the new frame;
  - `webkit.input-to-frame` -- typed text and a press/release click delivered
    after a tick of a `FRAME_INTERVAL` (16 ms) clock that drains events and
    takes frames exactly as `serve::pump` does, timed to the next `take_frame`;
    the field's value is checked afterwards so a frame for an ignored input
    cannot count;
  - `webkit.attach` and `webkit.destroy` -- one fresh view's setup and teardown,
    each its own histogram;
  - `memory` -- two views navigated `ANANSI_SOAK_NAVIGATIONS` times (200 by
    default) in alternation, a frame taken after each load, sampled with
    `anansi_host::soak::sample_tree` every 50 navigations and judged by
    `soak::evaluate` against the same 15% threshold.

  The process-tree sampler moves into `anansi_host::soak` so `examples/soak.rs`
  and this harness count the same thing.
- **`anansi_host::bench` owns the histogram.**

  The nearest-rank percentile rule (with 300 samples, p95 is the 285th) moves
  out of `examples/bench.rs` into the library so both artifacts are read with
  one arithmetic and the budget gate compared two artifacts the same way.
- **`config/budgets.scm` gains `webkit-scenarios`, one millisecond ceiling per
  path**, and `scripts/budget-gate.scm` gains `--webkit`: it selects that list,
  defaults to `reports/bench/webkit.json`, and maps `webkit.<path>.p95_ms` to
  the artifact's `<path>` with hyphens as underscores.

  The 10% tolerance, the `UNMEASURED` rule (a row an artifact does not carry is
  a failure, not a pass) and the seeded-regression proof are the walking
  skeleton's, over this suite too; `maak budget-seed` seeds both.
- **The ceilings sit beside a measured run with roughly three times the headroom
  the walking skeleton's do**, and the numbers are recorded in `docs/quality.md`
  the gates rather than only in this file.

  They are ceilings for the path, not a claim that a WebKit snapshot costs what
  this machine measured.
- **A machine without WebKit or a display gets a named skip, never a number.**

  `maak bench-webkit` skips when `webkitgtk-6.0.pc` is not on pkg-config's path
  or when there is no `DISPLAY`/`WAYLAND_DISPLAY` and no `xvfb-run`; the harness
  itself prints `skipped:` and writes no artifact when GTK cannot open a
  display, and the task compares no budget in that case.

  The CI workflow runs it as its own job, with the same skip rule as the WebKit
  conformance job.
- **The windowed native shape has its own suite (#48, ADR-080).**

  `maak bench-webkit-native` measures `anansi-window --engine webkit` through
  the engine-control wire into `reports/bench/webkit-native.json`, and
  `scripts/budget-gate.scm --webkit-native` compares `webkit-native-scenarios`
  with the same tolerance, `UNMEASURED` rule and seeded proof; the off-screen
  suite above is unchanged.

## Consequences

- **A regression in the real WebKit path fails a gate that needs no browser.**

  `maak ci` still proves the ceilings catch a seeded 1.11x regression and a
  missing row through `host/crates/anansi-host/tests/budget.rs`; the measurement
  itself runs on a machine with WebKitGTK through `maak bench-webkit` and the CI
  job.
- **The frame clock is part of the input-to-frame number.**

  The harness ticks at `anansi_host::serve::FRAME_INTERVAL` and delivers input
  the way `serve::pump` drains it, so its latency is the clock plus the engine's
  snapshot and not a tighter loop this tree never runs.
- **Memory is measured by M7-02's rule, not a second one.**

  The artifact's `memory` block has M7-02's fields (`navigations`, `views`,
  `sample_every`, `threshold_percent`, `samples`, `verdict`) and the same
  sentence, so a person compares a WebKit soak and a Chromium soak the same way.
- **The gate's script gains a second suite without a second rule.**  Everything
  the gates say about ceilings, tolerance, `UNMEASURED` and re-approval holds
  for `webkit-scenarios` unchanged.

## What this does not decide

Video and audio pacing, IME composition, fractional scaling or memory under
those workloads (M9-10/#41); whether the WebKit view is embedded as a native
widget in the chrome window (M9-07/#36); `webkit-webdriver` as a CI fallback
(M9-04/#40); or any Chromium or platform budget row.

A change to a ceiling is still a pull request that edits `config/budgets.scm`,
with the measured numbers updated in `docs/quality.md`.
