# ADR-078 — WebKit's attach/destroy churn is soaked, and the chrome window cannot own a composing input method

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#41, M9-10's remaining half; M7-04's window half stays open)
- Related: ADR-045 (page input crosses the window), ADR-048 (the live window
  routes the compiled keymap), ADR-064 (the WebKit adapter is an in-process GTK
  view), ADR-072 (the WebKit budgets), ADR-075 (M9-10's first half)

## Context

ADR-075 parked three things of M9-10 by name:

- the chrome window's `GtkIMContext` producer — the wire (`page_input.rs`), the
  host (`Browser::input`) and both real adapters already carried all three
  `ImeEvent` phases, and `docs/quality.org` 7.5's matrix said outright that the
  window connected no input method, so a composition on Wayland or X11 could not
  start;
- drawing a pre-edit in a WebKit page, which no WebKitGTK API does from outside
  the widget;
- a bounded attach/destroy churn soak beside the navigation soak, so a tab opened
  and closed is judged by the same rule as a page navigated.

`docs/quality.org` 7.5's rule, and #41's own "done when", is that each of these
becomes a check **or a named, tested limitation**.  The churn soak is the check.
The input method is the limitation, and it is measured below.

## Decision 1 — the WebKit churn soak is 60 attach/destroy cycles judged by M7-02's 15%

`host/crates/anansi-host/examples/webkit_bench.rs` gains a sixth scenario,
`churn`: `CHURN_CYCLES` (60) views attached, navigated to a `data:` page, waited
for their load, framed and destroyed — one tab opened and closed per cycle, with
a fresh view id each time so a map entry a destroy failed to remove cannot be
answered by a reused one.  The process tree is sampled every `CHURN_SAMPLE_EVERY`
(10) cycles with `anansi_host::soak::sample_tree` and judged by the same
`soak::evaluate` and the same 15% threshold as the navigation soak — one rule,
not a second one; `Verdict::sentence_over` names the unit the samples counted
(`cycles`, where the navigation soak's line says `navigations`).  The artifact
carries it under `churn` beside `memory`, and a run over the threshold fails
`maak bench-webkit` the way the memory soak does.

The navigation soak keeps two views alive and moves them; the churn soak opens
and closes tabs, which is where a leaked session, web process or GTK window
shows up.

## Decision 2 — the chrome window attaches no input method, because a GTK one takes the keymap's keys

The producer was written, wired and reverted in the same release: the
measurement is the decision.

**What was tried.**  A `GtkIMContext` made the page area's client widget and
handed to the window's `EventControllerKey` with `set_im_context`, so GTK
offered every key to the method before the controller reported it, and the
method's `commit`, `preedit-changed` and `preedit-end` became `PageEvent::Ime`
through the window's one `Outbox` for the focused view.  It was done twice: with
`GtkIMMulticontext` (the display's input method — XIM on X11, ibus or fcitx where
the session names one) and with `GtkIMContextSimple` (dead-key composition only),
on the assumption that the simple context would pass ordinary keys through.

**What GTK 4.22 does.**  Both contexts *consume* a printable key and emit
`commit`.  The gate caught it: `host/crates/chrome/tests/windowed.rs` types `t`
through XTest while the `C-x` panel is up and requires the key to reach the page.
With the method attached, the host received

```
PageInput { view: 2, event: Ime(Commit { text: "t" }) }
```

and no `PageEvent::Key` at all — the key never became a key press, so it never
reached the core's compiled keymap (`key-pressed` is emitted only when the method
does not consume the key, and here it did).

**Why that is not acceptable.**  The window keeps no keymap of its own: the core
owns the compiled map, and every key the page area sees is a key the host has not
claimed (ADR-045, ADR-048).  The shipped `emacs` scheme binds bare `g` (reload),
`R` (restart), `H` (back) and `L` (forward), and the `cua` scheme binds bare `R`
and `C-g` beside its chords.  With a method attached those bindings would never
fire — typing `g` into a page would go to the page as text and the keymap would
never see the key.  A browser may give a method ordinary keys because its
shortcuts are chords; this one's map is not only chords.

**The decision.**  The window attaches no input method.  `PageEvent::Ime` keeps
its producer at the wire, the host and both adapters; the WebKit adapter's
`ime(Commit)` is proved by the probe (ADR-075) and the adapter's pre-edit stays
the named limitation it was.  Composition for a page needs the *page* to be the
widget whose input method owns it, which is what the native WebKitGTK widget of
#36 would bring: there the `WebKitWebView` composes with its own context and the
window's controller keeps only the chords it claims.  A second way — a two-pass
protocol where the core's map is consulted before the method — is a design
decision bigger than this ADR and no part of M9.

**What is tested.**  `tests/windowed.rs` still proves that a typed key reaches
the page as a key press and its text, which is the assertion that failed with a
method attached and is the regression guard for any later attempt.
`docs/quality.org` 7.5's matrix names the limitation and its reason, and #11
carries it beside the fractional-scale and bidi rows.

## Evidence

The 2026-12-15 run of `maak bench-webkit` on this machine (Void Linux, x86_64,
WebKitGTK 2.50.3, the pinned Guix shell):

| Scenario | p50 ms | p95 ms | p99 ms | ceiling ms |
|----------+--------+--------+--------+------------|
| `webkit.first-frame` | 224.8 | 246.7 | 305.6 | 1000 |
| `webkit.snapshot` | 48.0 | 51.6 | 52.8 | 160 |
| `webkit.input-to-frame` | 63.9 | 65.6 | 71.6 | 220 |
| `webkit.attach` | 11.2 | 26.3 | 27.0 | 80 |
| `webkit.destroy` | 4.3 | 9.7 | 17.9 | 40 |

The memory soak in the same run: 200 navigations over two views, 659.2 MiB to
660.4 MiB across 14 processes, growth 1.2 MiB (0.2%), within the 15% threshold.
The churn soak: 60 cycles, 7 processes, 455.3 MiB at the first sample (after ten
cycles) to 454.1 MiB at the last — memory *fell* 1.2 MiB (0.3%), within the
threshold, and the process count did not move.

## Consequences

- `docs/quality.org`'s *WebKit budgets (M9-09)* section records the churn soak and
  its numbers; `config/budgets.scm` says that both soaks are judged by the
  threshold and have no millisecond row.
- `docs/quality.org` 7.5's matrix rows for composition on Wayland and X11 name
  the limitation, the measurement and the reason, and point at #36.
- #41 closes with this ADR and ADR-075: video, IME, fractional scaling and memory
  are each a check or a named, tested limitation.
- Nothing in the capability table moves: an input method is the window's, and the
  engine's `ime` call is unchanged.
- The revert leaves no dead code: the phase-translation helper and its test went
  with the producer, and the wire, host and adapter code they exercised is
  unchanged from v0.52.0.

## What this does not decide

The native widget (#36) and with it a page-owned input method; drawing a pre-edit
in a WebKit page; bidi, monitors or fractional rendering (M7-04's remaining
rows); any Chromium row.

## Update — ADR-084

M7-04 (#11) settled the rows this record left open.  The chrome window attaches
an input method again, through ADR-078's second way: the host derives the set
of chords the core's compiled grammar claims at the current prefix
(`Router::claimed_next`) and sends it with the window state, and the window
consults that set before its `GtkIMMulticontext` sees a key — a claimed key
cancels the composition and reaches the router, an unclaimed key is composed or
typed, and GTK's ordinary commit of a key's own character is passed through as
the key and text it always was.  WebKit draws the pre-edit and inserts the
commit through a page-owned `WebKitInputMethodContext`; the display's scale and
monitors travel from the window to the host (`display <json>`), off-screen
WebKit renders at device pixels instead of resampling, and `resources/fixtures/bidi.html` is the bidi fixture the WebKit probe lays out.
See ADR-084 for the decisions and the evidence.
