# ADR-034 — two display backends, and the Linux default is `texture`

- Status: accepted
- Date: 2026-12-04
- Milestone: M0-11 (backend bake-off), with M0-05's and M0-06's seams
- Related: ADR-005 (engines), ADR-009 (CEF process model), ADR-021 (the core is
  OS-neutral), ADR-030 (Chromium is required, CEF the portable embedding),
  ADR-041 (the CEF distribution), ADR-042 (the CEF thread)

## Context

README.md the display backends name three display backends and says the default
is per platform and *measured*: `native` (the engine owns a child surface in the
host window), `texture` (the engine renders off-screen and the host composites
its frames) and `frame` (a serialised screen for tests and SSH).

M0-11 asks for `native` versus `texture` on Linux — startup, first paint, input
latency, scroll and video pacing, CJK IME, packaging size, host LOC — and for
the chosen default to be written here.

What the tree actually has at M0, measured rather than assumed:

- the **CEF adapter** is real and windowless: it creates an OSR browser, loads a
  page, reports title/URL/load, evaluates script, accepts pointer/key/text/IME,
  produces frames, and plays video (`maak cef`);
- the **two backends** implement the whole `ViewBackend` contract over a
  recording surface.

  Their *bodies* — a child CEF view and a GPU composite — are not built, because
  no M0 task owns that integration (M0-05 owes the seam and says so in its
  `TODO(M0-06)`, and M0-06 closed with the OSR adapter);
- the **capability sets** are complete and differ in exactly the places the spec
  says they should.

So the honest M0-11 is a bake-off of the facts that exist: the seam's cost under
one identical workload, the capability difference that decides which backend can
serve which chrome feature, the real engine's own numbers, the platform
constraints under both Wayland and X11, and the packaging/size columns.

The numbers below are `maak bakeoff` (`reports/bakeoff/bakeoff.json`) and
`maak cef` (this session, Wayland, Chromium 158.0.6, debug build).

## Measured

The seam, 300 samples per row, same scripted page, same workload for both
backends (`native` then `texture`):

| Column | `native` | `texture` |
|---|---:|---:|
| attach | 0.012 ms | 0.002 ms |
| present p50 / p95 / p99 / max | 0.00013 / 0.00022 / 0.0018 / 0.0056 ms | 0.00013 / 0.00019 / 0.0015 / 0.0074 ms |
| forwarded key p50 / p95 / p99 | 0.00013 / 0.00016 / 0.00028 ms | 0.00013 / 0.00016 / 0.00033 ms |
| forwarded wheel p50 / p95 / p99 | 0.00009 / 0.00010 / 0.0014 ms | 0.00009 / 0.00011 / 0.0014 ms |

The seam is the same code in both (`anansi_view::Attachments`), so the numbers
are the same to the noise floor. **The contract costs nothing measurable; the
choice is made by capability and platform, not by these times.**

The engine, through the one body that exists (OSR, `cef-probe`):

| Fact | Value |
|---|---:|
| navigate → load finished | 64.7 ms |
| load and one script evaluation → first frame | 44.8 ms |
| text forwarded → page shows it | 3.1 ms |
| 1 s VP8 fixture: media time / wall time | 0.201 s / 0.202 s (0.995×) |

These are the same for both display arms until a real compositing body exists:
the engine renders once, and the backend decides where the pixels land.

Size, from the same artifact:

| Column | Value |
|---|---:|
| host LOC (`host/crates/`, non-blank Rust) | 26,260 |
| core LOC (`core/`, non-blank Scheme) | 5,655 |
| both backend crates' LOC | 525 |
| debug host binary | 15,180,752 B |

## The capability matrix, which is the real argument

| Capability | `native` | `texture` | Who needs it |
|---|---|---|---|
| GPU import | no | **yes** | the host compositing page and chrome in one surface |
| over damage rectangles | no | **yes** | repainting a corner instead of the page |
| per-view scale | negotiated | **yes** | two views at different zooms in one window (M1-01) |
| overlays | no | negotiated | prompt rows and hint badges above a page (M2) |
| video | yes | yes | both present it |
| HDR | no | negotiated | per compositor, per engine |
| accessibility | negotiated | no | the child view inherits the engine's platform widget; the texture path needs a host export that does not exist |
| input protocol | no | no | `view-frame`'s serialised path, not these |

`native` cannot repaint a rectangle it is not told about and cannot scale one
view away from the window's scale, so the chrome's own overlays (prompt, hints,
tab strip) would need a second surface in the same window.

`texture` can do all three and has the richer contract; what it lacks is an
accessibility export, which ADR-021 already assigns to the host's a11y module
(M7-03) rather than to a backend.

Platform: CEF's windowed (child-view) mode needs a platform window handle, so on
a Wayland session it runs under XWayland, with the scaling and IME consequences
that implies; the OSR path is windowless and therefore identical under Wayland
and X11. This checkout was developed and measured on Wayland.

## Decision

1. **`texture` (CEF off-screen rendering) is the Linux display default for 1.0.**
   It is the only arm that runs unchanged under both Wayland and X11 with the
   pinned CEF, it owns damage rectangles and per-view scale that the chrome and
   M1's splits need, and its seam cost is indistinguishable from `native`'s.
2. **`native` stays in the tree** as a first-class backend with its capability
   set, and becomes the X11 default only if a windowed CEF body is built and
   beats the texture path on first paint and input latency *with numbers*.

   That body is not a task in M0; adding it changes the engine↔view seam (the
   engine needs a parent handle the current contract does not carry), so it is
   an ADR first.
3. **`frame` stays the test/SSH backend** and is not in this decision's scope.
4. The bake-off harness (`maak bakeoff`, `reports/bakeoff/bakeoff.json`) is the
   reproducible form of the numbers above and stays in the tree; the engine arm
   stays `maak cef`.

## Consequences

- M0-11's deliverable is this record plus the harness; the milestone text now
  says which columns are measured and which wait for a windowed body, instead of
  implying a comparison the tree cannot run.
- The window work that starts after M0 composites OSR frames, which means the
  host owns the surface and can draw chrome above the page; the native arm does
  not have to be finished before a window exists.
- The accessibility gap of the texture path is real and is M7-03's, not a
  reason to pick the arm that cannot repaint a corner.
- If CJK IME under OSR fails on a distribution (M7-04's matrix), that is
  evidence to revisit — for that platform and that compositor, not for Linux as
  a whole.
