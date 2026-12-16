# ADR-076 — `webkit-webdriver` is retired: the real adapter and its named skip are the CI and headless path

- Status: accepted
- Date: 2026-12-15
- Milestone: M9 (#40, M9-04's second half)
- Related: ADR-064 (the WebKit adapter is an in-process GTK view), ADR-041
  (CEF distribution), ADR-072 (the WebKit budgets), `docs/host.org` 6.3

## Context

M9-04 had two halves.  The first landed in v0.43.0: a build without WebKitGTK
still compiles (`webkit-runtime` is off by default) and `maak
conformance-webkit` prints a named skip when `webkitgtk-6.0.pc` is absent.  The
second — a `webkit-webdriver` fallback for a machine that can package
`WebKitWebDriver` but not the development files, or for a headless CI runner
that wants a browser without a display — was left open as #40, with the
question "does it earn its keep now that the real adapter has a conformance
driver and a probe?" and `docs/host.org` 6.3's warning already written down:
WebDriver exposes a subset (no content blockers, no native permission or
download policy, no inspector control) and is a second browser stack.

The spike in `reports/webdriver-spike/` asked WebKitWebDriver 2.50.3, on this
machine's pinned Guix shell, the questions the issue names.  Its transcript is
`reports/webdriver-spike/spike.log`, the driver's own output beside it, and the
no-display run is `spike-nodisplay.log`:

| Question | Answer |
|----------+--------|
| Can it start a session? | yes, `browserName: MiniBrowser`, `browserVersion: 2.50.3`, `platformName: linux`, `setWindowRect: true` |
| Load, read and evaluate | yes: a `data:` page navigates, `GET /title` and `/url` answer, `execute/sync` returns the heading's text |
| Find and drive input | yes: a CSS selector finds the field, `POST /element/{id}/value` types into it, the page reads the text back; clicking a button on a `file://` page flips the title to `clicked` |
| Screenshot | yes: a 29 KB PNG, header checked |
| Frames/tabs | `POST /window/new` opens a second tab and answers a window handle; `GET`/`POST /window/rect` resize the window to 640×480 |
| Content blockers | no endpoint — `unknown command` |
| Permission prompt | no endpoint — `unknown command` |
| Web Inspector | no endpoint — `unknown command` |
| Accessibility tree | no endpoint — `unknown command` |
| Print to PDF | no endpoint — `unknown command` |
| Download behaviour | no endpoint — `unknown command` |
| Request interception | no endpoint — `unknown command` |
| Cookies | `POST /cookie` answered success on a served `http://127.0.0.1` page and `GET /cookie` read back an empty list |
| Does it need a display? | yes: with `DISPLAY` and `WAYLAND_DISPLAY` unset the session request timed out after 30 s and the driver logged `Gtk-WARNING: Failed to open display` |

## Decision

**The `webkit-webdriver` fallback is retired.**  The supported CI and headless
path for the WebKit engine is the real in-process adapter and the named skips
the tree already has:

- `maak conformance-webkit` drives `anansi-engine-webkit` through the engine
  contract, and prints its named skip when `webkitgtk-6.0.pc` is not on
  pkg-config's path or when neither a display nor `xvfb-run` exists;
- `maak webkit-probe` checks the adapter's capabilities against real pages, and
  `maak bench-webkit` measures its budgets — both skip by name on the same
  terms (ADR-072);
- `maak ci` builds the crate without WebKitGTK, and `--engines`,
  `--doctor` and `--capabilities` answer from the always-compiled audit.

No `webkit-webdriver` adapter, driver or dependency is added, and `docs/host.org`
6.3 no longer offers it: it names the real adapter's conformance path and its
named skip as the contract (this ADR).

## Why

- **It is not headless.**  The one job a fallback was for — a runner with a
  browser and no display — is the job the spike refused: without a display the
  session never opens.  A runner with `xvfb-run` can run the real adapter and
  its probe, which reaches strictly more of the contract.
- **It covers the smallest half of the capability table.**  Everything M9 was
  measured on — content blockers, permissions, downloads and their
  cancellation, the Web Inspector, the AT-SPI accessibility tree, headless PDF,
  preloads, per-view sessions and ITP — has no WebDriver endpoint at all.  An
  adapter behind it would pass the load/evaluate/find/type/screenshot rows of
  the conformance suite and refuse the rest by name, which is a second adapter
  whose every interesting row says no.
- **A second browser stack is a second policy surface.**  WebDriver drives a
  stock MiniBrowser whose content-blocker store, permission policy and download
  handling are its own; the tree would have to re-implement M9-03's filter
  store, permission queue and download destination policy on top of an API that
  cannot express them.
- **The gap it was meant to cover is already named.**  A machine with
  WebKitGTK's runtime but not its development files can still build the tree
  (`webkit-runtime` is off by default); what it cannot do is link the adapter,
  and the conformance task and the probe say so in one sentence each.

## Consequences

- #40 closes with this ADR; M9-04's first half (the feature-gated build and
  the named skip) stands as the whole task.
- `docs/host.org` 6.3's "Control" bullet names the real adapter and this ADR
  instead of promising a WebDriver adapter; `docs/quality.org` 9 names the same
  contract in its CI list.
- The spike's scripts and transcripts stay under `reports/webdriver-spike/`
  (git-ignored, like every artifact), so the measurement can be repeated
  against a later WebKitGTK without rediscovering the two environment facts it
  found: the driver needs a display, and the web process's bubblewrap sandbox
  refuses a locale directory that is a symlink (`GUIX_LOCPATH` must name a real
  one or the session dies before it navigates).
- Nothing in the capability table moves: the WebKit rows, `--engines` and
  `--capabilities` are unchanged, because no capability was ever answered by
  WebDriver.

## What this does not decide

Nothing about the native widget question (#36, decided in ADR-080 in v1.1.0) or the GStreamer
packaging gap ADR-075 records; no Chromium row.  If a later WebKitGTK ships a
WebDriver that can answer permissions, content blockers and PDF, the question
can be reopened from the spike's transcript — but it would still be a second
stack with its own policy, and the real adapter would still be the one that
`maak ci` trusts.
