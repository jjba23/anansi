# anansi — Roadmap and task tracking

*The plan lives in GitHub; this file is the map*

# Where the work is tracked

The task list is not a document in this tree.  Every open task is a GitHub
issue, grouped by the milestone that finishes an engine, a platform or a release
line.  A task keeps its stable id (`M6-01`) in the title and
in the branch, so old references still resolve.

| Milestone | Tracking issue | Tasks |
| --- | --- | --- |
| M6 -- Chromium parity, headless, site crawl | [#23](https://github.com/jjba23/anansi/issues/23) | [#1](https://github.com/jjba23/anansi/issues/1)–[#7](https://github.com/jjba23/anansi/issues/7), [#30](https://github.com/jjba23/anansi/issues/30) |
| M7 -- Performance, accessibility, hardening | [#24](https://github.com/jjba23/anansi/issues/24) | [#8](https://github.com/jjba23/anansi/issues/8)–[#12](https://github.com/jjba23/anansi/issues/12), [#42](https://github.com/jjba23/anansi/issues/42) |
| M8 -- Packaging and 1.0 | [#25](https://github.com/jjba23/anansi/issues/25) | [#13](https://github.com/jjba23/anansi/issues/13)–[#17](https://github.com/jjba23/anansi/issues/17), [#43](https://github.com/jjba23/anansi/issues/43)–[#44](https://github.com/jjba23/anansi/issues/44) |
| M9 -- WebKit on Linux | [#18](https://github.com/jjba23/anansi/issues/18) | [#34](https://github.com/jjba23/anansi/issues/34)–[#41](https://github.com/jjba23/anansi/issues/41) |
| Post-1.0 -- macOS, Windows, Servo, editor client | [#26](https://github.com/jjba23/anansi/issues/26) | [#19](https://github.com/jjba23/anansi/issues/19)–[#22](https://github.com/jjba23/anansi/issues/22) |

The [milestone list](https://github.com/jjba23/anansi/milestones) is the
progress view.  A tracking issue opens with the goal, the task checklist and
the exit criteria; each task issue holds its scope and its "done when".

# The active plan (2026-12-30, v1.1.35)

anansi is on the 1.x line: `v1.1.0` is the first 1.x tag, M8's packaging is what
1.0 asked for, and the line has run to `v1.1.40` since.  What is left of the
Linux line is the loose ends in M6/M7/M8 below.
The order below is what the tree expects next, not a promise of dates; each
issue is the authority on its own scope and "done when".

## M9 -- finish the WebKit adapter's named gaps (target 1.1.0)

| Order | Issue | Task | What settling it means |
| --- | --- | --- | --- |
| -- | [#35](https://github.com/jjba23/anansi/issues/35) | M9-06: export a WebKit page's accessibility tree | Settled in `v0.46.0` (ADR-067): the engine's own tree is read from the session's AT-SPI bus and reaches `view.command accessibility-tree`, and the probe requires a heading, a link and a button by role and name |
| -- | [#37](https://github.com/jjba23/anansi/issues/37) | M9-08: apply WebKit request rules beyond block | Settled in `v0.47.0` (ADR-068): block rules match the host a rule names, subresources included, and upgrade, redirect and headers are refused by name because WebKitGTK 2.50.3 parses its make-https and modify-headers actions and applies neither |
| -- | [#39](https://github.com/jjba23/anansi/issues/39) | M9-03: finish content blockers, ephemeral sessions and ITP | Settled in `v0.48.0` (ADR-069): a blocked request never reaches a local listener and arrives again once the rules are cleared, the saved filter is content-addressed and loaded rather than compiled, and every view's session has WebKit's Intelligent Tracking Prevention on, asserted by the probe |
| -- | [#38](https://github.com/jjba23/anansi/issues/38) | M9-09: add WebKit budgets on Linux | Settled in `v0.51.0` (ADR-072): `maak bench-webkit` measures the real adapter's first frame, steady snapshot, input-to-frame on the host frame clock, attach/destroy and a memory soak into `reports/bench/webkit.json`; `config/budgets.scm`'s `webkit-scenarios` holds a ceiling per path, the gate's `--webkit` suite compares them (seeded and `UNMEASURED` behaviour proved in `maak ci`), the CI job skips by name without WebKitGTK, and the numbers are in `docs/quality.md` |
| -- | [#41](https://github.com/jjba23/anansi/issues/41) | M9-10: verify WebKit video, IME, fractional scaling and memory | Settled in `v0.53.0` (ADR-075, ADR-078): the probe checks an IME commit, frames/input at scale 1.25/1.5 and video after `canPlayType` (a named skip naming the missing GStreamer plugins), and the WebKit bench soaks 60 attach/destroy churn cycles under M7-02's 15% threshold; the window's input method is a named, measured limitation -- a `GtkIMContext` on the key controller has GTK 4.22 consume printable keys as commits, which would take the core's bare-letter bindings (`g`, `R`, `H`, `L`) with it, so the window attaches none and composition waits for the page to own the method (#36) |
| -- | [#40](https://github.com/jjba23/anansi/issues/40) | M9-04: decide `webkit-webdriver` for CI/headless | Settled in `v0.53.0` (ADR-076): a spike against WebKitWebDriver 2.50.3 shows it can navigate, evaluate, find, type, click and screenshot and answers `unknown command` to every row M9 was measured on, and that it needs a display anyway; the fallback is retired and `maak conformance-webkit`, `maak webkit-probe` and `maak bench-webkit` with their named skips are the CI and headless contract |
| -- | [#36](https://github.com/jjba23/anansi/issues/36) | M9-07: embed a native WebKitGTK widget in the chrome window | Settled in `v1.1.0` (ADR-080): a windowed WebKit session hosts the adapter in the window -- `anansi-window --engine webkit` -- and each view's `WebKitWebView` is a child of the page area at its pane's rectangle, driven by the host over an engine-control wire on the window's own pipe (request and answer by id, events and download reports pushed, no frames at all); the off-screen adapter stays the shape for every session with no window, and the accessibility export works in both shapes through each pane wrapper's per-view accessible name (#45, ADR-080) |

#34 (M9-05, the headless PDF writer) closed in `v0.45.0` (ADR-066), #35
(M9-06, the page's accessibility tree) in `v0.46.0` (ADR-067), #37 (M9-08,
request rules beyond block) in `v0.47.0` (ADR-068), #39 (M9-03, the content
blocker's store, sessions and ITP) in `v0.48.0` (ADR-069), #38 (M9-09, the
WebKit budgets) in `v0.51.0` (ADR-072), #41 (M9-10) and #40 (M9-04) in `v0.53.0`
(ADR-075, ADR-076, ADR-078), and #36 (M9-07, the native widget) in `v1.1.0`
(ADR-080).

Every one of M9's ten task lines is closed and #18's exit criteria are verified;
the milestone's release is 1.1.0.

## The Linux loose ends beside M9 (M6/M7/M8)

| Issue | Task | What settling it means |
| --- | --- | --- |
| [#4](https://github.com/jjba23/anansi/issues/4) | M6-04: headless `view-frame` | Settled in `v0.54.0`: a real WebKit page is driven through `FrameBackend` by `host/crates/anansi-host/tests/view_frame.rs` (attach, load, the downloaded bitmap's size and the page's own background colour, pointer/key/text through the backend, a resize, and one screencast line per present), run by `maak conformance-webkit` with the same named skip; the scripted double's half is `view-frame/tests/backend.rs` in `maak ci` |
| [#2](https://github.com/jjba23/anansi/issues/2) + [#28](https://github.com/jjba23/anansi/issues/28) | M6-02: required Chromium conformance gate | The byggsteg runner image carries the toolchain and the pinned CEF distribution; a planted adapter regression fails the job.  The tree's half is done: `v1.1.19` made `.github/workflows/ci.yml` a valid workflow again (`continue-on-error` on a job that calls a reusable workflow had failed every run in zero seconds with no jobs since `v1.1.8`), so the jobs exist again and what is left is the image |
| [#10](https://github.com/jjba23/anansi/issues/10) | M7-03: accessibility | Settled in `v1.1.8` (ADR-081): Chromium's page tree comes from CEF's windowless accessibility handler (the `m7_03` real-browser check requires a heading, a link and a button by role and name), the engine capability matrix's accessibility row and `--capabilities` are `yes`, and the chrome's smoke test walks the accessibility bus the way a screen reader does (a named skip without one) |
| [#11](https://github.com/jjba23/anansi/issues/11) | M7-04: IME, scaling, monitors, bidi | Settled (ADR-084): two-pass composition in a page (the host sends the core's claimed chords with every window state; the window's `GtkIMMulticontext` sees only unclaimed keys and WebKit draws the pre-edit and inserts the commit through a page-owned `WebKitInputMethodContext`), the window reports its surface's scale and monitors (`display <json>`) so pages render at device pixels, the monitor model, and `resources/fixtures/bidi.html` |
| [#42](https://github.com/jjba23/anansi/issues/42) | M7-06: security follow-ups | Settled in `v0.54.0` (ADR-079): the socket reads `SO_PEERCRED` through `anansi-platform` and refuses a peer from another user before the hello (R-2); a mode's capabilities are the closed five, a prompt on first enable and a session grant `describe-mode` prints (R-3); the configuration language is a positive allow-list and its evaluation has a wall-clock bound (R-1). R-4's client-wire half is tracked in #22 (M13); module-level capability enforcement stays a later decision |
| [#43](https://github.com/jjba23/anansi/issues/43) | M8-06: package the pinned CEF runtime | Settled in `v1.1.13` (ADR-088): `anansi-cef` in `cef.scm` and `cef.nix` pins the archive by SHA-256, unpacks it into the layout `cef-dll-sys` reads, and both browser packages link `cef-runtime`, install the runtime's resources beside the binaries and name it as `ANANSI_CEF`, so an installed `anansi --engines` answers chromium available with no cache and no network -- proved by the extended `maak guix-package`/`nix-package` smoke and by `maak packaged-conformance` |
| [#44](https://github.com/jjba23/anansi/issues/44) | M8-07: distribution repository package | Debian and Void recipes are in `packaging/`, `maak debian-package` builds and smokes the extracted `.deb` tree, `maak void-package` builds and checks the `.xbps` version, both skip by name when their tool or checkout is absent, `maak release-check` reads both versions, and the manual names them; a real package build remains gated on an image that carries debhelper or xbps-src, and the Void task does not unpack or smoke the `.xbps` yet (ADR-102).  The Flatpak landed in `v1.1.38` (M8-08, ADR-108): `packaging/flatpak/org.jointhefreeworld.anansi.yml` builds the browser into the GNOME 51 runtime with WebKitGTK, `maak flatpak-package` builds, smokes and bundles it, and `maak release-check` reads its metadata's newest release; RPM and Arch are absent, and there is no Flathub submission |

## Follow-ups filed after v1.1.1

The v1.1.0 and v1.1.1 cycles left five issues of their own, grouped under the
**WebKit follow-ups (post-1.1.0)** milestone and M7/M8 where they belong; none of
them holds a release:

- [#45](https://github.com/jjba23/anansi/issues/45): settled in `v1.1.6` -- each pane wrapper is a labelled accessible
  group (`anansi webkit view <n>`), so the native shape exports each view's own
  page tree and a split returns both (ADR-080's one named gap);
- [#46](https://github.com/jjba23/anansi/issues/46): a docs-consistency gate -- links, ADR numbers, the
  setting and key tables, and the §3.6 matrix against the adapters' audits -- so
  the drift v1.1.1 fixed by hand cannot come back;
- [#47](https://github.com/jjba23/anansi/issues/47): settled in `v1.1.24` -- the pane-hosted shape's remaining
  controls are asserted in the window: save-page PDF and BMP, a pushed find
  and a zoom in the pane's pixels, a permission decision, a pushed
  `engine-download` report and a window refusing an unhostable `--engine`; the
  window's poll timer reads a shared busy cell so an engine call's nested pump
  no longer re-enters the host (ADR-080's amendment);
- [#48](https://github.com/jjba23/anansi/issues/48): settled in `v1.1.10` -- `maak bench-webkit-native` measures the windowed native session's first frame, input to paint and one call's round trip into `reports/bench/webkit-native.json`, and `webkit-native-scenarios` in `config/budgets.scm` gates them with `--webkit-native` (ADR-080);
- [#49](https://github.com/jjba23/anansi/issues/49): a golden-image check for the chrome, so a layout or theme change cannot
  pass the gate unseen.

## Pulled forward for v1.1.8: Servo's first slice and the engine presets

[#21](https://github.com/jjba23/anansi/issues/21) (M12, experimental Servo) was
started early as an opt-in experiment (ADR-082): `anansi-engine-servo` drives
`libservo` 0.9 on a software rendering surface behind the off-by-default
`servo-runtime` feature, marked experimental in `--engines` and `--doctor`,
never a release gate; the CI Servo job is non-blocking and `maak servo-probe` is
its evidence.

Beside it `anansi-host` names one feature preset per engine -- `chromium`,
`webkit`, `servo` or `all-engines` -- with the `maak build-chromium`,
`build-webkit`, `build-servo` and `build-all-engines` tasks; the default build
and the gate still carry no engine.

What is still M12's is the next slice: multiprocess, devtools, native find and
the other gaps ADR-082 names.

## Settled in v1.1.29: the docs read easier

A documentation release, with no change to the browser.  The README shows
`resources/anansi-squircle-small.png`, a 256x256 copy of the 1024x1024 logo at
39,545 bytes instead of 1,995,876, displayed at 128 points; its header states
what anansi is in one sentence and links Guile, Emacs, GTK 4, CEF, WebKitGTK,
Servo, nyxt, Vertico, Org, KeePassXC, Tor, AT-SPI, GStreamer, SQLite, Wayland,
X11, `guile-json`, pkg-config, veritas and the spider the browser is named for;
and the ADR row of the documentation table points at the index.

Every chapter, ADR and README was re-wrapped: long paragraphs break at sentence
boundaries and re-wrap at the house 80 columns, so no paragraph runs past four
lines or three sentences (paragraphs 2,924 to 5,251, the longest 40 lines to
13), and seven paragraphs whose `- item` runs had been flattened into one
sentence are bullet lists again.  The pass is text-preserving, leaves tables,
code fences, headings and blockquotes alone, and does not touch the generated
`docs/api.md`.

## Settled in v1.1.28: page ends in every scheme, and an opaque prompt panel

`scroll-to-top` and `scroll-to-end` are new core commands and are bound in every
scheme: `HOME`/`END` in emacs, cua and vi; `M-<`/`M->` in emacs,
`C-HOME`/`C-END` in cua, and `gg`/`G` in vi.

They evaluate one page script calling `window.scrollTo` on the document's
scrolling element and keep the horizontal position; a window with no page or no
view refuses by name.

The host's chord normalisation no longer adds `S-` to a shifted single character
(`H`, `!`, `M-<`), so those bindings and the existing uppercase ones route as
documented.

The prompt box carries the `anansi-prompt` class and the new `prompt` face gives
it an opaque light or dark surface with border, padding and radius, included in
the frosted-glass surfaces; `protocol/fixtures/keys-emacs.json` and
`policy.json` are regenerated and the palette golden is re-recorded.

`maak reshot` re-recorded the demo film and doc clips with the solid prompt
panel.

## Settled after v1.1.35: 1Password is a password backend

ADR-105 adds `make-onepassword-backend`, the `op-runner` process runner and the
`onepassword-vault` config row.  `op` handles sign-in itself; the adapter lists
Login items, matches the canonical website origin, edits the matching item or
creates a new one, and sends the item JSON template on standard input so the
secret is never an argument.  Fake `op` CLI runner tests cover list, save,
refusals and the argv/stdin split.  The tree's version stays `v1.1.35` until a
release cuts it.

## Settled after v1.1.35: adblock site scopes, path and option matchers, and allow rules

Issue [#57](https://github.com/jjba23/anansi/issues/57) extends the `adblock`
compiler and the policy contract for site-scoped element hiding, literal path
prefixes, `$domain=`, first/third-party and resource-type matchers, and an
`allow` action that carves holes in matching blocks regardless of order.  The
bundle moves to version 3 and the engine-control wire to version 2; the
Chromium resource handler applies all five actions and matchers, WebKit applies
`block` and `allow` through content-filter triggers and refuses upgrade,
redirect, headers and mixed included/excluded page domains by name, and content
rules apply an optional page-hostname guard for scoped sheets, scripts and
preloads.  `adblock-skipped` now names `option`, `path`, `pattern`,
`cosmetic-extended`, `scriptlet` and `invalid`; the mode prompt reports block,
allow and selector counts; and the core, wire, policy, browser, Chromium and
WebKit checks cover the new shapes.  The tree's version stays `v1.1.35` until a
release cuts it.

## Settled after v1.1.35: user modes load from the config directory and reload applies the modes row

ADR-106 loads user mode files from `<config dir>/modes/*.scm`: sorted by name,
hidden and non-`.scm` files skipped, each new file evaluated once in a fresh
module with `(guile)`, `(anansi api)` and `session` bound, and a failed file
reported as a finding, rolled back across modes, commands, hooks, presets and
faces, and retried on the next reload.  The launcher passes the
resolved configuration directory as `ANANSI_CONFIG_DIR`; a run with a
configuration file uses its directory, and a run with no file still loads
`modes/` from the platform configuration directory.  `M-x reload-config`
scans for new mode files and applies the `modes` row to every open buffer:
added modes are enabled with their grants, configured modes dropped from the
row are disabled, manually enabled modes stay on, and failures are reported
without stopping the reload.  Tests cover the loader, the core's
config-directory fallback, the launcher's environment variable and reload
across buffers; the manual, extensions chapter, core chapter, repository map
and ADR index describe the path.  The tree's version stays `v1.1.35` until a
release cuts it.

## Settled in v1.1.48: a supervised filter-list refresh for adblock

Issue #60 closes (ADR-114).  `adblock-sources` (a list of `"URL = PATH"` rows),
`adblock-timeout` (1-600 seconds, default 30) and `adblock-max-bytes` (1024-
104857600 bytes, default 5242880) join the configuration; `adblock-update` on
`C-c F` starts the host's new `fetch-list` job kind with the rows
newline-separated.  The child in `core/anansi/list-refresh.scm` downloads each
HTTP(S) URL through the pinned araneola wrapper, writes the destination
atomically with `write-atomic-file!` only after the whole response arrived, keeps
the old file on a timeout, HTTP error, oversized response, malformed row,
non-HTTP(S) URL or write failure, names every refusal and exits non-zero when
any row failed.  Progress and summaries are JSON job lines; cancellation stops
between rows and keeps finished lists.  `adblock-prompt` shows the configured
sources and the last refresh's UTC time and result from the session job
registry, whose records gain start and finish moments and whose readers
(`job-registry-latest`, `job-status`, `job-summary`, `job-message`,
`job-reason`, `job-started`, `job-finished`) join `(anansi api)`.
`anansi fetch-list --source "URL = PATH" [--timeout N] [--max-bytes N]` is the
same child by hand.  Lists remain data for the pure `adblock-compile`; the mode
still does no network I/O.

## Settled in v1.1.47: search templates, start-page cards and persistent downloads

Three gaps close.  `search-engine-url` is an HTTP or HTTPS URL template with
`%s` where the encoded query goes, checked by `--check-config` and used by
`open` and `consult-search` when non-empty; `search-url-template` is the
replacement helper.  Four `start-page-*` rows turn on a local Recent visits card
from the visit tree and a Bookmarks card from the bookmark tree, capped, filtered
to HTTP and HTTPS, escaped and deduplicated.  And `core/anansi/download-file.scm`
persists download rows in a versioned, digested, mode-0600 file with a
hundred-row cap, marks a running row interrupted on load, and `download.open` /
`download.reveal` accept an optional `path` so restored rows open after a
restart.  The config, session, pages, download and protocol tests cover each
path.

## Settled in v1.1.46: nine popular extensions as Lisp modes

The shipped mode collection grows from eight to seventeen.  Nine new files
under `core/anansi/modes/` re-implement familiar browser extensions as ordinary
consumers of `(anansi api)`: `clean-urls` (ClearURLs: a pure query-parameter
cleaner and a shared `view.url-changed` hook with a per-buffer loop guard),
`cookie-banner` (a sheet plus a script that clicks a site's own reject control
or hides the banner), `grayscale`, `high-contrast`, `no-motion`, `no-image`
(one `block` rule over the `image` resource type plus a hiding sheet),
`no-script` (one `block` rule over `script`), `no-webgl` and `no-autoplay`.
Each has a `C-c` toggle, a command, a keymap and Veritas tests; `force-https`
looks up the shared `view.url-changed` hook instead of defining the name
again.  `docs/extensions.md`, the manual, the repository map and the mode tests
describe all seventeen.

## Settled in v1.1.45: the film re-recorded with the history buttons

The demo film and the manual's clips are re-recorded on the pinned CEF
`158.0.7`.  `resources/demo/config.scm` places `(back-button
'strip-start)` and `(forward-button 'mode-line-start)`, and two new scenes
(`nav-back`, `nav-forward`) click the strip's `←` to return to the start page
and the mode line's `→` to return to Hacker News; they play in the short cut
(21 scenes, 39.1 s) and the long cut (42 scenes, 80.9 s) and in the `history`
and `web` clips.  `scripts/demo-gif.scm`'s `rewrite-theme` matches the
`anansi-config` clauses the demo file has used since `v1.1.42`, `find-window`
matches the title the core gives the window, and a `left-click` helper drives
the two button points.  `resources/docs/`'s 15 clips, `anansi-demo.gif` and
`anansi-demo.mp4` are regenerated with their manifests and SHA-256, and the
manual and README describe what the film now shows.

## Settled in v1.1.44: clickable back and forward buttons

`back-button` and `forward-button` are closed-set rows (`off`, `strip-start`,
`strip-end`, `mode-line-start`, `mode-line-end`, `echo-start`, `echo-end`) that
place clickable history buttons independently at the ends of the tab strip, mode
line or echo area (ADR-113).  The placements travel as optional `chrome.layout`
fields (off omitted), the window draws `←`/`→` buttons with a `nav-button` face
and accessible names and reparents them with the layout, and a click writes
`back`/`forward` to the host, which sends the core the same command event the
keyboard uses.  The page sees no pointer event and no protocol event was added.

## Settled in v1.1.43: one command upgrades the engines

`scripts/engine-pins.scm` checks every engine pin offline (`maak engines-check`
in `maak ci`) and upgrades CEF, the WebKit bindings and Servo plus `cargo
update` online (`maak engines-update`), rewriting `cef.scm`, `cef.nix`, the
adapter constants, the crate requirements and `SERVO_VERSION` from one hashed
archive (ADR-112).  CEF moves to `158.0.7` (Chromium `158.0.8127.108`, `cef`
crates `158.1.1+158.0.7`), `cargo update` moves 77 packages to their latest
Rust 1.92-compatible releases, Servo stays on the latest `0.9.0`, WebKit stays
on `webkit6 0.6.1`/`gtk4 0.11.5`, and the Nix flake lock and Guix channel pins
were refreshed.

## Settled in v1.1.42: the configuration reads as clauses, and the Emacs client reaches tabs by id

The configuration gains `anansi-config`, a grouped clause form that expands to
the same `anansi!` calls, and `anansi!` also accepts a single alist of dotted or
clause entries; the starter file and the examples use the grouped form
(ADR-110).  The configuration language's allow-list gains the auxiliary syntax
a macro needs, and `anansi-config` uses a custom ellipsis so it installs without
widening the sandbox.

The Emacs client gains its second slice (ADR-111): the core adds `tab-activate`
and `buffer-activate` with the `id` interactive argument kind, the transport
fixes JSON booleans, tracks concurrent requests and reports refused handshakes
and sockets as sentences, and the session buffer mirrors the mode line in its
header line, activates tab and buffer rows on `RET` or click, annotates
completion, describes commands and plugs into `browse-url`.  The release script
checks the Emacs client's version beside its other copies.

## Settled in v1.1.41: the comparison against Nyxt 5, and 1.x said out loud

A documentation release.  `docs/comparison.md` is rewritten against Nyxt 5 rather
than Nyxt 3: 5.0.0 made CEF the default renderer and loads unpacked Chromium
extensions, 5.1 to 5.4 added panels, a terminal, annotations, nosave buffers, an
MCP server and ten themes, and 5.0.0 removed `force-https-mode`, `proxy-mode`,
`no-script-mode`, `no-webgl-mode` and `certificate-exception-mode`.  Auto-rules
were a Nyxt 3 feature (`auto-rules.lisp` in 3.12.0) that Nyxt 4 and 5 no longer
have, which ADR-109's context now records, and Nyxt's source is BSD-3-Clause.  The
chapter is plainer and attributes every claim.

The README, `docs/design.md` and this file stop saying anansi is not yet 1.0: the
1.x line starts at `v1.1.0`, no `v1.0.0` tag was cut, and the version is not a
promise that nothing changes.

## Settled in v1.1.40: a mode for the site you are on

Auto-rules (ADR-109) are the modes a site turns on.  A rule is `"PATTERN mode
..."`: a host, which covers its subdomains, or an absolute URL prefix, then the
modes to enable there.  The `auto-rules` configuration row is read at start-up
and on a reload, and the core applies it again whenever a page commits: the
matching rules' modes are enabled on the buffer, and the modes a rule turned on
for a page that no longer matches are disabled.  A mode the person turned on by
hand is never taken away -- the names a rule enabled live in the buffer's
`auto-rule-modes` variable and only those are ever disabled.  `(anansi auto-rule)`
owns what a rule is and which rules match an address, with no session in the way;
`auto-rule-add`, `auto-rule-delete` and `list-auto-rules` are the commands, and
`(veritas unit auto-rule)` proves the read, the matching, the commands and the
reload headless.

## Settled in v1.1.39: building anansi without maak

The Flatpak manifest never needed the tree's task runner, and neither did a
checkout build, but the README and the manual made `maak` look like the way in.
Both now lead with the routes that need only `flatpak-builder` (or Flathub's
`org.flatpak.Builder` app, with `--disable-rofiles-fuse` and from the clone's
directory because a sandbox cannot see `/tmp`) and, for a checkout, `cargo build
--release --locked --features anansi-host/webkit-runtime` followed by `guile
scripts/install.scm`; `maak flatpak-package` and `maak install` are documented as
the conveniences that also smoke and bundle.  The manual's toolchain section
names Guile 3's development files on `pkg-config`'s path as the build-time
prerequisite the host's `libguile` link implies.  ADR-108 carries the update.

## Settled in v1.1.38: a Flatpak, and the recipe that builds and smokes it

`packaging/flatpak/org.jointhefreeworld.anansi.yml` is a Flatpak manifest for
the app id `org.jointhefreeworld.anansi` on the GNOME 51 runtime with the
WebKitGTK 6.0 engine compiled in (M8-08, ADR-108).  `bdw-gc` 8.2.12, `guile`
3.0.11 and `guile-json` 4.8.0 are built from their tarballs into `/app` because
the runtime carries none of them, and the `anansi` module builds this checkout
and installs it through `scripts/install.scm --prefix=/app --no-cef` -- the same
layout Guix, Nix, Debian, Void and `maak install` write.  An `anansi-appdata`
module renames the desktop entry, the icon and the AppStream metadata to the app
id and rewrites the entry's `Icon=` key, and
`packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml` carries the
`<releases>` entry AppStream asks for.  `maak flatpak-package` builds the
manifest with `flatpak-builder` or with Flathub's `org.flatpak.Builder` app,
checks the app tree's layout, asks the built app `--version`, the host's
`--version`, `--doctor` and `--engines` (WebKitGTK available) inside the build
sandbox through `flatpak-builder --run`, and writes
`reports/packaging/flatpak/anansi-<version>.flatpak`; a machine with no
`flatpak` or no builder gets a named skip, the packaging CI job runs the task,
and `maak release-check` reads the metadata's newest release as a version copy.

## Settled in v1.1.37: the strip a tab outside a group sends

`strip-row-message` wrote a row's absent `group-id` as `#f`, which the IPC
encoder writes as the JSON boolean `false`; the schema's `group-id` is an
integer or `null`, so the host refused the whole `tab.strip` ("invalid type:
boolean `false`, expected u64") and disconnected the core on the first strip a
page's title touched (M1-09, M2-08).  A row outside a group now carries the
symbol `null` -- the wire's `null`, the shape `tree.append`'s absent parent
already uses -- and a Veritas test asserts that a row outside a group encodes
as `"group-id":null` and reads back as `null`, while a row inside a group names
the group's integer id.  `resources/demo/config.scm` sets `ui-scale 140` with
`frosted-glass #t`, and the film, the long video and the fifteen clips are
re-recorded from it.

## Settled in v1.1.35: a friendlier start page and a mouse new-tab button

A new zero-argument `new-tab` command opens a fresh tab on the configured start
page (ADR-104).  The GTK strip ends with a clickable `+` button (a `Button`
named `New tab`) that sends the `new-tab` line to the host and reaches the core
as the existing `command` event; CUA binds `C-t` to the same command.  Four
config rows -- `start-page-heading`, `start-page-message`, `start-page-links`
and `start-page-show-keys` -- shape the start page, with clickable quick links,
a mouse hint and a `tab-new` face for the button; a reload reaches the next new
tab.  `docs/extensions.md` tells the extension story: modes are the unit,
eight ship, adblock is the worked example, and an example mode shows how to
write and load one.

## Settled in v1.1.34: ad blocking from standard filter lists

Issue [#54](https://github.com/jjba23/anansi/issues/54) settles with the
`adblock` mode (ADR-103): the core compiles standard Adblock Plus/EasyList
filter lists, hosts-file lines and bare hostnames into the existing
engine-neutral policy bundle -- host-pattern `block` intercept rules and at most
one generic CSS content rule -- with compile-time exception subtraction and a
named skip report for the rule classes the contract cannot apply yet.  Two new
config rows (`adblock-lists`, `adblock-allow`), two commands (`adblock-toggle`
on `C-c A`, `adblock-prompt` on `C-c L`) and the compiler's public vocabulary
join `(anansi api)`.  The mode is not enabled in the demo config, so the film is
unchanged.

## Settled in v1.1.33: a UI scale, reports in their own buffers, and a film at 125%

A `ui-scale` config row (a whole percentage from 50 through 300, default 100)
and the `set-ui-scale` command scale the chrome: `apply-appearance!` takes
`#:scale` and multiplies every `<number>px` length a face names (fonts, padding,
borders, radii, shadows) while the blur stays the `blur` row's and a transition's
timings stay times; a scale of 100 leaves the sheet byte for byte what it was
(ADR-071's update).  The page keeps its own `zoom`.

The core's reports left the echo area: `describe-face` opens `*Face*`
(`anansi:face`), `list-faces` `*Faces*` (`anansi:faces`), `describe-bindings`
`*Bindings*` (`anansi:bindings`), `describe-key` `*Key*` (`anansi:key`),
`describe-mode` `*Mode*` (`anansi:mode`) and `describe-policy` `*Policy*`
(`anansi:policy`), each a rows page in a buffer of its own through
`show-internal-page`; `describe-key`'s second result prompt is gone (ADR-051's
update).  `history-list` adds the `*History*` buffer (`anansi:history`): one row
per visit, newest first, with the title, the address and the visit count.

The film's typist now waits 100 ms before typing, so the first characters are
not delivered while Alt+x is still releasing (the bug that left the palette at
zero rows after `reader-toggle`); `resources/demo/config.scm` sets `ui-scale
125`, and `maak reshot` re-recorded the film, the long video and the fifteen
clips with the larger chrome.

## Settled in v1.1.32: the chrome moves, carries depth, and the glass keeps its colour

The face vocabulary gains `:transition`, a CSS `transition` shorthand rendered
as `transition: ...;` in a face's own rule; the default `tab`, `tab-close` and
`prompt-row` faces use it so a hover, the prompt's selection and the active tab
ease between states (ADR-071's update).  `:backdrop-blur` renders
`backdrop-filter: blur(<length>) saturate(1.4)`, so the frosted glass keeps the
colour of what is behind it instead of greying out, while the `blur`,
`chrome-opacity`, `frosted-glass` and preset rows are unchanged.

The floating surfaces carry depth in the defaults: `prompt` and `context-menu`
a 10px radius and a shadow, `which-key` an 8px radius and a shadow, and
`tab-active` a small shadow.  The window insets the ordinary bottom prompt 12
points from the page area's edges (`PROMPT_INSET`), so it floats as a card with
its radius and shadow showing, while a context menu keeps its pointer-anchored
margins and clamping.  A horizontal tab strip's tabs keep their natural width
beside their close marks (the strip itself still spans the window) where a
vertical strip's rows still fill their column -- `tab_rows_fill` is the one
predicate -- and clickable tabs, close marks and prompt rows show a pointer
cursor.

The `hint-label` face's `:font` becomes the shorthand GTK 4.22 parses (`bold
12px monospace`): the `size/line-height` form printed `Expected a string` on
every window and dropped the whole rule (ADR-094's update).
`protocol/fixtures/policy.json` and the chrome golden images
(`host/crates/chrome/tests/golden/`, with the palette crop widened to y 520 and
280 high to cover the card) are regenerated, and `docs/api.md` is refreshed.

## Settled in v1.1.31: a responsive website and two shell fixes

The website is responsive on phones and wide screens: `website/site/page.scm`
adds a responsive header, a fixed-width sticky documentation sidebar on wide
screens, a native `<details>` documentation menu on phones and a collapsible
`On this page` table of contents whose links point at their sections again;
`website/site/landing.scm` restores the card surfaces and equal-height grids,
makes the hero subheading responsive and reads the workspace version from
`Cargo.toml`; `website/site/markdown.scm` scales documentation headings for
phones; and `website/prune.scm` appends `website/site.css` (header,
navigation, table of contents and prose wrapping) to the pruned
`olive.min.css`.  `maak site` renders 78 pages and the 16,403-byte stylesheet
(3,346 bytes from `site.css`).
`README.md` carries an explicit website line and the repository homepage is
<https://jointhefreeworld.org/anansi/>; `.github/workflows/site.yml` deploys
through Byggsteg to `/srv/http/jointhefreeworld.org/anansi` with `maak
site-deploy`, and GitHub Pages stays disabled.  `scripts/docs-consistency.scm`
no longer reads `../hygguile` and `../olive-css` as tree paths, so its fixture
passes without the sister checkouts beside the checkout.

`maak webkit`, `maak webkit-probe`, `maak conformance-webkit`, `maak
bench-webkit`, `maak bench-webkit-native` and `ANANSI_ENGINE=webkit maak
browse`/`window` canonicalize `GUIX_LOCPATH`, `LOCPATH` and
`LIBVA_DRIVERS_PATH` before WebKitGTK starts.  Guix's WebKitGTK patch
bind-mounts those directories with bubblewrap, and a Guix shell's
`<profile>/lib/locale` is a symlink, which bwrap refuses as a mount
destination; resolving the entries lets the engine start with its sandbox
still on (ADR-064, #53).

`maak build-chromium` and the CEF tasks ask `pkg-config` for NSS, NSPR, CUPS,
udev, ATK, AT-SPI, D-Bus and ALSA one module at a time, pass one
`-Wl,-rpath-link,<directories>` link argument through `RUSTFLAGS`, and keep the
directories in `LIBRARY_PATH` and `LD_LIBRARY_PATH`.  GNU ld does not use
`LIBRARY_PATH` or `-L` for libcef's own `DT_NEEDED` entries, so the v1.1.30
`LIBRARY_PATH` change was not enough.  `manifest.scm` adds `at-spi2-core`,
`dbus` and `alsa-lib` beside `nspr`, `nss`, `cups-minimal` and `eudev`; the
Nix development shell adds the same three (#52).

## Settled in v1.1.30: the website ships, hints wear a face, and Chromium links again

The website renders into `website/dist` and is published at
<https://jointhefreeworld.org/anansi/> by `.github/workflows/site.yml`.  The
workflow has no build commands of its own: it runs `maak site` (as `maak-site`)
on pushes to `trunk`, pull requests and `workflow_dispatch`, then
`maak-site-deploy` on `trunk`, through Byggsteg on the server that serves the
site; `maak site-deploy` copies `website/dist` into
`/srv/http/jointhefreeworld.org/anansi`.  `website/site.scm` deletes the
previous output recursively and `website/prune.scm` scans the used classes in
one pass (ADR-101's second amendment).
Element hints (#50) gain the `hint-label` face (`face-css`, `:font` and the
`anansi-hint-label` class), same-origin frame labels, cross-origin frame names,
`stale` refusals, repeated-prompt cleanup and `#:hints` include/exclude
selectors on modes (`mode-hints`/`mode-hint-rules`, ADR-094's update).  The
`maak build-chromium` and CEF tasks ask `pkg-config` for NSS, NSPR, CUPS and
udev and put their directories in `LIBRARY_PATH` and `LD_LIBRARY_PATH`; the
Guix manifest and Nix development shell carry those libraries (#52).

The two recipes added in v1.1.27 now have named tasks and a CI job
(ADR-102): `maak debian-package` stages the tree, builds the `.deb` with
`dpkg-buildpackage -us -uc -b`, checks its version and layout and smokes the
extracted launcher, host, `--doctor` and `--engines` (WebKitGTK available);
`maak void-package` installs the template into an xbps-src checkout named by
`ANANSI_XBPS_SRC` and checks the built `.xbps` names the declared version.
Both print a named skip when their tool or checkout is absent (an invalid
`ANANSI_XBPS_SRC` is refused naming it), the packaging CI job runs them beside
the Guix and Nix tasks, and `maak release-check` now reads the Debian
changelog and Void template versions.  The manual names the two
supported distribution formats and records that RPM, Arch and Flatpak do not
exist.

No distribution tool was on the machine this landed on, so the `.deb` build,
the xbps-src build and the autopkgtest smoke were not run here; the tasks' own
static and named-skip paths were checked, the Void task's checkout discovery
and version check were checked against a stub checkout, and the `.deb` smoke
runs from the package's extracted tree when `dpkg-buildpackage`/`dh` are
present.  The Void task does not unpack or smoke the `.xbps` yet.

## Settled in v1.1.27: anansi is packaged for Void Linux and Debian

`packaging/void/anansi/template` is an xbps-src recipe and
`packaging/debian/anansi/debian/` a debhelper source package, both building the
WebKitGTK engine and installing the recipes' layout through
`scripts/install.scm` with `--destdir` (and `--guild` for Debian's `guild-3.0`).
The Debian package carries `control`, `rules`, `changelog`, `copyright`,
`watch`, `upstream/metadata` and an autopkgtest `smoke`; the Void template names
the GTK 4, WebKitGTK 6.0, libsoup 3, SQLite, Guile and guile-json dependencies
in Void's spellings and leaves Chromium to the separate CEF package
(`cef.scm`/`cef.nix`, ADR-088).

`scripts/install.scm` gains `--destdir` and `--guild`, and `docs/repository.md`
lists `packaging/`.  Inclusion in the distributions' own archives (#44) remains
open.

## Settled in v1.1.26: the published film is re-recorded

`maak reshot` re-recorded every published film after v1.1.25's chrome changes:
`resources/anansi-demo.gif` (short cut) and `resources/anansi-demo.mp4` (long
cut), and all fifteen per-feature clips under `resources/docs/`, each with its
manifest and SHA-256 refreshed.

The new recordings show the DevTools row in the context menu, the M-x prompt as
a bottom overlay, and the resized core frame filling the window so the split
panes in `buffers` take the space the old 1280×800 frame left empty.

## Settled in v1.1.25: the panel, the prompt and the frame agree with the window

The right-click context menu offers DevTools (`context:devtools`).

The ordinary prompt is now a bottom-aligned overlay over the page rather than a
row in the bottom bar, so a ten-row M-x palette or buffer list no longer grows
the window or leaves empty room; the windowed test shows and closes a palette at
an unchanged window size.

ADR-050's amendment wires the resize path the ADR left open: the window reports
its page area's logical size as `size` lines, the host forwards the coalescible
`window.resized` event, and the core applies it with `resize-frame!`, so buffers
and splits fill the window instead of leaving the old 1280×800 frame centred in
empty space.

## Settled in v1.1.24: the pane-hosted session's remaining controls are proved

#47's remaining list closes in ADR-080's amendment:
`host/crates/chrome/tests/native_engine.rs` now asserts `save_page` PDF and
screenshot BMP in a windowed session, a pushed `FindChanged` and a `set_zoom`
visible in the pane's pixels, a denied and allowed microphone request through
`apply_permission`, a download report crossing as a pushed `engine-download`
line with its bytes under `ANANSI_DOWNLOAD_DIR`, and a window refused
`--engine <name>` for an engine it cannot host failing its open with a sentence.

The window's poll timer now reads the host's busy cell through a shared
`Rc<Cell<bool>>` before borrowing the host, so a print operation's nested GTK
loop skips the tick instead of borrowing `EngineHost` a second time; the refusal
sentence is built by `not_hostable` and unit-tested without a display.

The README also shows `resources/anansi-squircle.png`, a 1024x1024 RGBA squircle
made from `resources/anansi-big.jpeg`; `resources/anansi.png` (the hicolor icon)
is unchanged.

## Settled in v1.1.23: the host's remaining tables are the core's

ADR-098 settles #51's queue: the which-key panel's caps (`which-key-max-chars`,
`which-key-max-rows`, `which-key-max-lines`) and the tab strip's drawing
constants (`strip-title-max-chars`, `strip-close-glyph`) become core config rows
carried on `keymap.changed` and `chrome.layout` to the window; `prompt.rank` is
retired from the protocol, the host dispatch and the benchmark, because the
core's prompt ranks with `(anansi orderless)` and a larger source belongs to the
host index (`tree.search`).  ADR-099 settles the download-naming question the
other way from a round trip: the name and directory stay the host's, because the
engine's destination callback is synchronous and the user-facing
unsafe-extension rule is already the bundle's `downloads` section.

ADR-100 re-exports the whole `(anansi face)` and `(anansi policy)` vocabularies
from `(anansi api)`, so a mode imports the one documented module.  ADR-095's
update records the host's remaining list; #44 and the macOS framework services
remain open.

## Settled in v1.1.22: a checkout installs itself

ADR-097 adds the install path a checkout with neither Guix nor Nix was missing:
`scripts/install.scm` writes the recipes' layout into any absolute prefix
(`--prefix` or `ANANSI_PREFIX`, default `$HOME/.local`) -- the three binaries
with wrappers, the site tree and its compiled cache, the config vocabulary, the
siblings record, desktop entry, PNG icon, AppStream metadata, docs, and links to
a discovered CEF distribution's resources -- and refuses a missing binary, a
relative prefix or a Guile that cannot load `(json)` by name.

`maak install` builds a release with the engines this machine can build
(Chromium when a CEF distribution is present, WebKit when `webkitgtk-6.0.pc` is,
neither otherwise) and runs the script; `maak install-smoke` installs
`target/debug` into `reports/packaging/install-smoke` and asks the installed
version, host-version and `--doctor` questions inside `maak ci`.

The two recipes also install a PNG icon (a hicolor lookup expects png or svg,
not `anansi.jpeg`) and `docs/manual.md`.  #44 (a distribution-repository package
beyond Guix and Nix) remains open: this release improves the source and local
install paths, not a repository recipe.

## Settled in v1.1.21: the macOS platform answers, and the packaged core is compiled

ADR-096 starts M10-01 with the part of macOS that is a rule or a POSIX call
rather than a framework: `platform-macos` resolves its four directories in
Apple's Library layout (`$HOME/Library/Application Support/anansi/config` and
`.../data`, `$HOME/Library/Caches/anansi`, and a per-run directory under the
temporary directory since macOS has no `XDG_RUNTIME_DIR`) and implements the
private filesystem, `exec`, `stop_request` and the local `AF_UNIX` transport;
its twelve macOS-framework services (clipboard, notifications, URL scheme,
single instance, IME, menus, file dialogs, fonts, dark mode, power events,
signing hooks and `LOCAL_PEERCRED`) still refuse by name.

The packaging the tree had named as outstanding moves too:
`scripts/compile-core.sh` compiles the Guile core ahead of time into
`lib/guile/3.0/site-ccache` for both `guix.scm` and `default.nix`,
`resources/anansi.metainfo.xml` installs AppStream metadata under
`share/metainfo/`, and `scripts/release.scm` reads its digest from whichever of
`sha256sum`, `shasum -a 256` or `openssl dgst -sha256` answers, so
`maak release` runs on macOS.  #44, a distribution-repository package beyond
Guix and Nix, remains open: what landed is a better pair of source recipes and a
release ritual that no longer needs coreutils.

## Settled in v1.1.20: the host keeps no table of its own

ADR-095 sets the line: the host renders, transports, probes and schedules, and a
user-facing table or rule is compiled by the core and carried as data.  Three
things moved across it.

The window's interaction stylesheet became a `:hover` attribute of the face it
belongs to, so `(anansi face)` renders the resting and the hover state of an
element in one sheet and `native.rs` keeps none.

The unsafe-extension list `(anansi download)` refuses to open a download with
travels in the policy bundle's new eighth section, `downloads` (version 2), and
the host's download table installs it on `policy.set` instead of judging by its
own copy.

And the window's title is the core's text: `chrome.mode-line` carries an
optional `title` (the focused page's title and the browser's name), the host
carries it on the window state and the window applies it.

What stays in Rust is named as the frame loop's own, a platform or engine fact,
or a pre-bundle default; #51 tracks the remaining host tables (the which-key
panel's caps, the strip's drawing constants, a download's name, the prompt's
ranking).

## Settled in v1.1.19: the page comes to the keyboard, and the workflow is a workflow again

ADR-094 makes what a page shows reachable from the keyboard: `(anansi hint)`
owns the label alphabet (702 labels), the hints and headings records, the page
scripts and the parsers; `hint` labels every visible link, button and form
control and follows the label you type, `hint-new-tab` does the same over the
links alone and opens one in a new tab, and `jump-heading` offers the page's
headings and scrolls to the chosen one.

The labels are painted by the page, the prompt's close removes them, and a page
that changed answers `stale` rather than being clicked.  `describe-bindings`
prints the grammar in force, and `tab-reopen` (`C-x t u`) pops the twenty-deep
reopen stack `tab-close` fills -- M2-08's first slice.

`.github/workflows/ci.yml` is a valid workflow again: `continue-on-error` is not
legal on a job that calls a reusable workflow and had failed every run in zero
seconds with no jobs since v1.1.8, so the Servo job is opt-in through the
repository variable `ANANSI_SERVO_CI`.

## Settled in v1.1.17: the README shows the film, and the chapters lose their numbers

The README's figure is the animated GIF in Markdown image syntax, linking the
long MP4 (ADR-089's update): GitHub's Markdown sanitizer strips a raw `<video>`
tag, so the front page had shown the caption and the links and no film.

And ADR-092 drops the section numbering: the 46 numbered headings of
`design.md`, `architecture.md`, `core.md`, `host.md`, `quality.md` and
`repository.md` are unnumbered, every "Section N.M" citation in the tree
(chapters, ADRs, README, docstrings, source comments, `protocol/schema.json`,
`maak.scm`) names the heading instead ("the engine capability matrix", "the
hackability contract, item 4", "the IPC"), and `scripts/docs-consistency.scm`
loses its numbered-heading rule; the chapter preambles and the README say the
chapters are cited by name.

## Settled in v1.1.16: every document is Markdown

ADR-091 converts the org documents of the tree to Markdown: the chapters under
`docs/`, the ADR index, the fixture and golden notes, the sibling pins and the
generated API reference (`docs/api.md`).  No `.org` file is tracked; a link's
text is the document's title rather than its file name;
`scripts/docs-consistency.scm` reads `.md` documents and Markdown links and
images only (the Org link reader is gone, the layout block is a fenced code
block, tables are read as pipe tables); `scripts/docs-gate.scm` generates the
API reference as Markdown and `scripts/release.scm` reads
`docs/release-notes.md` directly; the docs-consistency fixture tests append
Markdown links, images, table cells and index rows.

Release history in `docs/release-notes.md` keeps the file names its old entries
quoted.

## Settled in v1.1.15: the film shows the chrome, faster, and the README is Markdown

ADR-090 gains an update: the film covers the browser's own interface and holds
each scene for less.

The scene table grows from 29 to 40 and the short cut from 13 to 19, with scenes
for the tab strip walked page by page (`tabs-cycle`, recorded) and a tab opened
through M-x's `tab-new`, the preset prompt and the shapes it applies
(`emacs-vertical`: tabs down the left and the inverse mode line; `chrome-glass`:
browser chrome, CUA keys, frosted surfaces), the frosted glass at 50% over a
live page with the same pointer menu opaque beside it, `C-x 3` and the four
windmove chords walking three panes (`split-nav`, recorded).

Motion scenes are three, the long cut's extra is a third of a second and every
hold is shorter; the film checks the prompt really shows the rows a typed line
names before pressing Return (retrying a mis-typed line up to three times),
which fixes the find scene that had filmed "Lpsi" and no match.

The features `preset`, `glass` and `vertical` join the clip set, so
`maak doc-gifs` writes fifteen clips and the manual embeds `preset.gif`,
`glass.gif` and `vertical.gif`.  The README is `README.md` -- Markdown, with the
video figure and the links converted -- and `scripts/docs-consistency.scm` reads
it and checks its Markdown links (the org documents followed in `v1.1.16`,
ADR-091).

## Settled in v1.1.14: the film browses, moves, and the manual gets clips

ADR-090 amends the film ADR-089 settled: the demo film visits live sites (Hacker
News, the Wikipedia article on GNU Guile, SRFI, guix.gnu.org, example.org),
records a scroll frame by frame on the host's frame clock, and writes one GIF
per feature from a single session (`--by-feature DIR`) so `docs/manual.md` can
embed the clip a paragraph cannot carry.

The README's figure is the long video (74 s, 29 scenes, 1280x1080) with the
short GIF beside it; the manual embeds twelve 720-wide clips in
`resources/docs/`; `maak film`, `maak doc-gifs` and `maak reshot` are the tasks
a release's media needs, and `docs/hacking.md`'s checklist says when a visible
change calls for them.

The film is no longer reproducible to the byte -- the pages are live -- so each
output's manifest records the commit, the sites and the tools.

## Settled in v1.1.13: the pinned CEF runtime is a package (#43)

M8-06 ([#43](https://github.com/jjba23/anansi/issues/43), ADR-088) was the last
in-tree packaging blocker: both package recipes left the `cef-runtime`
feature off, so an **installed** anansi answered WebKit and no Chromium -- the
pinned runtime reached only a developer's cache, through `maak cef-fetch`.

It is now a package of its own, `anansi-cef` in `cef.scm` and `cef.nix`: the
same archive by SHA-256, unpacked into the layout the bindings read
(`<root>/158.0.6/cef_linux_x86_64/` with its `archive.json`), with its licence
and credits under `share/doc/anansi-cef`.

`guix.scm` and `default.nix` take it as an input, compile the Chromium adapter
in, set `CEF_PATH` for the build and export `ANANSI_CEF` from the launcher's
wrapper, and the runtime's resources are installed beside the binaries as links
into the store path, so an installed `anansi --engines` answers chromium
available with no cache and no network.

The packaging smoke asks that fourth question; the new
`maak packaged-conformance` drives the Chromium conformance suite against the
distribution the recipes built, with the sandbox on; `maak ci` stays
browserless, and `maak cef-fetch` stays for checkouts.

## Settled in v1.1.12: eased scrolling and page keys

The host eases unmodified wheel notches and `view.command` `scroll` over its 16
ms frame clock while trackpad gestures and modified wheels stay direct
(ADR-087).

The core gains `scroll-page-down` and `scroll-page-up`, bound to `C-v` / `M-v`
in Emacs and `PGDN` / `PGUP` in every scheme, and prompts gain the
completion-list movement, paging, abort and reverse-find keys.

## Settled in v1.1.11: configurable context menu and Chromium DevTools

The `context-menu` setting chooses `traditional` (the default: a pointer menu at
the click that follows the mouse) or `emacs` (the Vertico-style bottom prompt)
for a right click, while `M-x context-menu` stays the ordinary prompt (ADR-085).

Chromium's devtools row is `yes`: `M-x devtools` calls CEF's `ShowDevTools` and
waits for the native DevTools window (ADR-086).  The README demo GIF was
regenerated with both menu styles and the DevTools window.

## Settled in v1.1.10: the windowed native session measured (#48)

[#48](https://github.com/jjba23/anansi/issues/48) asked whether the windowed
WebKit shape ADR-080 ships could be measured on its real path and whether it
earns a budget row.

`maak bench-webkit-native` builds
`host/crates/chrome/examples/webkit_native_bench.rs` and `anansi-window` in
release, opens the real `anansi-window --engine webkit` over a private Xvfb,
reads the pane's pixels through Xlib, and writes
`reports/bench/webkit-native.json` for first frame, input to paint and one
`evaluate` round trip across the engine-control wire.

On 2026-12-17 (WebKitGTK 2.50.3) the release run measured p95 251.3 ms, 32.4 ms
and 6.4 ms; the three rows sit in `config/budgets.scm`'s
`webkit-native-scenarios` under ceilings 1000/160/40 ms,
`scripts/budget-gate.scm` gains `--webkit-native` (seeded by `maak budget-seed`,
proved in `host/crates/anansi-host/tests/budget.rs`), the CI WebKit budgets job
runs it beside `maak bench-webkit`, and named skips cover a runner without
WebKitGTK, a display, `Xvfb` or libX11.

What stays outside the number is named in the artifact's gap list: GTK's own
frame clock, the core's keymap and command routing, fractional scale and
multiple monitors, and network pages.

## Settled in v1.1.9: the editor client's first slice and M7-04

M7-04 ([#11](https://github.com/jjba23/anansi/issues/11), ADR-084) settles M7's
last open task: the window's input method is two-pass (the host sends the core's
claimed chords with every window state, so the window's `GtkIMMulticontext` sees
only unclaimed keys and the core's bare-letter bindings stay live), WebKit draws
the pre-edit and inserts the commit through a page-owned
`WebKitInputMethodContext`, the window reports its surface's scale and monitors
(`display <json>`) so pages render at device pixels rather than resampled
bitmaps, and `resources/fixtures/bidi.html` is the bidi fixture the probe lays
out.

The X11 and Wayland composition checks, the `GDK_SCALE=2` monitor check and the
probe's pre-edit, crispness and bidi checks are in the tree; a physical second
monitor and a real ibus/fcitx service stay named, machine-local limits.

The first slice of [#22](https://github.com/jjba23/anansi/issues/22) (M13)
landed as `v1.1.9` (ADR-083): the core serves an opt-in editor client endpoint
on its own socket (mode 0600, a separate protocol version, a launcher-minted
token published mode 0600), with `client.hello`, `client.state`,
`client.registry`, `client.command` and `client.search` plus the two coalescible
projections (`client.state` and `client.registry`, one pending slot each,
replaced never queued).

The Emacs client in `editors/emacs/` mirrors the session state in a buffer whose
header line carries the mode line and echo, runs the live registry through
`completing-read`, opens URLs, switches tabs and buffers by id (through the core's
`tab-activate` and `buffer-activate` added in `v1.1.42`, ADR-111), describes a
command's documentation, plugs into `browse-url`, writes an Org outline of the
tab tree and an Org link to the focused page, and searches history and bookmarks
through `client.search`; `maak emacs` byte-compiles it with warnings as errors
and runs its ERT suite against an in-process protocol double.

What is still M13's is the rest of its task list: a non-Emacs client double,
core-side interactive argument collection, and the client-wire fuzz corpus.

## Then the post-1.0 line

macOS (#19), Windows (#20), the rest of Servo (#21, experimental and never a
gate; its first slice is `v1.1.8`'s), and the Emacs Lisp client (#22, a remote
control rather than a renderer; its first slice is `v1.1.9`'s).

# The release line

| Tag | What it is | Installable |
| --- | --- | --- |
| `1.1.48` | supervised filter-list refresh (ADR-114): `adblock-sources` (`"URL = PATH"` rows), `adblock-timeout` and `adblock-max-bytes`; `adblock-update` on `C-c F` starts the host's `fetch-list` job kind, whose child downloads with `(anansi list-refresh)`, writes atomically only on success, keeps the old file on failure and names refusals; `adblock-prompt` shows the sources and the last refresh's UTC time and result; `anansi fetch-list --source ... --timeout --max-bytes`; job start/finish moments and seven job readers join `(anansi api)`; `docs/api.md` regenerated | yes |
| `1.1.47` | search templates, start-page cards and persistent downloads: `search-engine-url` (`%s` template, validated at config check, used by `open` and `consult-search`); `start-page-show-recent`/`start-page-recent-limit`/`start-page-show-bookmarks`/`start-page-bookmark-limit` draw local history and bookmark cards; `core/anansi/download-file.scm` persists download rows with a digest, a hundred-row cap and running-row interruption, and `download.open`/`download.reveal` accept an optional `path` for restored rows | yes |
| `1.1.46` | the extension collection grows to seventeen modes: `clean-urls`, `cookie-banner`, `grayscale`, `high-contrast`, `no-autoplay`, `no-image`, `no-motion`, `no-script` and `no-webgl` as files under `core/anansi/modes/` with `C-c` toggles, compiled rules, a shared `view.url-changed` hook and Veritas tests; the extensions chapter, manual and repository map list them | yes |
| `1.1.45` | the film re-recorded on CEF `158.0.7`: `resources/demo/config.scm` places `(back-button 'strip-start)` and `(forward-button 'mode-line-start)`, two new scenes (`nav-back`, `nav-forward`) click the strip's `←` back to the start page and the mode line's `→` forward to Hacker News in the short cut (21 scenes, 39.1 s), the long cut (42 scenes, 80.9 s) and the `history`/`web` clips, `scripts/demo-gif.scm`'s `rewrite-theme` matches the `anansi-config` clauses, `find-window` matches the titled window and a `left-click` helper drives the button points, and `resources/anansi-demo.gif`/`mp4` and the 15 `resources/docs/` clips are regenerated with their manifests and SHA-256 | yes |
| `1.1.44` | clickable history buttons (ADR-113): `back-button` and `forward-button` placement rows (`off`, `strip-start`, `strip-end`, `mode-line-start`, `mode-line-end`, `echo-start`, `echo-end`) carried as optional `chrome.layout` fields (off omitted from the wire), a native `nav-button` face and `←`/`→` buttons with `Button` roles that reparent with the layout, window `back`/`forward` input lines and host routing to the core's `back`/`forward` command events, the manual settings rows and a configuration section, port-contract optional fields, and state/native/window/browser/Veritas tests | yes |
| `1.1.43` | engine maintenance: `scripts/engine-pins.scm` is the one checker/upgrader for CEF, WebKit bindings and Servo (`maak engines-check` runs offline in `maak ci`, `maak engines-update` fetches the latest crates/CEF distribution, hashes its archive, rewrites every copy and runs `cargo update`; ADR-112); CEF moves to `158.0.7` (Chromium `158.0.8127.108`, `cef` crates `158.1.1+158.0.7`), 77 Rust packages move to their latest Rust 1.92-compatible releases, Servo stays on `0.9.0`, `webkit6`/`gtk4` stay on `0.6.1`/`0.11.5`, the Nix flake lock and Guix channel pins are refreshed, adapter tests use the pin constants, and docs/hacking gains "Upgrade an engine" | yes |
| `1.1.42` | configuration and the Emacs client's second slice: `anansi-config` groups `(name value)` clauses and `anansi!` accepts an alist, the starter file uses the grouped form and the language's allow-list carries the auxiliary syntax a macro needs (ADR-110); the core adds `tab-activate` and `buffer-activate` with the `id` interactive argument kind, the Emacs transport treats JSON false honestly, tracks concurrent requests by id and reports socket, handshake and protocol failures as sentences, and the session buffer mirrors the mode line in its header line, activates tab and buffer rows on `RET` or click, annotates completion, describes commands, switches tabs and buffers by id and plugs into `browse-url` (ADR-111); docs/api.md regenerated, 22 ERT tests and `scripts/release.scm` checks the Emacs client version | yes |
| `1.1.41` | docs: the comparison chapter rewritten against Nyxt 5 -- CEF as Nyxt 5's default renderer, its unpacked Chromium extensions, the panels, terminal, annotations, nosave buffers, MCP server and themes it added, the five modes 5.0.0 removed and that anansi still has, auto-rules as a Nyxt 3 feature Nyxt 4 and 5 dropped (ADR-109's context), BSD-3-Clause and a plainer chapter with each claim attributed -- and anansi's 1.x status said plainly in the README, the design chapter and the roadmap (the 1.x line starts at `v1.1.0`; no `v1.0.0` tag was cut) | yes |
| `1.1.40` | auto-rules, the modes a site turns on (ADR-109): an `auto-rules` row of `"PATTERN mode ..."` lines -- a host, which covers its subdomains, or an absolute URL prefix -- read at start-up and on a reload and applied again whenever a page commits, with the modes a rule enabled recorded on the buffer so a page that stops matching turns them off and a mode toggled by hand is never taken away; `auto-rule-add`, `auto-rule-delete` and `list-auto-rules` as the commands, `*Auto-rules*` as the report, `(anansi auto-rule)` as the internal module and six names in `(anansi api)`, with `docs/api.md` regenerated and `(veritas unit auto-rule)` as the proof | yes |
| `1.1.39` | building without maak: the README and the manual lead with the routes that need no task runner -- `flatpak-builder` (or Flathub's `org.flatpak.Builder` app, with `--disable-rofiles-fuse` and from the clone's directory) over `packaging/flatpak`'s manifest, and `cargo build --release --locked --features anansi-host/webkit-runtime` plus `guile scripts/install.scm` for a checkout -- with `maak flatpak-package`/`maak install` documented as the conveniences that also smoke and bundle; the manual names Guile 3's development files on `pkg-config`'s path as the build-time prerequisite `host/crates/guile-safe` implies (ADR-108's update) | yes |
| `1.1.38` | the Flatpak (M8-08, ADR-108): `packaging/flatpak/org.jointhefreeworld.anansi.yml` builds bdw-gc 8.2.12, Guile 3.0.11 and guile-json 4.8.0 into the GNOME 51 runtime and installs this workspace with the WebKitGTK engine through `scripts/install.scm`; an appdata module renames the desktop entry, icon and AppStream metadata to `org.jointhefreeworld.anansi`; `maak flatpak-package` builds, smokes (`--version`, `--doctor`, `--engines` in the build sandbox) and bundles it, skipping by name without flatpak or a builder; `maak release-check` reads the metadata's newest release and the packaging CI job runs the task | yes |
| `1.1.37` | a patch for the strip a tab outside a group sends: `tab.strip` rows write an absent `group-id` as the wire's `null` instead of `#f`, which the host refused as "invalid type: boolean `false`, expected u64" and answered by disconnecting the core; a Veritas test asserts the encoding inside and outside a group, and the demo film and manual clips are re-recorded with `ui-scale 140` and the frosted glass on | yes |
| `1.1.36` | the tab tree (M2-08, ADR-107): named coloured groups, custom tab names, collapse, `tab-switch`, keyboard `tab-reparent` and drag re-parenting in the strip, subtree `tab-close` with confirmation (`tab-close-subtree-confirm`) and full-shape `tab-reopen`, session datum version 2 with version 1 compatibility, new `tab.strip` group/collapse fields and `tab.click` collapse/move actions, GTK group rows/drag gestures, tree readers and six commands in `(anansi api)`, regenerated `docs/api.md` and `protocol/fixtures/policy.json` | yes |
| `1.1.35` | a friendlier, customizable start page and mouse-friendly new tab: the four `start-page-*` config rows shape the heading, message, clickable quick links and keyboard list (ADR-104); `new-tab` opens a fresh tab on it, CUA binds `C-t`, and the GTK strip's `+` button sends a `new-tab` line that becomes the existing `command` event; the `tab-new` face styles the button, `protocol/fixtures/policy.json` is regenerated, and `docs/extensions.md` tells the Lisp extension story with adblock as the worked example | yes |
| `1.1.34` | ad blocking from standard filter lists: the `adblock` mode and core compiler turn Adblock Plus/EasyList, hosts-file and bare-hostname lists into engine-neutral `block` intercept rules and a generic CSS element-hiding sheet, with compile-time exception subtraction, a named skip report and a per-buffer file-stamp cache (ADR-103); `adblock-lists` and `adblock-allow` rows, `adblock-toggle` on `C-c A`, `adblock-prompt` on `C-c L`, and eight compiler names join `(anansi api)`; `docs/api.md` is regenerated and the film is unchanged because the demo config does not enable `adblock` | yes |
| `1.1.33` | a UI scale and reports as buffers: the `ui-scale` row (50-300%) and `M-x set-ui-scale` scale every px length in the faces (ADR-071's update); `describe-face`, `list-faces`, `describe-bindings`, `describe-key`, `describe-mode` and `describe-policy` open `*Face*`, `*Faces*`, `*Bindings*`, `*Key*`, `*Mode*` and `*Policy*` instead of the echo area (ADR-051's update); `history-list` opens `*History*`; the film's typist waits for Alt+x's release and `maak reshot` re-recorded the film and clips with `ui-scale 125` | yes |
| `1.1.32` | the chrome moves and carries depth: the face vocabulary gains `:transition` and the default tab, close mark and prompt row ease (ADR-071's update), `:backdrop-blur` renders `blur(...) saturate(1.4)`, the floating surfaces carry radii and shadows, the bottom prompt floats as an inset card, a horizontal strip's tabs keep their natural width beside their close marks with a pointer cursor, and the `hint-label` font is the shorthand GTK parses (ADR-094's update); `protocol/fixtures/policy.json`, the chrome goldens and `docs/api.md` are regenerated | yes |
| `1.1.31` | a responsive website and two shell fixes: the site's header, documentation sidebar/menu and table of contents adapt to phones and wide screens, `site.css` joins the pruned stylesheet, the landing page reads the workspace version, README and the repository homepage link to <https://jointhefreeworld.org/anansi/>, and `.github/workflows/site.yml` deploys through Byggsteg while GitHub Pages stays disabled; WebKit tasks canonicalize `GUIX_LOCPATH`, `LOCPATH` and `LIBVA_DRIVERS_PATH` so bubblewrap does not mount onto a symlink destination in a Guix shell (#53); CEF builds pass `-Wl,-rpath-link` through `RUSTFLAGS` for every library libcef.so names and add `at-spi2-core`, `dbus` and `alsa-lib` to the Guix manifest and Nix dev shell (#52) | yes |
| `1.1.30` | the website ships: `website/site.scm` and `website/prune.scm` render `website/dist` cleanly, `.github/workflows/site.yml` builds and deploys it to GitHub Pages with pinned `guile-uuid` and sister checkouts, and ADR-101 records the publishing decision; element hints (#50) wear the `hint-label` face, work in same-origin frames, refuse stale elements and take per-mode `#:hints` selectors; `maak debian-package`/`maak void-package` and the packaging CI job cover the Debian and Void recipes (#44, ADR-102); `maak build-chromium` and the CEF tasks add NSS/NSPR/CUPS/udev library directories from `pkg-config` to `LIBRARY_PATH`/`LD_LIBRARY_PATH`, and `manifest.scm`/the Nix dev shell carry those libraries (#52) | yes |
| `1.1.29` | the docs read easier: `resources/anansi-squircle-small.png` (256x256, 39,545 bytes) is the logo the README shows, at 128 points; the README states what anansi is in one sentence and links the projects and standards it names, with the ADR row pointing at `docs/adr/README.md`; 77 Markdown files are re-wrapped so no paragraph runs past four lines or three sentences (2,924 to 5,251 paragraphs, the longest 40 lines to 13) and seven flattened `- item` runs are bullet lists again; text-preserving, with no change to the browser | yes |
| `1.1.28` | page ends and an opaque prompt panel: `scroll-to-top` / `scroll-to-end` bound to `HOME` / `END` in every scheme (`M-<` / `M->` in emacs, `C-HOME` / `C-END` in cua, `gg` / `G` in vi); the host stops adding a second `S-` to shifted characters, fixing `M-<`/`M->` and existing capitals; the prompt box gains the `anansi-prompt` class and the `prompt` face (opaque in both themes, part of frosted glass), with regenerated key/policy fixtures, refreshed palette golden and re-recorded film | yes |
| `1.1.27` | Void and Debian packaging: `packaging/void/anansi/template` (xbps-src, cargo build style with WebKitGTK) and `packaging/debian/anansi/debian/` (debhelper control, rules, changelog, copyright, watch, metadata, autopkgtest smoke), both installing the recipes' layout through `scripts/install.scm --destdir`; `scripts/install.scm` gains `--destdir` and `--guild` | yes |
| `1.1.26` | the published film is re-recorded on v1.1.25's chrome: `resources/anansi-demo.gif` (short cut), `resources/anansi-demo.mp4` (long cut) and all fifteen per-feature clips under `resources/docs/` are rebuilt by `maak reshot` with refreshed manifests and SHA-256s; the new clips show the DevTools context-menu row, the M-x overlay prompt and the resized frame filling the window | yes |
| `1.1.25` | DevTools joins the right-click context menu; the M-x prompt is a bottom overlay so it no longer grows the window; the window reports its page-area size (`size` lines) and the host/core wire `window.resized` to `resize-frame!`, so buffers and splits fill the window (ADR-050's amendment; protocol grows to thirty-one events) | yes |
| `1.1.24` | #47 settles (ADR-080's amendment): `host/crates/chrome/tests/native_engine.rs` asserts `save_page` PDF and screenshot BMP in the pane-hosted window, a pushed `FindChanged` and a zoom visible in the pane's pixels, a permission deny/allow through `apply_permission`, a pushed `engine-download` report whose bytes land under `ANANSI_DOWNLOAD_DIR`, and a window refusing an unhostable `--engine` name with a sentence; the window's poll timer reads a shared busy cell before borrowing `EngineHost` so a print's nested GTK loop no longer re-enters it; the README shows `resources/anansi-squircle.png`, a 1024x1024 squircle logo | yes |
| `1.1.23` | #51 settles (ADR-098, ADR-099, ADR-100): the which-key panel's caps (`which-key-max-chars/rows/lines`) and the tab strip's constants (`strip-title-max-chars`, `strip-close-glyph`) become core config rows carried on `keymap.changed` and `chrome.layout`; `prompt.rank` is retired from the wire, the host dispatch, the tests and the handler budget; a download's name and directory stay the host's (ADR-099); `(anansi api)` re-exports every `(anansi face)` and `(anansi policy)` export (ADR-100) and `docs/api.md` is regenerated | yes |
| `1.1.22` | a checkout installs itself (ADR-097): `scripts/install.scm` writes the recipes' layout into any absolute prefix with wrappers, compiled core, CEF resource links and docs; `maak install` builds a release with the engines this machine can build and installs it; `maak install-smoke` checks that layout inside `maak ci`; the recipes install a PNG icon (`resources/anansi.png`) and `docs/manual.md`; `maak install` honours `ANANSI_PREFIX` (default `$HOME/.local`) | yes |
| `1.1.21` | the macOS platform answers and the packaged core is compiled (ADR-096): `platform-macos` resolves its four directories in Apple's Library layout and implements the private filesystem, `exec`, `stop_request` and the local `AF_UNIX` transport, while its twelve macOS-framework services remain named refusals; `scripts/compile-core.sh` compiles the Guile core into `lib/guile/3.0/site-ccache` for both `guix.scm` and `default.nix`, `resources/anansi.metainfo.xml` installs under `share/metainfo/`, and `scripts/release.scm` reads its digest from `sha256sum`, `shasum -a 256` or `openssl dgst -sha256` | yes |
| `1.1.20` | the host keeps no table of its own (ADR-095): face `:hover` attributes render the interaction stylesheet so a mode can restyle hover and `native.rs` keeps no CSS; the policy bundle's eighth section `downloads` carries `(anansi download)`'s unsafe-extension list to the host, which installs it on `policy.set` (bundle version 2); `chrome.mode-line` carries an optional `title` (the focused page's title and the browser's name) that the window applies with `set_title` | yes |
| `1.1.19` | the page comes to the keyboard (ADR-094): `hint` / `hint-new-tab` / `jump-heading` read the focused page with one `view.command` `evaluate` and offer its links, controls and headings as prompt rows (`C-c h` / `C-c n` / `C-c j` in emacs, `M-l` in cua, `f` / `F` in vi), `describe-bindings` (`C-h b`) prints the composed grammar, `tab-reopen` (`C-x t u`) pops a twenty-deep reopen stack; the CI workflow parses again after failing in zero seconds since v1.1.8, because `continue-on-error` is not legal on a job that calls a reusable workflow and the Servo job is now opt-in via `ANANSI_SERVO_CI` | yes |
| `1.1.17` | the README shows the film again and the docs lose their numbering: the figure is `[![the short film](resources/anansi-demo.gif)](resources/anansi-demo.mp4)` because GitHub strips a raw `<video>` (ADR-089's update); ADR-092 drops the 46 numbered headings of design, architecture, core, host, quality and repository and rewrites every "Section N.M" citation in the tree -- chapters, ADRs, README, docstrings, comments, `protocol/schema.json`, `maak.scm` -- to the heading's name, with "Section 11/16/18" mapped to the roadmap, the guile-safe rules and the sibling rules; `scripts/docs-consistency.scm` loses its numbered-heading reader and the "Section N.M has no numbered heading" finding, the fixture tests drop the matching case, and a generated layout path (`reports/`, `target/`) matches with or without its trailing slash and `maak unit` makes `reports/` when it is missing, so the gate passes on a fresh clone (with a fixture test that removes `reports/`) | yes |
| `1.1.16` | every document is Markdown (ADR-091): the chapters under `docs/`, the ADR index (`docs/adr/README.md`), the fixture and golden notes, the sibling pins and the generated API reference (`docs/api.md`) are `.md` and no `.org` file is tracked; link descriptions that were file names (`manual.org`, `design.org`, ...) are the document's title ("the manual", "the design"); `scripts/docs-consistency.scm` reads Markdown links and images, the layout block's fence and pipe tables only, `scripts/docs-gate.scm` generates Markdown, `scripts/release.scm` reads `docs/release-notes.md` with the heading shift and no Org pass, and the docs-consistency fixture tests are written in Markdown (with a broken-image case) | yes |
| `1.1.15` | the film shows the chrome, faster, and the README is Markdown (ADR-090's update): `scripts/demo-gif.scm` grows from 29 scenes to 40 (the short cut from 13 to 19) with the tab strip walked page by page (motion), a tab through M-x's `tab-new`, `M-x ui-preset` with `emacs-vertical` and `chrome-glass`, the frosted glass at 50% over a live page and the same pointer menu opaque, `C-x 3` and the windmove chords walking three panes (motion); holds are shorter and the long cut's extra is 0.3 s, so forty scenes fit about seventy-five seconds; the film waits for a prompt's snapshot to show the rows a typed line names and types a mis-typed line again (the find scene had filmed "Lpsi"), the features `preset`, `glass` and `vertical` join `maak doc-gifs` (fifteen clips, embedded in the manual), and `README.org` becomes `README.md` with `scripts/docs-consistency.scm` checking Markdown links | yes |
| `1.1.14` | the demo film visits live sites, moves and ships a clip per feature (ADR-090): `scripts/demo-gif.scm` gains live-site scenes (Hacker News, the Wikipedia article on GNU Guile, `srfi.schemers.org`, `guix.gnu.org`, `example.org`, each waited on and probed at start-up with a named refusal), a **motion** scene recorded with `x11grab` at 30 frames a second while the host eases the wheel, `--by-feature DIR` (one GIF per feature from one session) and `--gif-width`; `maak film`, `maak doc-gifs` and `maak reshot` join `maak gif` and `maak video`; the README embeds the 74-second video, the manual embeds twelve 720-wide clips from `resources/docs/`, and `docs/hacking.md` says a visible change re-shoots the film before it cuts the release | yes |
| `1.1.13` | M8-06 (#43, ADR-088): the pinned CEF runtime is a package -- `cef.scm` and `cef.nix` pin the archive by SHA-256 and unpack it into the layout the bindings read; `guix.scm` and `default.nix` compile `cef-runtime` in, set `CEF_PATH` for the build, install the runtime's resources beside the binaries and export `ANANSI_CEF` from the wrapper, so an installed `anansi --engines` answers chromium available with no cache and no network; the packaging smoke asks that question and the new `maak packaged-conformance` drives the Chromium conformance suite against the packaged distribution with the sandbox on | yes |
| `1.1.12` | Smooth scrolling in the host: unmodified wheel notches (80 logical points) and `view.command scroll` are eased over the 16 ms frame clock in capped steps that sum exactly, while trackpad gestures and modified wheels keep the engine's path (ADR-087); `scroll-page-down` / `scroll-page-up` move the focused page by 90% of the pane and are bound to `C-v` / `M-v` in Emacs and `PGDN` / `PGUP` in every scheme; prompts gain `C-n` / `C-p`, `TAB` / `S-TAB`, `M-n` / `M-p`, `C-g`, `PGDN` / `PGUP`, `HOME` / `END` and `C-r` / `C-s` with canonical `prompt.input` keys; `C-r` opens backward find in Emacs | yes |
| `1.1.11` | The right-click context menu is configurable: `context-menu` is `traditional` by default (a pointer-anchored menu whose selection follows the mouse) or `emacs` (the Emacs + Vertico bottom prompt), while `M-x context-menu` is always the ordinary prompt (ADR-085); Chromium's devtools row is `yes` through CEF's `ShowDevTools` and `HasDevTools`, opened by `M-x devtools` and proved by `cef-probe` and `cef_capture` (ADR-086); the README demo GIF adds both menu styles and Chrome DevTools | yes |
| `1.1.10` | Issue #48 (#48, ADR-080): `maak bench-webkit-native` measures the windowed native WebKit session at 1280×720 through the engine-control wire -- first frame, typed input to the page's repaint and one `evaluate` round trip -- into `reports/bench/webkit-native.json`; the release run measured p95 251.3 / 32.4 / 6.4 ms, the rows are gated against `config/budgets.scm`'s `webkit-native-scenarios` with ceilings 1000 / 160 / 40 ms through `scripts/budget-gate.scm --webkit-native` (seeded by `maak budget-seed` and proved by `host/crates/anansi-host/tests/budget.rs`), the harness reads pixels via Xlib off a private Xvfb, names its gaps and skips by name without WebKitGTK, display, Xvfb or Xlib, and the CI WebKit budgets job runs the task beside `maak bench-webkit` | yes |
| `1.1.9` | M7-04 (#11, ADR-084) settles M7's last open task -- the window's input method is two-pass (the host sends the core's claimed chords with every window state, the window's `GtkIMMulticontext` sees only unclaimed keys, and WebKit draws the pre-edit and inserts the commit through a page-owned `WebKitInputMethodContext`), the window reports its surface's scale and monitors (`display <json>`) so pages render at device pixels, and `resources/fixtures/bidi.html` is the bidi fixture the probe lays out -- and the first slice of the Emacs Lisp client (M13, #22, ADR-049, ADR-083): the core serves an opt-in editor client endpoint on its own socket (`client.sock`, mode 0600, its own protocol version, a launcher-minted token published mode 0600 as `client.token`) with `client.hello`, `client.state`, `client.registry`, `client.command` and `client.search` plus the two coalescible projections (`client.state` and `client.registry`, one pending slot each, replaced never queued); `client.command` runs a name through `call-interactively` and refuses `needs-arguments`, `unknown-command`, `command-error` and `unknown-method` by name; `editors/emacs/anansi-client.el` and `anansi.el` connect, mirror the session state, offer `completing-read` over the live registry, open URLs, switch tabs, write an Org outline of the tab tree and an Org link to the focused page, and search history and bookmarks; `maak emacs` byte-compiles the client and runs its ERT suite against an in-Emacs protocol double, and the `client` config row (or `ANANSI_CLIENT`) opts in | yes |
| `1.1.8` | M7-03 (#10, ADR-081) and the first experimental Servo slice (M12, #21, ADR-082) with engine build presets: Chromium's page accessibility tree comes from CEF's windowless accessibility handler -- the render handler returns it, `--force-renderer-accessibility` makes the renderer build the tree, the adapter applies Chromium's `AXTreeUpdate` stream per view and exports `role`/`name`/`description`/`children` JSON (`source: "cef-ax"`, capped at 1,200 nodes/depth 40); `m7_03` proves heading/link/button and a second page replacing the first, `cef_capture` requires `view.command accessibility-tree`, the engine capability matrix's row and `--capabilities` are `yes`, and the chrome's smoke test walks the accessibility bus like a screen reader.  `anansi-engine-servo` drives `libservo` 0.9 on a software rendering surface behind `servo-runtime`, marked `experimental` in `--engines`/`--doctor`, its capability matrix honest about every gap, `maak servo-probe` passing against real libservo and a non-blocking CI job; `anansi-host` gains `chromium`/`webkit`/`servo`/`all-engines` feature presets and `maak build-chromium`/`build-webkit`/`build-servo`/`build-all-engines`; `anansi-store` moves to `rusqlite` 0.38 for one workspace SQLite | yes |
| `1.1.7` | M6-01c (#30): Chromium's permission handler sends `view.permission-request` to the core and applies `view.permission-decision` through `Engine::apply_permission`; the core answers a stored decision or the duration prompt without leaving a page waiting, CEF's own content setting is reset on the next visit, the engine capability matrix's permissions row and `--capabilities` are `yes`, and real-browser checks prove deny/grant on geolocation and a stored denial across two sessions | yes |
| `1.1.6` | ADR-080's last named gap (#45): each pane-hosted WebKit view's wrapper is a labelled accessible group (`anansi webkit view <n>`), so `accessibility_tree` finds the view by name on the AT-SPI bus, `M-x accessibility-tree` answers in a windowed session, and two views in a split export their own pages; `host/crates/chrome/tests/native_engine.rs` loads two pages with distinct headings and requires each export to carry its own (named skip without an accessibility bus; `dbus-run-session` is enough) | yes |
| `1.1.5` | two gates: `maak docs-consistency` checks README.md, the docs chapters and the ADR records against the live config/key modules and the tree (file links, ADR and Section numbers, paths, `maak` tasks, `ANANSI_*` variables, manual settings and key tables, the engine capability matrix, ADR headers and index rows), and the display-backed check `host/crates/chrome/tests/golden.rs` renders fixed chrome states through `anansi-window` on a private Xvfb and compares named region crops against committed golden images under `host/crates/chrome/tests/golden/` (both run in `maak ci`) | yes |
| `1.1.4` | independent tabs and buffers: a `split-buffer` row (`same` or `independent`), a navigation away from a shared buffer forks a new buffer for the focused pane, `new-buffer` / `open-url-new-buffer` / `switch-buffer-here` under the new `C-x 4` prefix, a gold accent on a split whose panes show different pages, and a twenty-scene demo film | yes |
| `1.1.3` | the `C-x 8` character and emoji pickers: `insert-char` (`C-x 8 RET`) searches a curated table of characters by name, alias or code point and accepts any Unicode scalar value typed as `2014`, `#x2014`, `0x2014`, `U+2014` or `#d8212`, and `insert-emoji` (`C-x 8 e`) searches a curated emoji table grouped as smileys, gestures and people, animals and nature, food and drink, travel and places, activities, objects, symbols and flags; both insert at the caret of the focused page field through one `evaluate` script with the input events a page framework expects, and a page with no focused editable field refuses by name | yes |
| `1.1.2` | more UI presets and a more Emacs-shaped chrome: ten presets ship (`emacs`, `chrome`, `vi` and their `-glass` and `-vertical` variants, plus `minimal`), the emacs scheme adds `C-x b` (switch-buffer) and `C-x C-s` (save-page) beside `C-x C-f` (open) and puts the completion stack under the `M-s` prefix (`M-s l` `consult-open`, `M-s r` `consult-search`), and the frosted glass, blur, chrome opacity, accent colour, theme and which-key rows each have a command that changes them at once (`enable-frosted-glass`, `set-blur`, `set-chrome-opacity`, `set-accent-color`, `set-theme`, `toggle-which-key` and their siblings) | yes |
| `1.1.1` | a documentation pass, no code changed: every document scanned against the tree -- the engine capability matrix rows that contradicted the adapters' own `--capabilities` answers fixed, `docs/adr/README.md` added (the index of the 38 records, with the numbering gaps explained), ADR-041..048 marked accepted and 054..063 given the standard header, the repository layout and the process diagram rebuilt from the real tree, the engine-control wire in the port contract, and the manual, quality, design, hacking, core, host, security and glossary chapters brought back in line | yes |
| `1.1.0` | M9: WebKit on Linux -- the last task settles (M9-07, #36, ADR-080): a windowed WebKit session hosts the adapter in the window, each view's `WebKitWebView` is a child of the page area at its pane's rectangle, the host drives it over an engine-control wire on the window's own pipe (request and answer by id, events and download reports pushed, no frames), input stays ADR-045's, the off-screen adapter stays the shape for every session with no window, and the accessibility export is refused by name in the native shape at v1.1.0 (closed by #45: each pane wrapper carries a per-view accessible name); `maak conformance-webkit` runs the native session beside the off-screen suite | yes |
| `0.56.0` | UI presets: `(anansi preset)` names a shape once (a checkable alist of the chrome's ordinary rows), three ship (`emacs`, `chrome`, `vi`), `M-x ui-preset` opens one prompt that switches the browser's shape at once with the current preset marked `current` and offered last, a `ui-preset` config row starts a session from one as a base layer under the file's own rows (which a reload reads again), and a mode can define a preset of its own with `define-ui-preset` | yes |
| `0.55.0` | the chrome shows more: every tab carries a close mark (a Button named for the tab it closes) beside its title, the mode line gains a `zoom` span (`1.5x`) and a `find` span (`3/17`) that appear only when they have something to say, the prompt's annotation and the close mark have faces of their own and hover tints a tab or a prompt row, and `open`'s searches go to the engine a new `search-engine` setting names | yes |
| `0.54.0` | M6-04 and M7-06 settle: a real WebKit page is driven through the `frame` backend with its bitmap and screencast asserted (`maak conformance-webkit`), the socket reads `SO_PEERCRED` and refuses a peer from another user before the hello, a mode's capabilities are the closed five with a prompt on first enable and a session grant `describe-mode` prints, and the configuration language is a positive allow-list with a wall-clock bound (ADR-079) | yes |
| `0.53.0` | M9-10 and M9-04 settle: the WebKit bench soaks 60 attach/destroy churn cycles under M7-02's 15% threshold, the window's input method is a named, measured limitation (a `GtkIMContext` on the key controller has GTK 4.22 consume printable keys as commits, taking the core's bare-letter bindings with it, so the window attaches none and composition waits for #36), and `webkit-webdriver` is retired after a spike measured that it needs a display and has no endpoint for any row M9 was measured on (ADR-076, ADR-078); #36 (the native widget) is M9's last open task | yes |
| `0.52.0` | M9-10 starts: the WebKit probe checks an IME commit (pre-edit accepted, named limitation), fractional scaling at 1.25/1.5 (frame size and hit test proved; upscaled snapshot blur named) and video after `canPlayType` with a named skip for this machine's missing GStreamer plugins, and `maak webkit-probe` generates the VP8 fixture; the window's `GtkIMContext` producer, pre-edit rendering, the churn soak and the #36/#40 decisions are parked (ADR-075) | yes |
| `0.51.0` | M9-09: the WebKit adapter's budgets on Linux -- `maak bench-webkit` measures its first frame, steady snapshot, input-to-frame on the host frame clock, attach/destroy and a memory soak into `reports/bench/webkit.json`, `config/budgets.scm` gains `webkit-scenarios`, `scripts/budget-gate.scm` gains `--webkit`, the CI job skips by name without WebKitGTK, and `maak release-check` reads `default.nix`'s version (ADR-072) | yes |
| `0.50.1` | the demo film is re-shot with the new UI: frosted glass and an accent in the demo config, and its final reload moves the tab strip to the left, showing the vertical strip and the Emacs-capable `chrome.layout` event | yes |
| `0.50.0` | appearance and interface as Scheme values: the face vocabulary gains `:opacity`, `:shadow` and `:backdrop-blur`, `apply-appearance!` turns the `frosted-glass`, `blur`, `chrome-opacity` and `accent-color` rows into one stylesheet, and a `chrome.layout` event lets the config choose the `browser` or `emacs` interface and draws a vertical `left`, `right` or `off` tab strip (ADR-071) | yes |
| `0.49.0` | the README says what anansi is now (124 lines of status to 51, no release-by-release replay) and the demo film drives either engine -- `ANANSI_ENGINE` picks it, the steps are chords rather than a fixed click, and it gained the which-key panel, a zoom and a live config reload that flips the chrome's theme; twelve scenes in 19.4 s, re-shot with WebKitGTK (ADR-070) | yes |
| `0.48.0` | M9-03 finished: every view's `NetworkSession` carries WebKit's Intelligent Tracking Prevention (off by default in WebKitGTK, so it is set and asserted), the saved content filter is content-addressed and loaded rather than compiled when a rule set comes back, and a replaced or cleared rule set takes its saved filter -- and its filter on every view -- with it (ADR-069); the probe also proves a cookie one view sets is invisible to another, and `maak webkit-probe` passes 29 checks | yes |
| `0.47.0` | M9-08: WebKit's request rules, measured -- a block rule now names the request's host in its `url-filter` (WebKit's `if-domain` is the top-level document's domain, so a rule blocked nothing to another page's subresource and everything while on the blocked page), and `make-https` and `modify-headers`, which WebKitGTK 2.50.3 parses and does not apply, join `redirect` as named refusals (ADR-068); the probe proves a block against a listener with a control, and `maak webkit-probe` passes 26 checks | yes |
| `0.46.0` | M9-06: a WebKit page's accessibility tree -- WebKitGTK's public API has no accessibility call, so the adapter reads the tree from the session's AT-SPI bus, where WebKit publishes it for screen readers: the registry's applications, this process's own root, the view's window, and the node the web content process serves, walked the way an assistive technology walks it (ADR-067); `EngineCapability::AccessibilityTree` and the engine capability matrix's accessibility row for WebKit become `yes`, and `maak webkit-probe` passes 25 checks | yes |
| `0.45.0` | M9-05: a headless PDF writer on WebKit -- `print_pdf` drives `WebKitPrintOperation::print()` to GTK's "Print to File" backend so `save-page kind=pdf` writes a real `%PDF-` file with no dialog (ADR-066); the engine capability matrix's print row for WebKit becomes `yes`, and `maak webkit-probe` passes 24 checks | yes |
| `0.44.0` | M9 continues: devtools on WebKit (developer extras and `WebKitWebInspector`), permissions (a queued request resolved by `apply_permission`), document-start preloads as a new engine capability and trait call (ADR-065), download cancellation tested, a WebKitGTK version report in `--doctor` and `--engines`, and `ANANSI_ENGINE` choosing the engine for `maak browse` and `maak window` | yes |
| `0.43.0` | M9 starts: the WebKit adapter -- `anansi-engine-webkit` over WebKitGTK 6.0 on GTK 4, behind a `webkit-runtime` feature that is off by default, each view an off-screen WebView in a minimized window whose snapshot frames travel on the page surface; `Bitmap` moves to `anansi-view`; `ANANSI_ENGINE=webkit`, WebKit's the engine capability matrix in `--capabilities`, and `maak webkit`, `maak webkit-probe` and `maak conformance-webkit` (ADR-064) | yes |
| `0.42.0` | M8-01: `guix.scm` and `default.nix` (and the flake's `packages`) install the three binaries, the core and the configuration vocabulary with a wrapped launcher; `maak guix-package` and `maak nix-package` build and smoke the installed program | yes |
| `0.41.0` | M8-02 continues: the ipc transport's socket becomes the platform's (`bind_local`, `LocalListener::accept`, `connect_local_stream`, with `LocalStream` in the contract), so `anansi-ipc` names no OS type | no |
| `0.40.0` | M8-02 continues: the host picks its platform crate by feature (`anansi_host::platform`), the `--doctor` report moves to `anansi-platform` and derives from the trait, and `maak tiers` compiles the host against each tier's crate | no |
| `0.39.0` | M8-02 continues: `Platform` gains `exec`, `stop_request` and `connect_local`, so the launcher and the REPL client carry no `std::os::unix` import and no `tokio::signal::unix` | no |
| `0.38.0` | M8-02 continues: `Paths`, `DirKind` and `PathError` move to `anansi-platform`, and `Platform` gains `paths` and `create_paths`; the host resolves its directories through the trait | no |
| `0.37.0` | M8-02 continues: `Service`, `ServiceError`, `Clipboard` and `Notifications` move to `anansi-platform`, and `Platform` extends both service traits; the Linux, macOS and Windows crates answer them | no |
| `0.36.0` | M8-02 continues: the socket's mode and the launcher's private runtime directory go through the `Platform` trait (`make_private_directory`, `make_private_socket`, `is_socket`), so no file mode is set outside `platform-linux` | no |
| `0.35.0` | M8-02's first slice: the `anansi-platform` trait (platform identity and service inventory), implemented by `platform-linux` and by compile-checked `platform-macos` and `platform-windows` stubs | no |
| `0.34.0` | M8-04's documentation gap closed: every exported procedure and macro in the core has a docstring, so `dokgen check` passes | no |
| `0.33.0` | a mouse-friendly chrome: click a tab to switch, middle-click to close, mouse back/forward navigate the visit tree; a chrome-only state change no longer repaints the page | no |
| `0.32.0` | M8 starts: `maak release` with a reproducible dry run and an SBOM, the policy bundle and the window state line frozen as the port contract, the generated API reference and the v0.4 migration note | no |
| `0.31.1` | the window crash fix: long URLs and titles ellipsize instead of widening the window past the GPU's texture limit, and accessible roles are set once (the echo area is two labels) | no |
| `0.31.0` | M7's next slices: the page tree export, the headless `frame` backend and its budget row, the budget artifact on the run, the IME wire and M7-04 matrix, the Veritas bound, and M7-05's fuzz smoke, crash drills, config sandbox and threat model | no |
| `0.30.0` | M7-03 starts: the chrome's accessible tree (tab list, mode line, echo, prompt) and the chrome render budget | no |
| `0.29.0` | M7-02: a 1,000-navigation memory soak with a 15% threshold and an artifact | no |
| `0.28.0` | M7-01 starts: the budget gate, its per-path baseline, and the numbers it sits beside | no |
| `0.27.1` | M-x palette latency: one keymap per refresh instead of one per command | no |
| `0.27.0` | M6-07: a site's sitemap is offered before any page is crawled | no |
| `0.26.0` | M6-01 finishes: a request-header rewrite, and the rows without an adapter refuse by name | no |
| `0.25.0` | M6-01 capture: `save-page` writes a PDF or a BMP, and downloads pass a real check | no |
| `0.24.0` | M6-01 starts: every row of the engine capability matrix has a test, and `--capabilities` prints the matrix | no |
| `0.23.1` | the which-key panel stays over the page, keeps the window still and lets a click pass | no |
| `0.23.0` | which-key shows a pending prefix's keys and commands, on by default | no |
| `0.22.1` | the job cancel reaches the crawl, so a stopped crawl still writes its files | no |
| `0.22.0` | M6-06: one site crawled into a digest-checked outline and a sitemap | no |
| `0.21.0` | M6-05's menu slice: a mouse context menu with link and selected-text rows | no |
| `0.20.0` | M6-05's first half: the content path, the reading modes, a Lisp context menu | no |
| `0.19.0` | the M6-01 finish: a real per-site clear, the blocklist on the wire, a checked Tor exit | no |
| `0.18.2` | the version is read at runtime, so a warm Guile cache cannot keep an old one | no |
| `0.18.1` | the report says what the loader can use, and the launcher forwards it | no |
| `0.18.0` | the engine's version is probed and refused by name before it is loaded | no |
| `0.17.1` | documentation and task tracking; no browser change | no |
| `0.17.0` | the first M6 slice: a packaged find script in a real page, a proxy context per view, request rules | no |
| `0.16.0` | the fourth M5 slice: clearing site data, safe downloads | no |
| `0.12.0` | the first M5 slice: permissions and certificate exceptions | no |
| `0.10.0` | the window tiles, `M-x` arguments, the core's mode line | no |
| `1.0.0` | M8: Linux, Chromium, daily-drivable | yes |
| `1.1.0` | M9: WebKit on Linux | yes |
| `1.2.0` | M10: macOS | yes |
| `1.3.0` | M11: Windows | yes |
| `1.4.0` | M12: Servo, experimental | experimental |
| `1.5.0` | M13: the Emacs Lisp client | yes |

M0–M5 are done and their issues are closed or never opened, and M9 is done (#36
closed in `v1.1.0`, ADR-080).

What is left of the Linux line is the loose ends beside it: M6 has #2 open (with
#28 for the runner image); Chromium's permission handler (#30, M6-01c) settled
in `v1.1.7`; M7 has every task settled -- #10 (M7-03, accessibility) in `v1.1.8`
and #11 (M7-04) with ADR-084 -- with #42 closed in `v0.54.0` (its client-wire
half tracked in #22); M8 has #13 open with its remaining work split into #43
(settled in `v1.1.13`, ADR-088) and
#44, and its packaging smoke waits on the runner image (#28); ADR-080's one
named gap, #45 (a per-view accessible name so the native shape exports the page
tree), is closed.  Outside the 1.0 line, M12's first slice (#21, the
experimental Servo adapter) landed in `v1.1.8` as an opt-in experiment
(ADR-082), and the engine build presets came with it.

The full release history is in the [GitHub
releases](https://github.com/jjba23/anansi/releases).

# Taking a task

- One task, one branch, named after the id: `m6-01-storage-clear`.
- The pull request says which issue it closes and how the change was verified.
- A task that is blocked, ambiguous or bigger than a week stops and writes the
  question in its issue; a decision that changes an interface is an ADR first.
- The definition of done is in [the hacking guide](hacking.md) and in the task
  issue itself: code, tests at the owning layer, a docstring and manual entry
  for user-visible behaviour, `maak ci` green.
- A task a viewer would see — a command, a key, a chrome or face change, an
  engine behaviour — also re-records the film (`maak reshot`, ADR-089, ADR-090)
  and says so in the release notes; the gate cannot see a stale GIF, so the
  person or agent cutting the release has to.
