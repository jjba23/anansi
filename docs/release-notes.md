# v1.1.48 -- a supervised filter-list refresh for adblock

This is `v1.1.48`.  Issue #60 closes: an adblock user no longer downloads
EasyList or another list by hand.  `adblock-update` asks the host for a
supervised `fetch-list` job that downloads the configured HTTP(S) lists with a
per-URL timeout and size cap, writes each destination atomically only after the
whole response arrived, keeps the previous file on any failure and names the URL
and reason for a refusal.

## Configuration and the command

- `adblock-sources` is a new string-list row, default `()`: each entry is one
  `"URL = PATH"` line with an HTTP or HTTPS URL and the destination file.
  `--check-config` refuses a malformed row or a non-HTTP(S) URL by name.
- `adblock-timeout` (integer 1-600, default `30`) and `adblock-max-bytes`
  (integer 1024-104857600, default `5242880`) bound each request.
- `adblock-update` on `C-c F` starts the `fetch-list` job from those rows; a
  session with no source row refuses by name.  The mode and the pure compiler
  still do no network I/O, a downloaded list stays data parsed by the next
  `adblock-compile`, and the mode's stamp cache sees the replaced file.
- `adblock-prompt` lists the configured source rows and the last refresh's UTC
  time and result: no refresh yet, running with its start moment, or the
  finished status with the host's sentence.

## The job and the CLI

- The host's job kind table learns `fetch-list`: a `source` argument whose
  non-empty newline-separated rows become repeated `--source` flags, beside
  optional `timeout` and `max-bytes`.  The launcher passes
  `ANANSI_FETCH_LIST_SOURCES`, `ANANSI_FETCH_LIST_TIMEOUT` and
  `ANANSI_FETCH_LIST_MAX_BYTES` and execs the core's `fetch-list` action.
- `anansi fetch-list --source "URL = PATH" [--timeout N] [--max-bytes N]` is
  the same child by hand.
- The child prints one JSON progress line per row and a final summary; a
  timeout, an HTTP error, an oversized response, a malformed row, a non-HTTP(S)
  URL and a write failure are refused by name; any failure exits non-zero and
  leaves the old file untouched; a cancelled job stops between rows and keeps
  the lists already written.
- Job records carry start and finish moments; `(anansi api)` gains
  `job-registry-latest`, `job-status`, `job-summary`, `job-message`,
  `job-reason`, `job-started` and `job-finished`, and `docs/api.md` is
  regenerated.

## Underneath

- `core/anansi/list-source.scm` is the pure source-row parser and finding;
  `core/anansi/list-refresh.scm` is the download loop with atomic writes and
  injectable fetch, progress and cancellation; the araneola wrapper accepts a
  byte limit.
- Tests: `(veritas unit list-refresh)` proves parsing, atomic replace, kept old
  files, named refusals, progress, cancellation and a local HTTP server job;
  `modes.scm` proves the job arguments, prompt rows and stamp-cache recompile;
  `config.scm`, `job.scm`, `api.scm` and the host's `jobs`, `config_cli` and
  `launcher` tests cover the rest.  Veritas is 958 tests and 4752 assertions.
- ADR-114 records the decision; the manual, extensions, host, core, architecture
  and repository chapters and the schema's kind sentence describe the job.
- Version `1.1.48` in every copy; the demo film is unchanged, as its configured
  scenes show none of these surfaces.  A schedule is not in this slice: the
  refresh is an explicit command.

# v1.1.47 -- search templates, start-page cards and persistent downloads

This is `v1.1.47`.  Three gaps from the post-1.1.46 queue close: a custom search
engine, a new-tab page that shows local history and bookmarks, and a download
table that survives a restart.

## Search: a custom URL template

`search-engine-url` is a new string row: an HTTP or HTTPS URL with `%s` where
the percent-encoded query goes.  When it is non-empty it replaces the
`search-engine` preset for `open` on plain text and for the web row of
`consult-search`; a URL is still a URL and opens unchanged.  `--check-config`
refuses a template without `%s`, a template outside HTTP/HTTPS and one
containing whitespace, leaving the empty default in force.  The replacement
helper is `search-url-template` in `(anansi internal lenkesamler)` and the
encoding is the same UTF-8 percent-encoding the presets use.

## Start page: recent visits and bookmarks cards

Four rows join the start page's shape: `start-page-show-recent`,
`start-page-recent-limit`, `start-page-show-bookmarks` and
`start-page-bookmark-limit`.  With the switches on, `anansi:start` renders a
Recent visits card built from the session's visit tree, newest first, and a
Bookmarks card built from the bookmark tree, each capped by its limit (0 through
20, default 5).  Only HTTP and HTTPS addresses become anchors, titles and URLs
are escaped by the SXML writer, duplicate addresses appear once, long values are
clipped and an empty list draws no heading.  The cards read local state only and
a reload reaches the next new tab.

## Downloads: rows that survive a restart

The core now writes its download rows to `$XDG_STATE_HOME/anansi/downloads.scm`
(or `$HOME/.local/state/anansi/downloads.scm`; `ANANSI_DOWNLOADS_FILE` names
another), beside history and session, as a versioned s-expression with a SHA-256
digest, mode 0600 and a hundred-row cap.  A row is written when a download first
appears and when it ends.  A completed, cancelled or failed row is loaded at
start; a row that was still running comes back failed with a sentence saying the
browser ended before it finished.  `downloads`, `consult`, `download-open` and
`download-reveal` see the restored rows.  The host accepts a restored row's
`path` beside an id it does not hold (the protocol's params gain the optional
field), so a file can still be opened or revealed after a restart; a missing
file and an executable are refused by name.

## Underneath

- `core/anansi/download-file.scm` holds the envelope, cap and running-row
  interruption; `core/anansi/download.scm` carries start and finish times and a
  registry constructor from rows; `core/anansi/core.scm` loads and saves the file
  at start and end.
- Tests: config and session tests for the search template, pages and session
  tests for the cards, `(veritas unit download-file)` and the download/session
  persistence tests, and a host download-table test for the restored path.  The
  Veritas suite is 944 tests, up from 933.
- `protocol/schema.json` documents the optional `download.open` and
  `download.reveal` path and `protocol/fixtures/valid-m4.jsonl` carries one.
- Version `1.1.47` in every copy; the demo film is unchanged, as its configured
  scenes show none of these surfaces.

# v1.1.46 -- nine popular extensions, re-implemented as Lisp modes

This is `v1.1.46`.  The shipped mode collection grows from eight to seventeen:
nine browser extensions people install elsewhere are files under
`core/anansi/modes/` here, written against `(anansi api)` and nothing else.

## The nine modes

Each is a mode value, a `C-c` keymap, a toggle command and the rules the
existing policy bundle already carries -- no new extension API and no new name
in `(anansi api)`.

| Mode | Key | What it does | Declares |
| --- | --- | --- | --- |
| `clean-urls` | `C-c Q` | Drops known tracking query parameters and navigates once to the clean address (ClearURLs) | `network` |
| `cookie-banner` | `C-c O` | Hides consent containers and clicks a site's own reject control when one is there | -- |
| `grayscale` | `C-c G` | A full grayscale filter on the page root | -- |
| `high-contrast` | `C-c C` | A contrast boost, underlined links and a visible `:focus-visible` ring | -- |
| `no-autoplay` | `C-c T` | Pauses video and audio, clears `autoplay` and watches for new media | -- |
| `no-image` | `C-c I` | A `block` rule over the `image` resource type and a sheet that hides image elements and backgrounds | `network` |
| `no-motion` | `C-c M` | Stops animations, transitions and smooth scrolling | -- |
| `no-script` | `C-c S` | A `block` rule over the `script` resource type; inline scripts still run | `network` |
| `no-webgl` | `C-c V` | Canvas and offscreen canvas refuse the WebGL context names | -- |

## How they are built

- **Request rules stay compiled policy.**  `no-image` and `no-script` compile
  one `block` intercept rule each over the closed resource-type vocabulary, so
  the host refuses the request and no Lisp runs on the request path.
- **Sheets and scripts are data.**  `grayscale`, `high-contrast` and
  `no-motion` are one CSS rule each; `cookie-banner` compiles a sheet and a
  script; `no-webgl` and `no-autoplay` compile one script each.  The host
  applies them after the document finishes, like `reader` and `dark`.
- **`clean-urls` is the one with a hook.**  `clean-url` is a pure procedure
  (parameter names compared in lower case, a fixed tracking list plus the
  `utm_`/`mtm_`/`pk_` prefixes, order and fragment kept, `#f` when unchanged),
  and a `view.url-changed` handler navigates once with a per-buffer loop guard.
  `force-https` now looks the shared hook up with `hook-registry-ref` when
  another mode defined it, so the two install and run together.
- **Honest limits are in the docstrings.**  `no-script` refuses external
  scripts and says inline scripts still run; `no-webgl` installs its wrapper at
  document end and says a context created earlier stays.

## Underneath

- `core/anansi/modes.scm` installs the seventeen in alphabetical order, and
  `core/tests/veritas/unit/modes.scm` asserts each new mode's compiled rules,
  `clean-url`'s edge cases and the hook's once-only navigation, the toggle
  commands and each `C-c` binding.  The Veritas suite is 933 tests, up from 923.
- `docs/extensions.md` and the manual list every mode with its key, command and
  capabilities; `docs/repository.md` lists the files and `docs/roadmap.md`
  records the release.
- `core/anansi/api.scm` reports `1.1.46`; the version copies agree in
  `Cargo.toml`/`Cargo.lock`, `guix.scm`, `default.nix`, the Debian changelog,
  the Void template, the Flatpak metainfo and the Emacs client.
- The demo film is not re-recorded: the demo configuration does not enable any
  of the new modes, so the published scenes are unchanged.

# v1.1.45 -- the film re-recorded: the history buttons on screen

This is `v1.1.45`.  The demo film and the manual's clips are re-recorded on the
pinned CEF `158.0.7`, and they now show the clickable history buttons `v1.1.44`
added.

## What the film shows

- `resources/demo/config.scm` places both buttons: `(back-button 'strip-start)`
  puts `←` at the head of the tab strip and `(forward-button
  'mode-line-start)` puts `→` at the head of the mode line, so both are in view
  in every scene and on two different rows.
- Two new scenes in `scripts/demo-gif.scm`, `nav-back` and `nav-forward`, in the
  short cut, the long cut, the `history` clip and the `web` clip.  After the live
  Hacker News front page has glided under the wheel, the film clicks the strip's
  `←`: the core runs `back` through the same route a key binding takes and the
  start page returns.  It then clicks the mode line's `→`: `forward` brings
  Hacker News back.  Both are real pointer clicks on the GTK labels the chrome
  drew, not the command sent by name.
- The short film is 21 scenes and 39.1 s (was 19 scenes and 35.9 s); the long
  video is the whole session, 42 scenes and 80.9 s.  `resources/docs/history.gif`
  and `web.gif` now include the two clicks, and every clip in `resources/docs/`
  is re-recorded at 720 pixels wide with its manifest and SHA-256.

## The film script caught up with the config and the window

- `rewrite-theme` rewrites the `anansi-config` clauses the demo file has used
  since `v1.1.42` (`(theme 'dark)`, `(strip-position 'horizontal)`,
  `(context-menu 'traditional)`) rather than the old `(anansi! ...)` lines the
  reload scene had been looking for, so the config-reload scene runs again.
- `find-window` matches the title the core gives the window (`Hacker News —
  anansi` as well as the bare `anansi`) instead of only `^anansi$`.
- A `left-click` helper drives a primary click, and the two button points are
  read from the chrome rows the layout draws, so they do not move with a tab's
  title.

## Recorded with the current engines

Both sessions ran Chromium through the pinned CEF `158.0.7` (Chromium
`158.0.8127.108`) that `v1.1.43` moved to, and the manifests record the engine,
the window rectangle, the live sites, the script and config digests and the
tools (`guile 3.0.11`, `maak 1.6.8`, `ffmpeg 6.1.6`, `xdotool`).

## Underneath

- `docs/manual.md` names the history buttons in the film's chapter and in the
  history and web clip descriptions; `README.md` carries the new film durations
  and the `v1.1.45` tag.
- `resources/anansi-demo.gif`, `resources/anansi-demo.mp4` and the 15 clips in
  `resources/docs/` are regenerated with their manifests and SHA-256.
- `cargo fmt --all` reformats nine Rust spots `cargo fmt --check` refused in the
  history-button and engine-pin changes, and two clippy lints in
  `host/crates/anansi-host/src/browser.rs` (`collapsible-if` and
  `bool-comparison`, both pre-existing) are fixed, so the Rust formatting and
  lint steps are green.
- The native accessibility test's two-row strip fixture now marks the parent tab
  as having a child (`with_collapse(false, true)`), which the tab-tree model
  added in `v1.1.36` requires for the `Expanded` state the test asserts.
- `host/crates/anansi-host/tests/config_cli.rs` checks the starter file's
  `(anansi-config ...)` clauses, the form `v1.1.42` moved the starter to,
  instead of the old `(anansi! ...)` lines.
- `protocol/fixtures/policy.json` is regenerated for the `nav-button` face
  `v1.1.44` added, so the golden bundle and `--dump-policy` agree byte for byte
  again.

# v1.1.44 -- clickable back and forward buttons, placed where you want them

This is `v1.1.44`.  The chrome gains configurable history buttons: two rows,
`back-button` and `forward-button`, place a clickable back and a clickable
forward button independently at the start or end of the tab strip, the mode
line or the echo area, or leave them off (ADR-113).

## Two rows, six places

```scheme
(anansi-config
  (back-button 'strip-start)
  (forward-button 'mode-line-end))
```

Each row is a closed set: `off` (the default), `strip-start`, `strip-end`,
`mode-line-start`, `mode-line-end`, `echo-start` or `echo-end`.  The two are
independent, so back can sit at the strip's start while forward sits at the mode
line's end; a reload moves them at once because the placements ride on
`chrome.layout` as optional fields.  An off placement is omitted from the wire,
so the window-state fixture and a state from before the rows stay byte for byte
the same.

## What the window draws and what a click runs

- The window draws `←` and `→` labels with `Button` accessibility roles and
  `Back`/`Forward` names, styled by the new `nav-button` face
  (`anansi-nav-button`, including its hover tint).  They are reparented between
  the tab strip, the mode line and the echo area by the layout, and the strip's
  `+` button stays last when no history button is placed at `strip-end`.
- A click writes `back` or `forward` on the window's pipe; the host parses it
  and sends the core the same `command` event the keyboard binding sends
  (`back-button`/`forward-button` as the sequence).  The page sees no pointer
  event and the visit tree stays the single history owner; no protocol event was
  added.

## Underneath

- `config/key-specs.scm` gains the two rows, the manual's settings table and a
  configuration section describe them, and `docs/port-contract.md` documents the
  optional layout fields.
- `host/crates/chrome` gains `NavButtonPlacement`, the native buttons and
  placement function, the `back`/`forward` input words and parse tests;
  `host/crates/anansi-host` routes `WindowInput::Back`/`Forward` to the core.
- Tests cover the layout round trip and off-omission (`tests/state.rs`), the
  placement helpers (`native.rs`), the pipe parser (`window.rs`), the host's
  command events (`browser.rs`), the config rows and layout message (Veritas
  config/session/face suites).

# v1.1.43 -- one command upgrades the engines, and the pins are checked on every gate

This is `v1.1.43`.  Maintenance release: the three engine pins now live under
one checker and one upgrader, and the tree moves to the latest CEF and Rust
dependencies.

## One script for the engine pins

The CEF release is named in `cef.scm`, `cef.nix` (with its SHA-256 in Guix
base32 and Nix SRI base64), the `cef`/`cef-dll-sys` crates and the adapter's
`PINNED_VERSION`/`PINNED_CHROMIUM_VERSION`/`MINIMUM_VERSION`; Servo is an exact
workspace pin and `SERVO_VERSION`; WebKit is the `webkit6` binding crate and
`gtk4` (the system WebKitGTK library is probed at run time).  Upgrading one by
hand meant editing four files and converting a 340 MB archive's digest by hand.

- **`scripts/engine-pins.scm`** is now the one place that checks and moves those
  copies (ADR-112).  `maak engines-check` is offline, runs in `maak ci`, and
  refuses any disagreement: it decodes the Guix base32 and Nix SRI digests to
  the same bytes, compares the adapter constants, locks and crate requirements,
  Servo's pin/constant/lock and `webkit6`/`gtk4` against the lock.
- **`maak engines-update`** asks crates.io for the latest `cef`, `servo` and
  `webkit6`, takes the CEF distribution the newest `cef` crate pins from the CEF
  index, downloads and hashes the archive (or uses `ANANSI_CEF_ARCHIVE`),
  rewrites every copy and runs `cargo update` for the rest of the graph.
- `cef.scm`'s description and `cef.nix`'s long description now interpolate the
  version, and the adapter's tests use its constants instead of a literal copy.

## Latest versions

- **CEF 158.0.7** (Chromium `158.0.8127.108`, commit `g8900448`), with the
  `cef` / `cef-dll-sys` crates at `158.1.1+158.0.7`; `cef.scm` and `cef.nix`
  carry the new archive's SHA-1 and SHA-256 in both spellings.
- **Servo** stays on the latest published `libservo` `0.9.0`; **WebKit bindings**
  stay on the latest `webkit6` `0.6.1` and `gtk4` `0.11.5`.
- **`cargo update`** moved 77 packages to their latest Rust 1.92-compatible
  releases, including tokio 1.55.1, serde/serde_json 1.0.230/1.0.158, ureq 3.6.1,
  rustls 0.23.49 and libc 0.2.192.
- **Nix flake lock** refreshed to nixpkgs `0a961f2ba865a8881a7689536f72d7a37a9b0c9b`
  and the **Guix channel pins** in `channels.scm` moved to the current `guix`
  master (`bc8bb4b385c35ce3b4927f0122262eecd796fda6`) and
  `guix-jointhefreeworld` trunk (`8ebfc672387fcbecf1e47bbcc4e5ac9378b1b833`).

## Underneath

- `host/crates/engine-chromium-cef/src/distribution.rs`'s tests read the pin
  constants instead of a literal version, and the host's CLI tests use the same
  constants; `cargo test -p anansi-engine-chromium-cef --lib` passes its 28
  tests.
- `docs/hacking.md` gains an "Upgrade an engine" section, the manual names
  `maak engines-check` and `maak engines-update`, and ADR-112 records the
  decision.

# v1.1.42 -- the configuration reads as clauses, and the Emacs client reaches tabs by id

This is `v1.1.42`.  A configuration ergonomics and Emacs-client release: the
browser's settings file reads as grouped clauses, and the Emacs remote control
gains precise tab and buffer activation, a hardened transport and a session
buffer that mirrors the browser's state and integrates with Emacs.

## The configuration reads as clauses

`anansi-config` groups one `(name value)` clause per setting, and `anansi!` also
accepts a single alist (ADR-110):

```scheme
(anansi-config
  (key-scheme 'cua)
  (tab-unload-idle 900)
  (modes '(dark zoom)))

(anansi!
  '((theme . dark)
    (strip-width . 34)
    (blocklist ads.example.com)))
```

- `anansi-config` expands to the same `anansi!` calls a file would have written,
  so every validation rule, finding, overlay and `#:allow-other-keys` behaviour
  is unchanged.  Every existing file keeps loading, including one that mixes
  both spellings.
- `anansi!`'s one-alist spelling accepts dotted entries or clauses, and a
  list-valued row may write its items directly (`(modes dark zoom)`) or as one
  list (`(modes (dark zoom))`).
- `--dump-default-config` renders one `anansi-config` carrying the key table's
  documentation and defaults, and the demo configuration and the manual's
  examples use the grouped form.
- The configuration language's allow-list now carries the auxiliary syntax a
  macro needs (`...`, `_`, `else`, `=>`), and `anansi-config` uses a custom
  ellipsis so it can be installed in an allow-list module without widening what
  a file can reach.  The sandbox's refusals are unchanged.

## The Emacs client's second slice

The core's registry gains `tab-activate` and `buffer-activate`, the precise
by-id halves of `tab-switch` and `switch-buffer` (ADR-111).  Both are in
`(anansi api)`, reachable from `M-x`, and use the new interactive argument kind
`id` (a non-empty string or a positive whole number); `client.command` reaches
them with the same argument vector it already carried.

The Emacs package in `editors/emacs/` improves on both sides of the socket:

- **The transport treats JSON honestly and stays robust.**  JSON false is read
  through `anansi-client-true-p`, so a pinned tab is not marked pinned and a
  closed prompt is not rendered; pending requests are tracked by id so a hook
  that asks its own question while a reply is being read cannot lose the
  outer answer; a missing socket, a failed send and a `hello-ack` with another
  protocol become `anansi-client-error` sentences; the client reports the
  current release, carries package metadata and exposes accessors for tabs,
  buffers, windows, the server name and version and the command names.
- **The session buffer mirrors the chrome and is actionable.**  Its header line
  carries the browser's mode line spans, echo and open prompt; tab and buffer
  rows activate on `RET` or `mouse-1`.
- **Switching and completion know the snapshot.**  `anansi-switch-tab` and
  `anansi-switch-buffer` complete over the tab tree and the buffers and run
  `tab-activate`/`buffer-activate`; `anansi-run-command` annotates the live
  registry with keys and summaries and passes number arguments as numbers;
  `anansi-describe-command` shows a command's signature, keys, docstring and
  interactive kinds; `anansi-browse-url` makes the client a `browse-url` backend;
  search opens a buffer row with `buffer-activate` and any other row with
  `open-url`.
- **Errors are sentences.**  Interactive refusals become messages with the
  core's kind and sentence; programmatic callers still receive the named
  condition.

## Underneath

- `core/tests/veritas/unit/command.scm` and `session.scm` prove the `id` kind
  and the two commands, including decimal-text and numeric ids, tab activation
  across the workspace and refusal of unknown ids.
- `editors/emacs/test/anansi-client-test.el` grows to 22 ERT tests: JSON booleans,
  nested requests, protocol refusal, missing sockets, stale-projection clearing,
  the new getters, the propertized session buffer and its header line, command
  description, number arguments, `browse-url` and search-row actions.
- `docs/api.md` is regenerated, ADR-110 and ADR-111 record the decisions, the
  manual's configuration and editor-client sections describe the new forms and
  commands, and `scripts/release.scm` now checks the Emacs client's version
  beside its other copies.

# v1.1.41 -- the comparison against Nyxt 5, and 1.x said out loud

This is `v1.1.41`.  A documentation release: no browser change.

## The comparison chapter, rewritten against Nyxt 5

`docs/comparison.md` was written against Nyxt 3.  Nyxt is on 5.4.0, and 5.x is a
different browser from the one the chapter described.

- **The renderer.**  Nyxt 5.0.0 added a CEF renderer and made it the default;
  the Electron renderer was removed and WebKitGTK remains selectable by setting
  `NYXT_RENDERER` to `gtk`.  Nyxt 5 also loads unpacked Chromium extensions,
  Manifest V2 and V3.  anansi requires Chromium the same way, and answers for a
  second engine with a capability matrix rather than a build option.
- **What Nyxt 5 added that anansi has no equivalent of**: side panels (buffers,
  history, bookmarks, minimap, outline, annotations, hotkeys), a terminal drawn
  with libghostty, annotations, nosave buffers, an MCP server (5.3.0), ten
  themes, an authenticator, macOS (signed app bundle), Windows in development.
- **What Nyxt 5 removed**: `force-https-mode`, `proxy-mode`, `no-webgl-mode`,
  `no-script-mode` and `certificate-exception-mode`.  anansi has all five, and a
  proxy context per view.
- **Auto-rules are a Nyxt 3 feature.**  Nyxt 3.12.0 shipped `auto-rules.lisp` --
  rules with a URL test and the modes to include or exclude; Nyxt 4.0 and 5 have
  no such file and no such name.  anansi's `auto-rules` row (ADR-109) takes the
  idea from a release Nyxt no longer has, and ADR-109's context now says so.
- **Licence.**  Nyxt's source is BSD-3-Clause (Atlas Engineer LLC); the chapter
  said GPL-3.0.

The chapter is also plainer.  Each claim about Nyxt 5 is attributed to its
release notes for 5.0.0 to 5.4.0 or to the repository at 5.4.0, the claims about
anansi are the tree's own, and the hedging asides ("a comparison is not a
scoreboard") and the bold lead-ins are gone.  The rest of the field -- qutebrowser,
Vimium and Tridactyl, luakit, vimb and surf, EWW, the mainstream engines,
Ladybird -- is one short section each.

## anansi is 1.x, and the version says only what it says

The README opened its status with "**Experimental**" and listed **1.0** under
"What is not here yet", the design chapter called its engine portfolio "fixed for
1.0" and its roadmap said the Linux 1.0 blockers stood between the tree and
1.0.0.  The tree has been on 1.x since `v1.1.0`.

- The README now says what is true: semver from 1.0, `v1.1.40` was the last tag
  (this one is next), Linux is the tier that ships.  The version is not a promise
  that nothing changes -- macOS and Windows have no port, Servo is an experiment,
  the Emacs Lisp client is a first slice.
- `docs/design.md`'s "what 1.0 had to show" notes that the 1.x line starts at
  `v1.1.0` (no `v1.0.0` tag was cut) and that M8's remaining packaging landed in
  the 1.1.x tags: the pinned CEF runtime in `v1.1.13`, the Debian and Void
  recipes, the Flatpak in `v1.1.38`.
- `docs/roadmap.md`'s active plan no longer puts 1.0.0 ahead of the tree: what is
  left of the Linux line is the loose ends in M6/M7/M8, and the ports come after.

# v1.1.40 -- a mode for the site you are on

This is `v1.1.40`.  A mode whose answer is the site -- reader on the articles of
one publication, dark on the sites that never shipped a theme, zoom on that one
intranet -- is now a configuration row rather than a key pressed on every page:
`auto-rules` (ADR-109).

## The row

- A rule is one line, `"PATTERN mode ..."`.  A pattern with no path is a **host**
  and covers that host and every subdomain of it; a pattern with a scheme is a
  **URL prefix** and covers every page under it.

  ```scheme
  (anansi! 'auto-rules '("example.com reader"
                         "https://example.com/docs dark zoom"))
  ```

- A pattern that is neither, a row that names no mode and a token that cannot be
  a mode name are refused with a sentence that says what a good row looks like.
  A bad row is a finding in `*Messages*` and stops neither the other rows nor
  the start-up.
- The row is read at start-up and on every `M-x reload-config`, like `modes`.

## What a rule does to a page

- When a page commits, the modes the matching rules name are enabled on its
  buffer, and the modes a rule turned on for a page that no longer matches are
  turned off again.  A rule is the person's own instruction, so the modes it
  enables are granted their capabilities rather than asked about.
- A mode you turned on by hand is never taken away -- even one a rule also
  names.  Only the names a rule enabled are recorded on the buffer
  (`auto-rule-modes`), and only those are ever disabled.
- A rule naming a mode this core does not have enables nothing and is named in
  `*Messages*`.

## The commands

- `auto-rule-add` reads a rule as it is typed, previews what it would do, and
  puts it in this session -- re-arming every buffer at once.  A mode name this
  session lacks and a pattern the configuration's row already rules are refused
  by name.
- `auto-rule-delete` lists the rules in force with their modes and their source,
  removes one this session added, and refuses a rule the configuration gave with
  the file named.
- `list-auto-rules` opens `*Auto-rules*`: every rule, its modes, where it came
  from, and whether it matches the page in focus.

## Underneath

- `(anansi auto-rule)` is the module: it reads a row, validates a pattern and a
  mode name, matches a rule against a URL and answers the mode names a list of
  rules asks for at one address.  It knows no session and no registry and stays
  internal, as `(anansi hint)` does.
- The session gained the two rule lists, the buffer variable and one call in the
  load path; six names join `(anansi api)` (`auto-rule-add`, `auto-rule-delete`,
  `list-auto-rules`, `session-auto-rules`, `apply-auto-rules!`,
  `apply-configured-auto-rules!`) and `docs/api.md` is regenerated.
- `(veritas unit auto-rule)` is the proof: 24 tests, 69 assertions, no display
  and no host.
- The manual has a section on auto-rules and a row in the settings table, the
  extensions chapter and the comparison chapter (against Nyxt, which is where
  the idea comes from) say what the row is, and ADR-109 records the decision.

# v1.1.39 -- building anansi without maak

This is `v1.1.39`.  Building the browser no longer looks like it needs `maak`:
the README and the manual lead with the routes that need only `flatpak-builder`
and a clone — or `cargo` and `scripts/install.scm` — and name `maak` for what it
is, the tree's task runner that also smokes the build and writes the bundle
(ADR-108's update).

## The Flatpak route without `maak`

- The manifest never needed a task runner, and the docs now say so: the SDK once
  per machine, then

  ```shell
  flatpak-builder --user --install --force-clean --default-branch=stable \
    reports/flatpak-build packaging/flatpak/org.jointhefreeworld.anansi.yml
  flatpak run org.jointhefreeworld.anansi
  ```

- Where `flatpak-builder` is not installed, Flathub's `org.flatpak.Builder` app
  is the same program in a sandbox: `flatpak run --filesystem=host
  org.flatpak.Builder --user --install --force-clean --default-branch=stable
  --disable-rofiles-fuse` with the same manifest.  `--disable-rofiles-fuse` is
  what a sandboxed builder needs, and the command runs from the clone's
  directory, because a sandbox cannot see `/tmp` — both are in the manual now,
  and that path was walked from a clean clone with no `maak` involved.

- `maak flatpak-package` keeps its job (build, smoke the app tree, write
  `anansi-<version>.flatpak`) and is documented as the convenience rather than
  the way in.

## A checkout without `maak`

- The local install is two commands, and they are what the Flatpak's `anansi`
  module runs:

  ```shell
  cargo build --release --locked --features anansi-host/webkit-runtime
  guile scripts/install.scm --prefix "$HOME/.local" --build-dir target/release \
    --guile "$(command -v guile)"
  ```

- The manual's toolchain section now names the build-time prerequisite that was
  implied rather than stated: Guile 3's development files on `pkg-config`'s
  path, because the host links `libguile` through `host/crates/guile-safe`.  The
  README's requirements table says the same.

# v1.1.38 -- a Flatpak: one manifest, one task, one bundle

This is `v1.1.38`.  anansi now has a Flatpak.  `packaging/flatpak/` holds a
manifest that builds the browser into the GNOME 51 runtime with the WebKitGTK
6.0 engine compiled in, `maak flatpak-package` builds it, smokes it and writes a
bundle, and the manual and README say how to install and run it (ADR-108).

## The recipe

- `packaging/flatpak/org.jointhefreeworld.anansi.yml` -- the app id is
  `org.jointhefreeworld.anansi`, the runtime is `org.gnome.Platform//51` with the
  `org.freedesktop.Sdk.Extension.rust-stable` SDK extension for the Rust
  toolchain.  Three modules come before the workspace because the runtime
  carries none of them: `bdw-gc` 8.2.12, `guile` 3.0.11 and `guile-json` 4.8.0,
  each from its upstream tarball with that tarball's sha256.

- The `anansi` module builds this checkout with
  `cargo build --release --locked --features anansi-host/webkit-runtime` and
  installs it through `scripts/install.scm --prefix=/app --no-cef`, so the
  Flatpak carries the layout Guix, Nix, Debian, Void and `maak install` write:
  the three binaries and their wrappers, the core and its compiled cache, the
  configuration vocabulary, the siblings record, the desktop entry, the icon,
  the AppStream metadata and the documents.  That module is the one place the
  recipe asks for the network (`build-args: --share=network`), because
  flatpak-builder's build sandbox has none and cargo fetches the crates.

- The sandbox grants the network, a display socket, audio, the GPU and the
  download directory, and nothing else: no home directory, no host programs, no
  session bus name.  Configuration, history, bookmarks and sessions live in the
  sandbox's own `~/.var/app/org.jointhefreeworld.anansi`, which the user edits
  from outside -- the core reloads from source as it always does.

## The metadata, the task and the version copy

- `packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml` is the AppStream
  metadata under the app id: the `<releases>` entry AppStream validation asks
  for, the developer element, and the site's own screenshots.  A small
  `anansi-appdata` module renames the desktop entry, the icon and the metadata to
  the app id and rewrites the entry's `Icon=` key, so `resources/anansi.desktop`
  stays the one desktop entry.

- `maak flatpak-package` builds the manifest with `flatpak-builder` -- or with
  Flathub's `org.flatpak.Builder` app when the program is not on `PATH` -- checks
  the app tree's layout, asks the built `anansi` its `--version`, the host's
  `--version`, `--doctor` and `--engines` (WebKitGTK available) through
  `flatpak build --runtime` (the app at `/app`, the runtime it declares, no
  network and no home directory), and writes
  `reports/packaging/flatpak/anansi-<version>.flatpak`.  A machine with no
  `flatpak`, or with neither builder, gets a named skip, and the packaging CI
  job runs the task beside the Guix, Nix, Debian and Void ones.

- `maak release-check` reads the Flatpak metadata's newest release as one more
  version copy, beside Cargo.toml, the core, `guix.scm`, `default.nix`, the
  Debian changelog, the Void template and `docs/release-notes.md`.

## What the Flatpak deliberately does not carry

- **No Chromium.**  The engine is the runtime's WebKitGTK 6.0, so
  `anansi --engines` inside the Flatpak answers WebKitGTK available and names
  Chromium's reason; the pinned CEF distribution is a package of its own
  (ADR-088), not something a Flatpak bundles.
- **No Flathub submission, and no `generated-sources.json`.**  The manifest
  builds this checkout and fetches the crates from crates.io at build time; a
  Flathub submission would add the vendored sources and swap the one `dir`
  source for the tagged release archive (ADR-108).
- **No host programs inside the sandbox.**  A password backend that runs
  `keepassxc-cli` or `op` on the host needs `flatpak-spawn --host` and the
  sandbox granted `--talk-name=org.freedesktop.Flatpak`; the manual says so.

# v1.1.37 -- the strip a tab outside a group sends, and a film at 140%

This is `v1.1.37`, a patch release.  A tab outside a group published its
`tab.strip` row with `group-id` as `false` instead of the wire's `null`, a
message the host refused -- and it disconnected the core on the first strip a
page's title touched.  The row now sends `null`, and a core regression test
asserts the encoding.  The demo film is re-recorded with the chrome at 140% and
the frosted glass on.

## The absent group id on the wire

- `strip-row-message` wrote `group-id` as `#f`, which the IPC encoder writes as
  the JSON boolean `false`; the schema's `group-id` is an integer or `null`, so
  the host's decoder refused the whole `tab.strip` as "invalid type: boolean
  `false`, expected u64" and closed the connection.  A row outside a group now
  carries the symbol `null` -- the wire's `null`, the shape `tree.append`'s
  absent parent already uses -- and a group row or a row inside a group carries
  the group's integer id (M1-09, M2-08).
- The Veritas suite asserts both sides of the encoding: the serialized JSON of
  a row outside a group reads `"group-id":null` and comes back from a JSON
  reader as `null`, and a row inside a group names the group's id as an integer.
  The test fails against the old `#f` encoding.

## The film, re-recorded

- `resources/anansi-demo.gif` and `resources/anansi-demo.mp4` are re-recorded
  with `resources/demo/config.scm`'s `ui-scale 140` and `frosted-glass #t`,
  after the tab tree, the clickable `+` button and the UI scale landed; the
  fifteen clips under `resources/docs/` are re-recorded from the same config.
  The manifests and SHA-256 files beside each output carry the new commit and
  config hashes.

# v1.1.36 -- the tab tree: groups, collapse, tab-switch, drag re-parenting and subtree reopen

This is `v1.1.36`.  Tabs and groups now form one tree in the core, the strip
draws and manipulates it, and the tree survives session restore (ADR-107).  It
also ships the 1Password password backend, broader adblock matchers and allow
rules, and user mode files with reload applying the `modes` row.

## Groups, names and collapse

- `tab-group` (`C-x t g`) wraps the active tab in a named, coloured group from
  the fixed palette; `tab-group-rename` (`C-x t R`) renames the nearest group
  and `tab-rename` (`C-x t r`) gives a tab a custom name.  Groups own no frame
  or view, so none of these reloads a page; pinned root tabs stay outside
  groups.
- `tab-toggle-collapse` (`C-x t TAB`) or a click on the collapse triangle hides
  a tab's or group's descendants from the strip, `tab-next` and
  `tab-previous`.  `tab-switch` (`C-x t RET`) still lists every tab with its
  group path and reveals collapsed ancestors when chosen.
- The new `tab-close-subtree-confirm` setting (`#f` by default) asks before a
  close that has descendants.

## Subtree close, reopen and drag re-parenting

- `tab-close` and a close click close a node and its whole subtree.  The
  twenty-deep reopen stack now keeps the branch's nodes, groups, names, colours,
  pins, collapse state and active tab; opening a branch with no children left
  prunes its empty ancestor groups, and a close that empties an ancestor group
  includes it in the snapshot so reopen restores it.  `tab-reopen` (`C-x t u`)
  rebuilds fresh nodes and creates views and loads only for the active tab;
  other tabs resume on activation.  A remembered next sibling is kept only when
  it is still a child of the restored parent.
- `tab-reparent` (`C-x t M`) is the keyboard equal of dragging a strip row onto
  another row or group.
- The GTK strip draws group headers, group colour classes, collapse markers and
  accessibility facts; it handles collapse clicks and drags with `before`,
  `after` and `into` placements.  `tab.strip` rows carry optional kind,
  collapse, colour and group fields, and `tab.click` gains `collapse` and
  `move` with `target` and `placement`; the host validates both against the
  strip it drew.
- The session datum is version 2 with groups, names and collapse; version 1
  datums still restore with defaults.  `(anansi api)` gains the tree readers
  and the six tree commands, and `docs/api.md` and
  `protocol/fixtures/policy.json` are regenerated.

## Also in this release

- **1Password backend.**  `onepassword-vault` selects the new `onepassword`
  password backend (ADR-105): `op` handles sign-in itself, reads use the CLI,
  and save and edit send the item JSON on standard input so a secret never
  appears in an argument list.
- **Adblock matchers and allow rules.**  Issue
  [#57](https://github.com/jjba23/anansi/issues/57) extends the adblock compiler
  and policy contract (ADR-103, ADR-068) with site-scoped element hiding,
  literal path prefixes, page-domain, party and resource-type matchers, and
  `allow` rules that carve holes in matching blocks regardless of order.  The
  bundle moves to version 3 and the engine-control wire to version 2; Chromium
  applies the new matchers and actions, and WebKit applies `block` and `allow`
  and refuses the unsupported combinations by name.
- **User modes and config reload.**  User mode files load from
  `<config dir>/modes/*.scm` in filename order, each once per session, and a
  failed file rolls back its definitions for the next reload (ADR-106).
  `M-x reload-config` scans for new files and applies the `modes` row to every
  open buffer: added modes are enabled, configured modes dropped from the row
  are disabled, and manually enabled modes stay on.

# v1.1.35 -- a friendlier start page, a clickable new-tab button, and the extensions story

This is `v1.1.35`.  Anansi's first surface is friendlier and easier with a
mouse: the tab strip has a clickable `+` button, CUA has a `C-t` new-tab chord,
and the start page's heading, message, quick links and keyboard list come from
configuration.  The modes that already power ad blocking and the rest are
documented as the extension system in a new chapter (ADR-104).

## A customizable start page

- Four config rows shape the page: `start-page-heading` (default `anansi`;
  empty falls back to it), `start-page-message` (default the one-line
  description; empty hides the lede), `start-page-links` (default `()`; entries
  are `"Label = URL"` and only `http`/`https` links are kept) and
  `start-page-show-keys` (default `#t`).
- `(anansi pages)`'s `start-page` and `start-page-url` accept `#:heading`,
  `#:message`, `#:links` and `#:show-keys?`.  Quick links render as clickable
  cards, the page includes a mouse hint beside the key list, and the list names
  `M-x new-tab` and the key that closes the active tab.
- A `reload-config` or a config edit reaches the start page on the next new tab,
  `C-x 4 n` or return to `anansi:start`; the core reads the current rows each
  time it builds or addresses the page.

## One new-tab path, mouse or keyboard

- `new-tab` is a zero-argument core command that opens a fresh tab on the
  configured start page; the buffer stays a start buffer (`anansi:start`), so
  history and crash recovery treat it like any start page.
- CUA binds `C-t` to `new-tab`.  Emacs keeps `C-x t 2` (`tab-new`, which asks
  for a URL on the `M-x` line) and Vi is unchanged.
- The GTK tab strip ends with a `+` label styled by the new `tab-new` face
  (`anansi-tab-new`), a `Button` named `New tab` with a tooltip and pointer
  click.  It sends a `new-tab` line to the host, which sends the existing
  `command` event with `sequence` `new-tab-button`; no protocol schema change
  was needed.  `protocol/fixtures/policy.json` is regenerated for the new face,
  and the `full-dark-tabs.png` and `full-light-tabs.png` goldens are re-recorded
  with the `+` button at the end of the strip.

## The Lisp extension story

- [the extensions chapter](extensions.md) explains that a mode is the extension
  unit: a Guile file in the core that declares keys, commands, hooks and the
  engine-neutral policy rules the host applies.  No JavaScript extension API,
  manifest or store exists, and none is pretended.
- It covers the eight shipped modes, why the design keeps Lisp out of the frame
  loop, what capabilities mean (consent, not a sandbox), adblock as a worked
  example, a complete example mode with its installer, and how to load one
  today -- add it to the shipped modes list or pass a custom installer to
  `make-session`.  The limits are stated plainly: a drop-in extension directory
  and runtime loading of new source files are not built yet.
- The README, manual and website chapter list link to the new chapter.

## What is still not here

The start page is still the core's built-in SXML page with its own stylesheet,
not arbitrary HTML.  Loading a brand-new mode file at runtime still needs the
program to install it at start-up.  The demo film and the manual's start-page
GIF are not re-recorded: they show the previous start page, without the mouse
hint and the `M-x new-tab` row.

# v1.1.34 -- ad blocking from standard filter lists, compiled by the core

This is `v1.1.34`.  Anansi now blocks ads and hides their elements from the
community's standard filter lists.  The core compiles the list text into the
engine-neutral policy bundle the host already enforces, so every engine gets
the same blocking without an extension API or a per-engine parser (ADR-103).

## The adblock mode

- A new shipped mode `adblock` reads the filter-list files in the
  `adblock-lists` row and the allowed host patterns in `adblock-allow`.
  `adblock-toggle` on `C-c A` turns it on or off for the focused buffer and
  `adblock-prompt` on `C-c L` opens its report.  The mode declares `network`
  and `filesystem` capabilities and is prompted for them like any mode.
- The compiler in `core/anansi/adblock.scm` reads Adblock Plus/EasyList text
  (`||host^`, `@@||host^`, generic `##selector`, comments), hosts-file lines and
  bare hostnames.  Effective block hosts become existing `block` intercept
  rules; generic selectors become one CSS content rule.  A bundle with no
  selectors adds no empty sheet.
- Exceptions win at compile time: every `@@||host^` and `adblock-allow` pattern
  drops each block host whose pattern overlaps it (equal, parent or subdomain),
  and a subdomain of an already blocked parent collapses into the parent.

## An honest subset, with a report

- The request contract matches by host and the content contract applies a
  sheet page-wide, so the compiler does not widen rules it cannot apply
  faithfully.  Site-only element hiding, `$` options, URL paths, other network
  patterns, extended cosmetic filters and scriptlets are counted in
  `adblock-skipped` by reason, and `adblock-prompt` lists every nonzero count.
- A filter list that cannot be read compiles to no rules and is named in the
  prompt.  The per-buffer cache keys the compilation on each list file's
  modification time and size and on `adblock-allow`, so an unchanged list costs
  a `stat` and a changed file or row recompiles on the next policy compile.
- `(anansi api)` gains the compiler vocabulary: `adblock-compile`,
  `adblock-compilation?`, `adblock-block-hosts`, `adblock-allow-hosts`,
  `adblock-hide-selectors`, `adblock-skipped`, `adblock-intercept-rules` and
  `adblock-content-rules`, re-exported through `(anansi api)` per ADR-100.

## What is still not here

Rules that need path, option or site-scoped matching, scriptlets and an allow
action in the bundle are left out and reported, not guessed.  The engine-neutral
policy bundle grows those matchers in later work, and the list format and mode
stay the same when it does.  The demo film is not re-recorded: the demo config
does not enable `adblock`, so the film's default chrome and pages are unchanged.

# v1.1.33 -- a UI scale, reports in their own buffers, and a film at 125%

This is `v1.1.33`.  The chrome can now be scaled with one setting (`ui-scale`,
50 through 300 percent, and `M-x set-ui-scale`); the core's reports --
`describe-face`, `list-faces`, `describe-bindings`, `describe-key`,
`describe-mode` and `describe-policy` -- open in buffers of their own instead of
leaving rows in the echo area; a `*History*` buffer joins them; and the demo
film is re-recorded with the chrome at 125% after the film's typist was fixed.

## The chrome's UI scale

- `ui-scale` is a new config row: a whole percentage from 50 through 300,
  default 100.  `M-x set-ui-scale 125` sets it and republishes the faces at
  once (ADR-071's update).
- `apply-appearance!` takes `#:scale`: it multiplies every `<number>px` length a
  face names -- font sizes, padding, borders, radii and shadows -- so the tab
  strip, the mode line, the prompt and the which-key panel grow or shrink
  together.  The blur stays the `blur` row's radius, a transition's timings
  stay times, and a scale of 100 leaves the sheet byte for byte what it was.
- The page keeps its own size: `zoom` is the page's, `ui-scale` is the chrome's.

## Reports are buffers, not echo rows

- `describe-face` opens `*Face*` (`anansi:face`), `list-faces` `*Faces*`
  (`anansi:faces`), `describe-bindings` `*Bindings*` (`anansi:bindings`),
  `describe-key` `*Key*` (`anansi:key`), `describe-mode` `*Mode*`
  (`anansi:mode`) and `describe-policy` `*Policy*` (`anansi:policy`), each a
  rows page in a buffer of its own through `show-internal-page` (ADR-051's
  update).
- `describe-key` no longer opens a second result prompt: Return opens `*Key*`
  and the prompt closes.  The text-producing functions (`describe-face-text`,
  `list-faces-text`, `session-bindings-text`, `describe-modes`, `policy-report`)
  are unchanged, and the commands still return the rows or text a windowless
  caller read before; the window shows the buffer.

## The *History* buffer

- `history-list` opens `*History*` (`anansi:history`): one row per visit, newest
  first, with the title the engine reported (or the address), the address and
  the visit count when it is more than one.  `history-list-rows` is the public
  reader the page is built from.

## The film, re-recorded at 125% and a typist fix

- `scripts/demo-gif.scm`'s `type-text` now waits 100 ms before typing, so the
  first characters of a line are not delivered while the chord that opened the
  prompt (Alt+x) is still releasing; before this, `tab-new https://...` arrived
  as `b-new https://...` after `reader-toggle` and the palette settled at zero
  rows.
- `resources/demo/config.scm` sets `ui-scale 125`, and `maak reshot`
  re-recorded `resources/anansi-demo.gif`, `resources/anansi-demo.mp4` and the
  fifteen clips under `resources/docs/` with the larger chrome; each manifest
  and SHA-256 is refreshed.

## What is still not here

The `.deb` and `.xbps` builds remain machine-dependent and print their named
skips when their tools are absent.  The Chromium conformance job still waits on
its runner image (#28, #2), and the macOS and Windows ports remain open (M10,
M11).

# v1.1.32 -- a chrome that moves, carries depth, and freezes the glass in colour

This is `v1.1.32`, a polish release for the window's chrome.  Hover, selection
and the active tab ease instead of snapping, the frosted glass keeps its colour
and the floating surfaces carry a radius and a shadow, the prompt floats as an
inset card, the horizontal tab strip stops stretching every tab to an equal
share of the window, and the hint-label face emits a font shorthand GTK
actually parses.

## Motion: a face can now say its own transition

- The face vocabulary gains `:transition`, a CSS `transition` shorthand
  rendered as `transition: ...;` in the face's own rule, for example
  `(defface registry 'row "..." #:class "row" #:light '((:transition .
  "background-color 120ms ease")) #:dark '())`.
- The default `tab`, `tab-close` and `prompt-row` faces use it, so a hover, the
  prompt's selected row and the active tab ease between their states; a mode
  restates the timing with `defface` like any other attribute.

## Frosted glass: colour, depth and a floating prompt

- `:backdrop-blur` renders `backdrop-filter: blur(<length>) saturate(1.4)`, so
  the glass keeps the colour of what is behind it instead of greying out; the
  `blur` and `chrome-opacity` rows and the presets are unchanged.
- `prompt` and `context-menu` carry a 10px radius and a shadow, `which-key` an
  8px radius and a shadow, and `tab-active` a small shadow; all are face
  attributes, so a mode can restyle them and the glass transformation leaves
  them in place.
- The ordinary bottom prompt is inset 12 points from the page area's edges
  (`PROMPT_INSET` in `host/crates/chrome/src/native.rs`), so it floats as a card
  with the face's radius and shadow showing; a context menu keeps its
  pointer-anchored margins and clamping.

## Layout and pointers

- A horizontal tab strip's tabs keep their natural width beside their close
  marks while the strip itself still spans the window; a vertical strip's rows
  still fill their column.  `tab_rows_fill` is the one predicate that decides
  it.
- Clickable chrome rows -- tabs, their close marks and prompt rows -- show a
  pointer cursor.

## The hint-label face parses again

- The default `hint-label` face's `:font` is `"bold 12px monospace"`.  GTK
  4.22's CSS parser rejects `bold 12px/1.2 monospace` with `Expected a string`
  and drops the whole `.anansi-hint-label` rule, which printed a parser warning
  on every window the golden test opened; the labels' colours, padding, radius
  and shadow now actually reach the chrome stylesheet.  A page's own CSS still
  accepts the line-height form, so `(anansi hint)`'s fallback chip is unchanged.

## Regenerated fixtures and goldens

- `protocol/fixtures/policy.json` is regenerated from the default session
  (`scripts/policy-bundle.scm`), and the chrome golden images under
  `host/crates/chrome/tests/golden/` are re-recorded for the inset prompt, the
  natural-width tabs, the rounded which-key panel and the active tab's shadow.
  The palette crop now covers the whole prompt card (y 520, 280 high) and
  `docs/api.md` is regenerated.

## What is still not here

The demo film has not been re-recorded.  `maak reshot` was attempted on the
machine that cut this release and stops at the SRFI tab: after `reader-toggle`,
typing `tab-new https://srfi.schemers.org/` leaves the palette at zero rows for
the rest of the line; the same run fails at the same scene on the untouched
v1.1.31 tree, so it is the film's typist on this machine and not the chrome
(the film's own comment already describes a key the display dropped).  The
film also still has no scene for hints, the heading outline or `tab-reopen`.
The `.deb` and `.xbps` builds remain machine-dependent,
the Chromium conformance job still waits on its runner image (#28, #2), and the
macOS and Windows ports remain open (M10, M11).

# v1.1.31 -- a responsive website, the WebKit sandbox fixed, and Chromium links every library

This is `v1.1.31`.  The website is responsive on phones and wide screens and is
published at <https://jointhefreeworld.org/anansi/>; the README and the
repository homepage link to it.  `maak webkit` no longer crashes in a Guix
shell (#53), and `maak build-chromium` links against every library `libcef.so`
names (#52).

## The website is responsive and published

- `website/site/page.scm` gives every page a responsive header -- brand and
  theme toggle on top, links underneath on a phone; brand left, links centred,
  toggle right on a wide screen -- a max-width footer, a fixed-width sticky
  documentation sidebar on wide screens, a native `<details>` documentation
  menu on narrow screens, and a collapsible `On this page` table of contents on
  phones.  The desktop table of contents links point at their sections again.
- `website/site/landing.scm` restores the card surface and equal-height grids,
  makes the hero subheading responsive, and reads the workspace version from
  `Cargo.toml` instead of falling back to "the current tree".
  `website/site/markdown.scm` makes documentation headings smaller on phones.
- `website/site.css` carries the header, documentation navigation, table of
  contents and prose-wrapping rules; `website/prune.scm` appends it to the
  pruned `olive.min.css` and reports its size.  `maak site` renders 78 pages and
  the 16,403-byte stylesheet (3,346 bytes from `site.css`), with no horizontal
  overflow at 375 px, 768 px, 1024 px or 1280 px.
- `README.md` carries an explicit website line near the top, and the GitHub
  repository homepage is <https://jointhefreeworld.org/anansi/>.  GitHub Pages
  stays disabled: `.github/workflows/site.yml` builds with `maak site` and
  deploys through Byggsteg to `/srv/http/jointhefreeworld.org/anansi` with
  `maak site-deploy`.

## WebKit starts in a Guix shell (#53)

- Guix's WebKitGTK patch bind-mounts every directory named by `GUIX_LOCPATH`,
  `LOCPATH` and `LIBVA_DRIVERS_PATH` into its bubblewrap sandbox.  A Guix shell
  sets `GUIX_LOCPATH` to `<profile>/lib/locale`, which is a symlink, and bwrap
  refuses to mount on a symlink destination, so WebKit failed to launch its
  web process and dbus-proxy.
- `maak.scm` now canonicalizes each entry of those three variables once per
  command, drops missing entries and duplicates, and passes the result to
  `maak webkit`, `maak webkit-probe`, `maak conformance-webkit`, `maak
  bench-webkit`, `maak bench-webkit-native` and `ANANSI_ENGINE=webkit maak
  browse`/`window`.  The WebKit sandbox stays enabled (ADR-064).

## Chromium links against every library libcef.so names (#52)

- `libcef.so` names NSS, NSPR, CUPS, udev, ATK, AT-SPI, D-Bus and ALSA among
  its `DT_NEEDED` entries.  GNU ld does not use `LIBRARY_PATH` or `-L` to find
  a shared library's own dependencies; it needs `-rpath-link`.  `maak
  build-chromium` and every CEF task now pass one
  `-Wl,-rpath-link,<directories>` link argument through `RUSTFLAGS`, ask
  `pkg-config` for each module separately so one missing `.pc` file does not
  hide the others, and keep the directories in `LIBRARY_PATH` and
  `LD_LIBRARY_PATH`.
- `manifest.scm` adds `at-spi2-core`, `dbus` and `alsa-lib` beside `nspr`,
  `nss`, `cups-minimal` and `eudev`; the Nix development shell in `flake.nix`
  adds the same three.  The README's build notes name the same libraries and
  explain the `-Wl,-rpath-link` step.  The v1.1.30 `LIBRARY_PATH` change was
  not enough for GNU ld to resolve libcef's dependencies; this release does.

## What is still not here

The `.deb` and `.xbps` builds and the autopkgtest/Void smokes remain
machine-dependent and print their named skips when their tools are absent.
The demo film still has no scene for hints, the heading outline or
`tab-reopen`; `maak reshot` needs a private Xvfb and a real engine.  The
Chromium conformance job still waits on its runner image (#28, #2), and the
macOS and Windows ports remain open (M10, M11).

# v1.1.30 -- the website ships, hints wear a face, and Chromium links again

This is `v1.1.30`.  The tree now renders and publishes its own website, element
hints take their look from a face and accept per-mode selectors, the Debian and
Void recipes have named tasks in the gate, and `maak build-chromium` finds the
libraries `libcef.so` links in a Guix or Nix shell.

## The website renders and is published

- `website/site.scm` removes the previous `website/dist` with a recursive
  `delete-tree` instead of the unbound `delete-file-recursively`, so a rebuild
  starts from an empty directory.  `website/prune.scm` scans the classes the
  pages use in one pass instead of rescanning the framework's sheet for every
  token; `maak site` renders the 78 pages and the pruned `olive.min.css` (about
  13 KB) in about 47 seconds on the machine this release was cut on.
- `.github/workflows/site.yml` builds the site on every push to `trunk`, every
  pull request and `workflow_dispatch`.  It runs on `ubuntu-24.04`, checks out
  anansi, `hygguile` and `olive-css`, fetches the pinned `guile-uuid` commit
  from Codeberg, installs Guile 3 and `guile-gcrypt`, runs the render and the
  prune, and uploads `website/dist` as the Pages artifact.  A pull request
  builds without deploying; a push to `trunk` deploys through the `deploy` job
  with `pages: write` and `id-token: write`.
- GitHub Pages is enabled with `build_type: workflow`, and the site is
  published at <https://jjba23.github.io/anansi/>.  ADR-101 is amended with the
  publishing decision, `docs/repository.md` names the workflow, and the README
  links the site.  `maak site` stays out of `maak ci` for the reason ADR-101
  gave: a checkout without the two sister projects still builds and tests the
  browser.
- `docs/migration.md` is restored and linked from the documentation table;
  the README typo about the Emacs client is repaired.

## Element hints: a face, frames and selectors (#50, ADR-094)

- `hint-label` is the default face for hint labels, with class
  `anansi-hint-label` and a compact `bold 12px/1.2 monospace` font through the
  new `:font` attribute.  `face-css` returns a face's resting rule for a theme,
  and the session renders the rule into every document it reads, so a mode that
  redefines `hint-label` with `defface` restyles the next collection's labels.
- Repeated collections clear the previous labels and stylesheet, and opening
  `hint` while its own prompt is open closes that prompt first, so labels do
  not stack.  Links and controls inside a same-origin `iframe` are labelled
  with the rest of the page; a cross-origin frame is named in the echo area.
  Following a label whose element was removed or replaced is refused as
  `stale` rather than clicking a stranger.
- `make-mode` and `define-mode` accept `#:hints`, include and exclude selectors
  for `hint` and `hint-new-tab`; `mode-hints` and `mode-hint-rules` are public,
  and an empty selector or unknown action is refused when the mode is defined.
  The test suite adds frame, selector, face and repeated-prompt checks.

## Distribution packaging tasks (#44, ADR-102)

- `maak debian-package` stages the tree, builds the `.deb` with
  `dpkg-buildpackage -us -uc -b`, checks its version and layout and smokes the
  extracted launcher, host, `--doctor` and `--engines`.  `maak void-package`
  builds the template through the xbps-src checkout named by `ANANSI_XBPS_SRC`
  (or one found from PATH or the default locations), refusing an invalid value
  by name, and checks the `.xbps` names the declared version.
- Both tasks print a named skip when their tool or checkout is absent, the CI
  packaging job runs them beside the Guix and Nix tasks, and
  `maak release-check` reads the Debian changelog and Void template versions.
  The manual and ADR-102 name Debian and Void as the supported distribution
  formats; no RPM spec, Arch `PKGBUILD` or Flatpak manifest exists.

## Chromium links against its runtime libraries (#52)

- `libcef.so` names NSS, NSPR, CUPS and udev among its `DT_NEEDED` entries, so
  GNU ld has to resolve those symbols while linking the adapter.  `maak
  build-chromium`, `build-all-engines`, `install` and the CEF probe tasks now
  ask `pkg-config` for those libraries' directories and put them in
  `LIBRARY_PATH` for the link and `LD_LIBRARY_PATH` for the loader; `nss`'
  `lib/nss` directory is included rather than assumed.
- `manifest.scm` adds `nspr`, `nss`, `cups-minimal` and `eudev` to the pinned
  Guix shell, and the Nix development shell adds `nspr`, `nss`, `cups` and
  `eudev`.  The documented Guix shell now answers `pkg-config --libs-only-L
  nspr nss cups libudev` with the four directories, and a `cef-probe` build
  with that `LIBRARY_PATH` links the cached distribution.

## What is still not here

The `.deb` and `.xbps` builds, the Debian autopkgtest smoke and the Void unpack
and smoke were not run on the machine that cut this release: `dpkg-buildpackage`,
`dh`, `dpkg-deb` and `xbps-src` were absent, so the packaging tasks took their
named-skip paths (the Void checkout discovery and version check were exercised
against a stub).  The demo film still has no scene for hints, the heading
outline or `tab-reopen`; `maak reshot` needs a private Xvfb and a real engine.
The Chromium conformance job still waits on its runner image (#28, #2), and the
macOS and Windows ports remain open (M10, M11).

# v1.1.29 -- the docs read easier, a lighter logo and a plainer README

This is `v1.1.29`.  No browser behaviour changed: it is the documentation
release.  The README says what anansi is in plainer words and links what it
names; the logo it shows is a 40 KB copy instead of a 2 MB one; and every
chapter, ADR and README has its long paragraphs broken into shorter ones.

## A lighter logo for the README

- `resources/anansi-squircle-small.png` is a 256x256 copy of the 1024x1024
  master `resources/anansi-squircle.png`: the same Lanczos resample, stripped
  of metadata and quantized to a 256-colour palette that keeps the 8-bit alpha,
  so the squircle's transparent corners survive.  It is 39,545 bytes against
  1,995,876 -- about fifty times lighter -- and the README shows it at 128
  points, which is the source at twice device pixels on a high-density display.
- `docs/repository.md`'s layout names the new file beside the master.

## The README says what anansi is, and links what it names

- The header is one checkable sentence: a keyboard-driven browser whose policy
  is a Guile program, a Rust host for the platform, a real engine for the page.
  The tagline that was repeated three times is gone, and so is the emoji.
- The things the README names are links: Guile, Emacs, GTK 4, the Chromium
  Embedded Framework, WebKitGTK, Servo and `libservo`, nyxt, Vertico, Org,
  KeePassXC, Tor, AT-SPI, GStreamer, SQLite, Wayland, X11, `guile-json`,
  pkg-config, veritas, and the Anansi the browser is named for.
- The documentation table's ADR row points at `docs/adr/README.md`, the index,
  rather than at the directory; the sentence that named the design chapter twice
  is repaired; the abridged layout gains `resources/`, since the file embeds
  media from it.

## Every chapter in shorter paragraphs

- A text-preserving pass over 77 Markdown files -- README.md, the fourteen
  chapters under `docs/`, the 58 ADR records with their index, and the three
  smaller READMEs (`host/crates/chrome/tests/golden/`, `protocol/fixtures/`,
  `siblings/`) -- breaks hard-wrapped paragraphs at sentence boundaries and
  re-wraps them at the house 80 columns, so no paragraph runs past four lines
  or three sentences.  A paragraph that already fit is byte-for-byte untouched.
- Paragraphs went from 2,924 to 5,251, those longer than four lines from 1,213
  to 527, and the longest from 40 lines to 13.
- Seven paragraphs had `- item` runs flattened into one sentence and are bullet
  lists again: the Tooling paragraph of `docs/repository.md`, both CI lists in
  `docs/quality.md`, the 1.0 blockers in `docs/design.md`, the bench scenarios
  of ADR-072, the AT-SPI details of ADR-067, and the capability answers in
  `docs/release-notes.md`.
- No word of text changed.  The pass asserted, per file, that the
  whitespace-collapsed text is identical before and after; no table row, code
  fence, heading or blockquote moved; and `docs/api.md`, which `maak api-docs`
  generates, was not touched.

## What is still not here

Inclusion of anansi in the distributions' own archives (#44) is a separate step
from carrying the recipes; the macOS crate still refuses its twelve framework
services (M10), and the Chromium conformance job still waits on its runner image
(#28).

# v1.1.28 -- scroll to the ends in every scheme, and an opaque prompt panel

This is `v1.1.28`.  It adds the page-end shortcuts the key schemes were missing,
fixes how the host spells shifted characters, and gives the prompt (minibuffer)
an opaque styled surface instead of letting the page show through.

## Page ends and the shifted-character chord

- `scroll-to-top` and `scroll-to-end` are new core commands.

  They evaluate one page script that calls `window.scrollTo` on
  `document.scrollingElement` (for the end, using the largest of the scrolling
  element's, `documentElement`'s and `body`'s `scrollHeight`), keeping the
  horizontal position; a window with no page or no view refuses by name before
  any script is evaluated.
- Every scheme binds both: `HOME` and `END` in emacs, cua and vi; emacs adds
  `M-<` and `M->`, cua adds `C-HOME` and `C-END`, and vi adds `gg` and `G`.
- `host/crates/chrome/src/input.rs` and `host/crates/anansi-host/src/browser.rs`
  no longer add `S-` to a single-character key whose toolkit keyval already
  carries Shift (`Shift+h` is `H`, `Alt+Shift+comma` is `M-<`, `Shift+1` is
  `!`), while named keys keep it (`S-TAB`, `S-LEFT`, `S-F3`).

  That makes the new `M-<`/`M->` bindings and the existing uppercase bindings
  (`H`, `L`, `R`, `F`, `N`, `G`) route as documented.

## An opaque prompt panel

- The prompt box in `host/crates/chrome/src/native.rs` carries the
  `anansi-prompt` CSS class, and `(anansi face)` defines the `prompt` face:
  light `#ffffff` behind `#333333`, dark `#232830` behind `#e6e6e6`, with
  `4px 0` padding, a 1px border and a 6px radius.

  The face is in the frosted glass surface set, so `frosted-glass` still makes
  it translucent when asked.  The M-x palette and the bottom context prompt no
  longer let the page show through.
- `protocol/fixtures/policy.json` and `protocol/fixtures/keys-emacs.json` were
  regenerated with the new face and bindings, `scripts/policy-bundle.scm` and
  `scripts/policy-snapshot.scm` are their generators, and the palette golden
  image `host/crates/chrome/tests/golden/palette-prompt.png` was re-recorded
  for the solid panel.
- The manual (Navigation, Key schemes and Faces), `docs/host.md` and
  `docs/architecture.md` document the commands, keys and face; the
  `scroll-to-top`/`scroll-to-end` tests cover the script, every refusal and
  every scheme's bindings, and the face tests require `anansi-prompt` in the
  default set and in both theme sheets.

## Film

`maak reshot` re-recorded the README's short GIF and long video and the fifteen
per-feature clips in `resources/docs/` from one fresh session, refreshing every
manifest and SHA-256; the prompt panels in the palette and context-menu scenes
now show the solid surface.

# v1.1.27 -- anansi is packaged for Void Linux and Debian

This is `v1.1.27`.  The tree now carries its own distribution packaging beside
the Guix and Nix recipes: an xbps-src template for Void Linux and a debhelper
source package for Debian.

## Void and Debian recipes

- `packaging/void/anansi/template` is the Void recipe: `build_style=cargo` with
  `--features anansi-host/webkit-runtime`, the GTK 4, WebKitGTK 6.0, libsoup 3,
  SQLite, Guile and guile-json dependencies in their Void spellings, and
  `do_install` calling `scripts/install.scm` with `--prefix=/usr --destdir`.

  The checksum is `SKIP` in this tree (a tree cannot carry the digest of the
  archive holding the template); a packaging copy pins the published tag.
- `packaging/debian/anansi/debian/` is the Debian source package: `control`
  names the same build inputs in Debian's spellings (`libgtk-4-dev (>= 4.18)`,
  `libwebkitgtk-6.0-dev`, `libsoup-3.0-dev`, `libsqlite3-dev`, `guile-3.0`,
  `guile-3.0-dev`, `guile-json`, `cargo`, `rustc`), `rules` builds the WebKit
  engine and runs `scripts/install.scm --prefix=/usr --destdir=... --guild=...`,
  and `debian/tests/smoke` asks the installed launcher its version, doctor
  report, engine list and layout paths.

  `watch` and `upstream/metadata` name the release tags and tracker, and the
  changelog carries the 1.1.27 entry.
- Both recipes build the WebKitGTK engine (a system library) and install the
  same layout the store recipes do -- the launcher and sibling binaries, the
  Guile core and configuration vocabulary, the compiled core cache, desktop
  entry, hicolor icon, AppStream metadata and documents.

  Chromium is not compiled in either package: it needs the pinned CEF
  distribution, which the tree packages separately in `cef.scm`/`cef.nix` and
  which a distribution package does not download at build time.

## `scripts/install.scm` stages a package root

`scripts/install.scm` gains `--destdir DIR` and `--guild PATH`: the files land
under `DIR + prefix` while the generated wrappers still name the logical prefix
(`/usr`), which is what Debian's `debian/<pkg>` staging and Void's `DESTDIR`
need; `--guild` lets Debian's versioned `guild-3.0` compile the core's
ahead-of-time cache.

`maak install-smoke` continues to check the same layout in `maak ci`.

## What is still not here

Inclusion of anansi in the distributions' own archives (#44) is a separate step
from carrying the recipes; the macOS crate still refuses its twelve framework
services (M10), and the Chromium conformance job still waits on its runner image
(#28).

# v1.1.26 -- the published film is re-recorded on the new chrome

This is `v1.1.26`.  It re-records every film the tree publishes after the chrome
changes of `v1.1.25`, from one fresh session on the tagged checkout (ADR-089,
ADR-090).

## What the new recordings show

- `resources/anansi-demo.gif` (short cut, 19 scenes, 35.9 s) and
  `resources/anansi-demo.mp4` (long cut, 40 scenes) are re-shot against the
  live sites with the context menu's new DevTools row, the M-x prompt floating
  over the bottom of the page instead of growing the window, and the core frame
  resized to fill the window (`window.resized`, ADR-050's amendment).
- Every per-feature clip under `resources/docs/` -- `buffers`, `config`,
  `context-menu`, `devtools`, `find`, `glass`, `history`, `palette`, `preset`,
  `start`, `tabs`, `vertical`, `web`, `which-key` and `zoom` -- is re-recorded
  at 720 pixels wide from the same run.

  `buffers` now shows the split panes filling the window and the buffer prompt
  over the page rather than the empty room the old fixed 1280×1080 capture left
  around the 1280×800 frame.
- Each output's manifest and `.sha256` are refreshed with the session's commit,
  sites, tools and digest; `maak reshot` is the task that made them.

## What is still not here

#44, a distribution-repository package beyond Guix and Nix, is still open; the
macOS crate still refuses its twelve framework services (M10); the Chromium
conformance job still waits on its runner image (#28).

# v1.1.25 -- the panel, the prompt and the frame agree with the window

This is `v1.1.25`.  Three chrome fixes settle what the window should do with
the room it has: the right-click menu offers DevTools, the M-x palette no
longer grows the window, and panes and buffers take all the space the window
gives them.

## DevTools is in the context menu

`%context-menu-actions` gains
`("context:devtools" "DevTools" "open the page inspector" devtools)`, filtered
by the command registry like every other row.

A right click on a page now offers DevTools beside Find in page, Bookmark this
page and the rest; the context-menu spec and the manual's completion table name
it.

## The M-x prompt is an overlay, not a bar row (ADR-050's amendment)

The ordinary prompt moved out of the bottom bar into the page area's overlay,
bottom-aligned and sized to its rows.

Opening the ten-row M-x palette (or a buffer list) no longer changes the
window's minimum height and leaves no empty room where it used to sit; the
context menu stays an overlay at its pointer anchor, and the window process
raises the prompt above the pane area and rings when it hosts an engine.

`host/crates/chrome/tests/windowed.rs` now shows a ten-row palette and closes it
without the window changing size, and the palette golden crop moves to the
overlay's position.

## The window's page area resizes the core's frame

ADR-050's option 2 landed: the window's poll reports the page area's logical
size as `size {"width": W, "height": H}` whenever it changes, the host parses it
as `WindowInput::Resized` and forwards the coalescible host-to-core event
`window.resized` with both numbers, and the core's loop applies it with
`resize-frame!`, which resizes the active frame and sends `view.show` for every
pane.

A larger window no longer centres the old 1280×800 frame in empty room and a
narrow window no longer clips it; splits and buffers take the space the window
gave them, and new or hidden tabs copy the active frame's size on switch.

The schema's closed event list grows to thirty-one events (sixteen host to core,
fifteen core to host), `docs/port-contract.md` documents the `size` line, and
ADR-050 carries the amendment.

## What is still not here

#44, a distribution-repository package beyond Guix and Nix, is still open.  The
macOS crate still refuses its twelve framework services (M10), the Chromium
conformance job still waits on its runner image (#28), and the film in
`resources/` is still `v1.1.17`'s.

# v1.1.24 -- the pane-hosted WebKit session's remaining controls are proved, and the README logo is a squircle

This is `v1.1.24`.  It closes
[#47](https://github.com/jjba23/anansi/issues/47), the follow-up to M9-07
(ADR-080) that left the rest of the adapter's control plane untested in the
windowed, pane-hosted shape.

## The pane-hosted session's remaining controls are asserted (ADR-080)

`host/crates/chrome/tests/native_engine.rs`, run by `maak conformance-webkit`,
now asserts in the windowed shape, beside attach, load, pixels, input,
`take_frame`, the shrink, the split and the hidden view:

- `save_page(kind: "pdf")` writes a `%PDF-` file and
  `save_page(kind: "screenshot")` writes a 24-bit BMP of the 640×480 pane while
  the window's own main loop runs;
- a `find`'s `FindChanged` event arrives pushed with one active match, and
  `set_zoom(2.0)` moves the zoom page's green square over a pixel that was red
  (and resetting to 1.0 moves it back);
- a microphone request is denied (`perm:NotAllowedError`) and allowed through
  `apply_permission`, with the page seeing each answer, and a download report
  arrives as a pushed `engine-download` line whose report names the file under
  `ANANSI_DOWNLOAD_DIR` and whose bytes are on disk;
- a window asked for `--engine chromium` fails the open with a sentence naming
  the engine it cannot host and the one it hosts.

The list found one real re-entrancy bug: the adapter's synchronous calls
(`print_pdf`, `save_screenshot`, `evaluate`) pump the default context
themselves, so a window poll tick fires inside that pump while `EngineHost` is
borrowed by the call on the stack.

The timer now reads the host's busy cell through a shared `Rc<Cell<bool>>`
before borrowing the host and skips the tick when a call is on the stack, so a
print operation's nested GTK loop neither re-enters the host nor panics on a
second borrow.

The refusal sentence for an unhostable `--engine` name is built once
(`not_hostable`) and unit-tested without a display; the wire has its own tests
for a pushed `engine-download` line and for `WindowEngine::take_downloads`
draining it.

No native-shape refusal remains from #47's list; a machine with no WebKitGTK or
no `Xvfb` still skips by name, and `maak conformance-webkit` stays the one task
that runs the session.  `docs/quality.md`'s M7-04 matrix and ADR-080 record the
extended evidence.

## The README shows a squircle logo

`resources/anansi-squircle.png` is a 1024x1024 RGBA PNG made from
`resources/anansi-big.jpeg`: a square crop resampled with Lanczos and masked by
an anti-aliased superellipse (`|x|^5 + |y|^5 <= 1`), so its corners are a
squircle with transparent outside.

The README shows it at 512 points wide, which keeps the source crisp on
high-density displays; `resources/anansi.png` (the hicolor icon) and the JPEG
sources stay as they were.

## What is still not here

#44, a distribution-repository package beyond Guix and Nix, is still open.  The
macOS crate still refuses its twelve framework services (M10), the Chromium
conformance job still waits on its runner image (#28), and the film in
`resources/` is still `v1.1.17`'s.

# v1.1.23 -- the host's remaining tables are the core's, and the face vocabulary is public

This is `v1.1.23`.  It closes [#51](https://github.com/jjba23/anansi/issues/51),
the queue ADR-095 left: the which-key panel's caps and the tab strip's drawing
constants are core config rows carried to the window as data, `prompt.rank` is
retired from the wire, the download-naming question is settled in its own ADR,
and the face and policy vocabularies join `(anansi api)`.

## The panel's caps and the strip's constants are the core's (ADR-098)

- `(config key-specs)` gains `which-key-max-chars` (8–200, default 72),
  `which-key-max-rows` (1–64, default 12), `which-key-max-lines` (1–64,
  default 14), `strip-title-max-chars` (8–200, default 32) and
  `strip-close-glyph` (a string, default `×`; empty draws no mark).
- `keymap-snapshot` carries the three which-key caps in its `which-key` object
  (`max-chars`, `max-rows`, `max-lines`) and refuses a value outside the rows'
  bounds; `session-keymap-snapshot` reads them from the config, so a reload
  republishes the map when a cap changes.

  The host's `WhichKeySettings` decodes and validates the same fields, the
  browser carries them on the `WhichKey` panel and the window's label wraps and
  caps itself from the panel; the Rust constants `WHICH_KEY_MAX_CHARS`,
  `WHICH_KEY_MAX_ROWS` and `WHICH_KEY_MAX_LINES` are gone.
- `chrome.layout` carries `strip-title-max-chars` and `strip-close-glyph`;
  `ChromeLayout` defaults them for a state from before the fields and the native
  window sets the label's ellipsize width and the close glyph's text from it;
  `TAB_TITLE_MAX_CHARS` and `TAB_CLOSE_GLYPH` are gone, leaving only the
  documented fallbacks for a pre-field state.
- Both additions are optional within the protocol's version 1 and the window
  state's version 1, so an older peer keeps working with the documented defaults;
  `protocol/schema.json`, `protocol/fixtures/keys-emacs.json` and
  `protocol/fixtures/window-state.jsonl` move with them, and the port contract's
  tables name the new fields.

## `prompt.rank` is retired (ADR-098)

The host's fuzzy scorer answered a method the core's prompt never called and
whose matcher was not the core's orderless one.

`prompt.rank` is removed from `protocol/schema.json`,
`anansi_ipc::Method`/`METHODS`, the host's dispatch and its tests and fixture
corpus; the host's `rank` module is deleted and the `prompt.rank` handler row
leaves the benchmark and the budget baseline.

The `anansi-prompt-rank` crate stays as the host's internal, benchmarked scorer
for a future index path, with no wire method.  A prompt ranks in Scheme over the
rows its sources answer; a source larger than one line belongs to the host index
(`tree.search`).

## A download's name and directory stay the host's (ADR-099)

The download-naming question #51 left open is settled without a new round trip:
the engine's destination callback is synchronous, so asking the core while the
bytes are pending would block the engine thread on the IPC pipe; the safe-name
rewrite is a filesystem rule; and the user-facing table (the unsafe-extension
list) is already the core's in the policy bundle's `downloads` section.

The host keeps the name and directory, and ADR-095's update records the reason.

## The face and policy vocabularies join `(anansi api)` (ADR-100)

`(anansi api)` re-exports every export of `(anansi face)` (the face registry,
`defface`, `apply-appearance!`, `faces-css`, `describe-face-text` and the rest)
and of `(anansi policy)` (the bundle constructor, readers, `policy->alist`,
`policy-diff`, `policy-changed?` and `policy-report`), so a mode imports the one
documented module to restyle the chrome or inspect compiled policy.

The Veritas API spec pins the enlarged list and `docs/api.md` is regenerated;
the manual's face example imports `(anansi api)`.

## What is still not here

#44, a distribution-repository package beyond Guix and Nix, is still open.  The
macOS crate still refuses its twelve framework services (M10), the Chromium
conformance job still waits on its runner image (#28), and the film in
`resources/` is still `v1.1.17`'s.

# v1.1.22 -- a checkout installs itself, and the icon is an icon

This is `v1.1.22`.  The packaging got the install path it was missing: a
checkout with Rust, Guile and GTK 4.18 can install the recipes' layout into any
prefix with `maak install` (ADR-097), and `maak ci` proves that layout with
`maak install-smoke` on a machine with neither Guix nor Nix.

The two package recipes gained the polish an install should have -- a PNG icon
hicolor lookups can find, and the manual beside the README.

## Install a checkout without a package manager

- **`scripts/install.scm`** writes the tree `guix.scm` and `default.nix` write:
  the three binaries, the core and configuration vocabulary on Guile's site
  path, the pinned siblings record, the core compiled ahead of time into
  `lib/guile/3.0/site-ccache`, the desktop entry, the PNG icon, the AppStream
  metadata, the README, LICENSE and manual, and -- when a CEF distribution is
  found -- links to its resources beside the binaries.

  The prefix is `--prefix`/`ANANSI_PREFIX` (absolute), defaulting to
  `$HOME/.local`; the script refuses a missing binary, a relative prefix, or a
  Guile that cannot load `(json)` by name.
- **`maak install`** builds a release with `--locked` and the engines the
  machine can build: `anansi-host/cef-runtime` when a CEF distribution is
  present (`ANANSI_CEF`, `CEF_PATH` or `~/.cache/anansi/cef`),
  `anansi-host/webkit-runtime` when `pkg-config` finds `webkitgtk-6.0.pc`, and
  neither otherwise; it logs the choice, then runs the script.
- **`maak install-smoke`** joins `maak ci`: it installs `target/debug` into
  `reports/packaging/install-smoke` with no CEF resources and no ahead-of-time
  compilation, checks one path per layout entry, and asks the installed
  `anansi` and `anansi-host` the same version, host-version and `--doctor`
  questions the Guix and Nix smoke tasks ask.
- **The wrappers make local binaries run.**

  The recipes' store builds get a RUNPATH from the packager; a local binary has
  none, so the script installs `.real` binaries and three `#!/bin/sh` wrappers
  that export the prefix's `ANANSI_CORE_DIR`, `ANANSI_GUILE`, the two Guile load
  paths, and -- when CEF is linked -- `ANANSI_CEF` and `LD_LIBRARY_PATH`, then
  `exec` the real program.

  The `exec` keeps the process id the launcher supervises.

## Packaging polish

- **The icon is a PNG.**

  `resources/anansi.png` is a 256x256 PNG made from the README's JPEG; the
  desktop entry's `Icon=anansi` is resolved by hicolor icon lookups that expect
  png or svg, and all three installers put it under
  `share/icons/hicolor/256x256/apps/anansi.png`.
- **The manual ships with the package.**  `docs/manual.md` joins `README.md` and
  `LICENSE` under `share/doc/anansi/` in `guix.scm`, `default.nix` and
  `scripts/install.scm`.

## What is still not here

#44, a distribution-repository recipe beyond Guix and Nix, is still open: what
this release adds is a package-manager-free install of the same layout, not a
Debian/RPM/Arch/Void/Flatpak recipe.  The CI packaging smoke still waits on the
byggsteg image (#28), the macOS crate still refuses its twelve framework
services (M10), and the film in `resources/` is still `v1.1.17`'s.

# v1.1.21 -- the macOS platform answers, and the packaged core is compiled

This is `v1.1.21`.  Two lines of work move together: the first slice of the
macOS port's platform crate (M10-01), and the packaging the tree had named as
outstanding (M8-01) -- the Guile core compiled ahead of time, AppStream metadata,
and a release ritual whose digest works on a machine without coreutils.

## macOS: the Library paths and the POSIX capabilities

ADR-096 sets the macOS crate's first line: macOS resolves its files in Apple's
`Library` layout, and the first slice implements only what a POSIX call can
answer without a framework; every macOS framework stays a named refusal.

- **`platform-macos` resolves its four directories.**

  `ANANSI_CONFIG_DIR`, `ANANSI_DATA_DIR`, `ANANSI_CACHE_DIR` and
  `ANANSI_RUNTIME_DIR` are used as given; otherwise the config and data
  directories are `$HOME/Library/Application Support/anansi/config` and
  `$HOME/Library/Application Support/anansi/data`, the cache directory is
  `$HOME/Library/Caches/anansi`, and the runtime directory is this run's own
  under the temporary directory (`std::env::temp_dir()`, macOS's per-user
  `TMPDIR`), since macOS has no `XDG_RUNTIME_DIR`.

  A relative or empty override is refused with the variable's name and a process
  with no `HOME` is refused with a sentence naming `HOME`.
- **The POSIX capabilities answer.**

  `make_private_directory`, `make_private_socket`, `is_socket`, `exec`
  (`execvp`), `stop_request` (`SIGINT`/`SIGTERM`) and the local transport
  (`connect_local`, `bind_local`, `connect_local_stream` over an `AF_UNIX`
  socket) now do on macOS what they do on Linux, through the same trait the host
  already calls.
- **The twelve framework services still refuse by name.**

  `NSPasteboard`, `UserNotifications`, `CFBundleURLTypes`, `NSTextInputClient`,
  `NSMenu`, `NSOpenPanel`, `CoreText`, `NSApp.effectiveAppearance`,
  `NSWorkspace`, the signing hook and `LOCAL_PEERCRED` each need a framework
  through FFI and `unsafe`, which the crate forbids; `--doctor` on a macOS build
  reports them unavailable with the sentence naming the API, and
  `anansi --engines` finds no engine yet (M10-02).
- **The checks run on any tier.**

  `tests/paths.rs` proves the rules, the refusals and `create`'s modes against a
  real child process; `tests/process.rs` proves `exec` replaces the process; the
  transport tests prove a real socket round trip, that a taken path is
  `AddrInUse` and that macOS reports no peer credentials (`None` on both sides,
  which `anansi-ipc` treats as a tier without the gate).

  `maak tiers` still compiles the host against the macOS crate.

What M10 still asks for: the framework services above, WKWebView and a CEF child
view (M10-02), chrome-page by default (M10-03), and the `.app` bundle, Homebrew
cask, codesign/notarization and a macOS runner (M10-04).

## Packaging: compiled core, AppStream metadata, portable digests

- **The core is compiled ahead of time.**

  `scripts/compile-core.sh` compiles every file under the installed site tree
  that opens a `define-module` form into `lib/guile/3.0/site-ccache` (skipping
  `config/budgets.scm`, which is data), in one Guile process rather than one per
  module.

  `guix.scm` calls it in a `compile-core` phase after install and `default.nix`
  calls it in `postInstall`, so the wrapper's `GUILE_LOAD_COMPILED_PATH` now
  holds the compiled modules instead of an empty directory.
- **AppStream metadata ships with the package.**  `resources/anansi.metainfo.xml`
  describes the browser for software catalogs, and both recipes install it under
  `share/metainfo/` beside `share/applications/anansi.desktop`.
- **The release ritual reads a digest on macOS.**

  `scripts/release.scm` now takes the 64-hex-digit digest from whichever of
  `sha256sum`, `shasum -a 256` or `openssl dgst -sha256` answers, and refuses by
  name when none does; the artifacts stay byte-identical, so `maak release` runs
  on a machine that ships `shasum` instead of coreutils.

## What is still not here

`platform-macos` answers paths, filesystem, process and transport and refuses
every macOS framework service; no macOS window program or engine exists yet, and
the package recipes still install a Linux tree (`platforms = platforms.linux`).
There is still no distribution-repository package beyond Guix and Nix (#44): the
packaging this release improves is the two source recipes and the release
ritual.

The gate's CI jobs still wait on the byggsteg image for their toolchain (#28),
and the film in `resources/` is still `v1.1.17`'s.

# v1.1.20 -- the host keeps no table of its own

This is `v1.1.20`.  ADR-095 sets a line the tree had been crossing one small
piece at a time: the host renders, transports, probes and schedules, and every
user-facing table or rule is written in Scheme, compiled by the core and carried
to the host as data.

What stays in Rust is named for what it is -- the frame loop's own (invariant
2), a platform or engine fact (invariant 12), or the default a host uses before
a core has spoken.

Three things moved across the line in this release:

- **The window's interaction stylesheet is a face attribute.**

  `:hover` joins the face vocabulary with an attribute list of its own,
  `faces-css` renders it as `.class:hover` after the face's rule in the same
  sheet, and the default `tab`, `prompt-row` and `tab-close` faces carry the
  three rules the window had hard-coded.

  `native.rs` keeps no CSS of its own, and a mode that restyles a face restyles
  what it does under the pointer.
- **The download rule travels in the policy bundle.**

  The bundle's eighth section, `downloads`, carries `(anansi download)`'s
  unsafe-extension list, and the host's download table installs it on
  `policy.set`: `download.open` judges a finished file by the core's list
  instead of the host's own copy, which stays only as the documented pre-bundle
  default.

  The bundle is version 2 (a core must send the section; a host refuses a bundle
  without it, and an empty list is refused by name because a browser whose
  safety rule could be emptied would not have one).
- **The window's title is the core's text.**

  `chrome.mode-line` carries an optional `title` -- the focused page's title and
  the browser's own name, or the browser's name alone -- and the window applies
  it, so a window with six tabs open says which page it shows.

  The field is additive: a message with no title leaves the window's own name,
  and the title rides on the mode-line event because the two change at the same
  moments.

The direction is written down where the tree states its rules: the invariants
(`docs/architecture.md`), the host chapter's "What the host may not own",
`docs/host.md`, and ADR-095's own list of what still belongs to the host.

## Faces: `:hover` is an attribute

- `defface` accepts `:hover` whose value is another attribute alist in the same
  vocabulary; a hover of a hover and an attribute outside the vocabulary are
  refused by name.
- `faces-css` renders `.class:hover { ... }` right after the face's own rule,
  per theme, and a face whose only attribute is `:hover` still gets its hover
  rule.
- The default `tab`, `prompt-row` and `tab-close` faces carry the tint, the row
  tint and the close mark's red.

  `host/crates/chrome/src/native.rs` no longer appends an interaction sheet, so
  the stylesheet the window installs is the core's from end to end.

## Policy bundle version 2: `downloads`

- `(anansi policy)` gains the `downloads` section
  (`{"unsafe-extensions": [...]}`), compiled from `(anansi download)`'s
  `download-unsafe-extensions`; `make-policy`, `policy->alist`,
  `policy-section`, `policy-diff` and `policy-report` all know it, and
  `describe-policy` prints `downloads: 16 extensions never opened`.

  The bundle version moves to 2.
- `anansi-host`'s decoder (`policy.rs`) refuses a bundle without the section, a
  list that is not an array of non-empty strings, and an empty list; the host's
  `Downloads` table takes the list on `policy.set` and refuses `download.open`
  by it.

  `EXECUTABLE_EXTENSIONS` is now documented as the pre-bundle default.
- `protocol/fixtures/policy.json` re-emitted and `docs/port-contract.md`'s
  bundle table updated.

## The window's title

- `chrome.mode-line` gains an optional `title` (schema, `protocol/schema.json`),
  which the core compiles in `session-window-title`: the focused buffer's title
  and `anansi`, joined by an em dash, or `anansi` alone when the page has no
  title yet.
- The host reads it in `set_mode_line` (refusing a title that is not a string by
  name), carries it on `ChromeState::window_title` (omitted on the wire when
  absent, so older states still parse and compare equal) and the window applies
  it with `set_title`.

## What is still not here

The host still owns a few tables that are not frame-loop, platform or limit
code, and they are named in #51 rather than implied: the which-key panel's
character and row caps, the tab strip's truncation width and close glyph, the
file name and directory a download is written under (which would need the host
to ask the core as a download begins), and the prompt's ranking on a source too
large for Scheme (`prompt.rank`, which the core does not call).

`(anansi face)` and `(anansi policy)` are still internal modules: a mode imports
them directly rather than through `(anansi api)`, which the hackability
contract's item 6 would rather it did not.  The film in `resources/` is still
`v1.1.17`'s.

# v1.1.19 -- the page comes to the keyboard, and the workflow is a workflow again

This is `v1.1.19`.  ADR-094 makes what a page *shows* reachable from the
keyboard: `hint` draws a label over every link, button and field the focused
page is showing and follows the one you type, `hint-new-tab` opens a labelled
link in a tab of its own, and `jump-heading` offers the page's outline and
scrolls to the heading you pick.

It is nyxt's element hints and its `jump-to-heading`, built out of the bridge
the core already had for page scripts: one `view.command` `evaluate`, one JSON
answer, one prompt of rows.

`describe-bindings` prints the grammar in force -- scheme, composed modes and
engine mode -- as a cheat sheet, and `tab-reopen` makes closing a tab undoable.

The other half of this release is the CI workflow.  Since `v1.1.8` every push
had failed in zero seconds with no jobs at all: `continue-on-error` is not a
legal key on a job that calls a reusable workflow, and GitHub refused the whole
file for it.

The Servo job is now opt-in through the repository variable `ANANSI_SERVO_CI`,
and the file parses.

## Element hints: `hint` and `hint-new-tab`

- `(anansi hint)` is the engine-neutral half: the label alphabet (`a` through
  `z`, then `aa` through `zz` -- `hint-label`, 702 labels), the `<hint>` and
  `<heading>` records, the four scripts and the two parsers.

  Nothing in it knows a prompt or a session, so a test reads its labels and
  parses its answers with no browser and no display.
- The collect script finds what the page is showing -- `a[href]`, `button`,
  `input`/`select`/`textarea` that are not hidden, `summary`, `[role=link]` and
  `[role=button]` with a box -- paints a label at each element's corner, keeps
  the elements in `window.__anansiHints` under their labels and answers a JSON
  array of `label`, `kind`, `text` and `url`.

  The boxes are painted by the page itself (`data-anansi-hint`,
  `pointer-events: none`), so every engine shows them the same way and the page
  keeps its clicks.
- The follow script clicks the element its label named -- a link follows, a
  button presses, a field takes the caret -- and answers `followed`, or `stale`
  when the page changed under the labels.  The clear script removes the boxes.
- `hint` opens one prompt row per element: the label is the row's **title**, so
  typing the label narrows to that row and Return follows it; the detail is the
  words the element shows, the annotation names the kind and the site, and the
  preview is the address a link would open.

  `hint-new-tab` is the same prompt over the links alone and opens the chosen
  one through `tab-new`.
- The labels are the prompt's: `session-show-prompt!` and
  `session-close-prompt!` clear them when the hint prompt closes, is replaced,
  or is aborted with `ESC`.

  A page with nothing to hint says so and opens no prompt; a host that cannot
  evaluate a script refuses by name.
- Keys: emacs `C-c h` (`hint`), `C-c n` (`hint-new-tab`), `C-c j`
  (`jump-heading`); cua `M-l` (`hint`); vi `f` (`hint`) and `F`
  (`hint-new-tab`).

## The page's outline: `jump-heading`

- `jump-heading` offers the focused page's `h1` through `h6` and ARIA headings
  that are showing, in document order: the title is the heading's words, the
  detail its level (`h2`), the annotation one `#` per level.

  Choosing a row scrolls that heading to the top of the page with
  `scrollIntoView`; `ESC` leaves the scroll where it was.  A page with no
  heading says so and opens no prompt.

## The cheat sheet: `describe-bindings`

- `describe-bindings` (`C-h b` in every scheme, beside `C-h k`) leaves one line
  per binding of the composed keymap -- the session's scheme with the focused
  buffer's enabled modes over it, in the engine mode the keyboard is in -- in
  the echo area, after a line naming the scheme, the mode and the count.

  It reads the same keymap the host routes with.

## Closing is undoable: `tab-reopen`

- `tab-close` and the strip's close mark push what the tab was -- its address,
  its parent's id and its pin -- onto a twenty-deep reopen stack.

  `tab-reopen` (`C-x t u`) pops the newest entry and opens it again as a new tab
  under that parent (a root when it was one or the parent is gone), pinned again
  when it was, loading the page fresh.  An empty stack refuses by name.

  A subtree close is still refused, so the stack holds whole tabs only (M2-08's
  first slice).

## The CI workflow parses again (#28, #2)

- `.github/workflows/ci.yml` had been an invalid workflow since `v1.1.8`:
  `continue-on-error: true` on the Servo job, which calls the byggsteg reusable
  workflow, is not a key GitHub accepts beside `uses` -- it answers
  `Unexpected value 'uses'`, creates no jobs and fails the run in zero seconds.

  The Servo job now runs only when the repository variable `ANANSI_SERVO_CI` is
  `on`, which keeps Servo out of the release gate without an illegal key, and
  the file parses again (verified by dispatching it: seven jobs are created).

  What still blocks the gates is the runner image, which is #28's remaining
  half.

## What is still not here

A screen-reader user still reads the page through the accessibility export
rather than the hints, the labels are not themed by the faces (they are the
page's own styling), a hint is followed by clicking the element rather than by
any engine-side element handle, and the reopen stack does not hold subtrees or
restore a closed tab's split tree -- the reopened tab is one pane on the address
the closed tab was showing.

Touchscreens are still pointer-emulated.  The film in `resources/` is still
`v1.1.17`'s: `maak reshot` needs a private `Xvfb` the machine this release was
cut on did not have, and `scripts/demo-gif.scm` has no scene for the hints or
the headings yet.

# v1.1.18 -- the pointer lands on the pixel it points at, and pages show their cursor

This is `v1.1.18`.  ADR-093 makes mouse, cursor, trackpad and wheel input
faithful in all three engine adapters and carries the page's cursor shape to the
window.

The Chromium adapter had been telling CEF its view was `device_size` pixels wide
while feeding it pointer coordinates in DIPs and never reporting a device scale
factor: on a 2x or fractional display the page rendered at the wrong scale and
every click landed at the wrong point.

Servo received logical points where it takes device pixels and wheeled at
`(0, 0)`. WebKit's DOM path sent `mousedown`, `mouseup` and `click` all on the
press, carried no held-button state, never focused a field or selected text,
ignored the scroller under the pointer and never reported a cursor.

Now CEF's view rectangle is DIPs with `GetScreenInfo` answering the display's
scale factor (and `NotifyScreenInfoChanged` on a rescale), Servo converts to
device pixels and wheels and scrolls at the tracked pointer, and WebKit splits
press from release, tracks buttons, focuses and places the caret, drags and
double- and triple-click selections, activates links, checkboxes, labels and
forms, scrolls the scroller under the point, divides coordinates by the page
zoom and reports the computed cursor.

The window reads click counts from GTK, carries a pane's cursor on the window
state and applies it under the pointer, and a hosted WebKit view's wrappers no
longer swallow the pointer.

## Chromium

- `CefRenderHandler::GetViewRect` answers the contract's logical rectangle
  (CEF's screen DIPs); `GetScreenInfo` answers `device_scale_factor` from the
  view's scale, so Chromium paints a device-pixel frame the host can show at the
  same size the pointer is measured in.

  `set_view_rect` calls `NotifyScreenInfoChanged` when the scale changes.
- Click events carry the pointer's click count (a double or triple click is
  what the window's GTK gesture reported), and CEF's display handler records
  `OnCursorChange` for the host's cursor query.
- The wheel arithmetic (`100` DIPs per notch, the screen's sign) moved to a
  unit-tested `pointer` module shared with the adapter.

## Servo

- Pointer events convert the contract's logical point to Servo's device
  pixels at the view's scale; a click on a 2x view no longer lands at half its
  position.
- `wheel` and `scroll` send a real `InputEvent::Wheel` at the last pointer
  position with the contract's sign and device-scaled deltas, instead of
  `window.scrollBy` at `(0, 0)` with a 40-pixel notch.
- The view reports `libservo`'s own cursor through `Engine::cursor`.

## WebKit

- A press dispatches `pointerdown`/`mousedown` and stores the press; the
  release dispatches `pointerup`/`mouseup` at its own point and only then
  `click` (with `dblclick` for a double click), activating links,
  checkboxes/radios, labels and submit/reset buttons.
- Moves carry the DOM `buttons` mask of the held button, dispatch hover
  transitions as the element under the pointer changes, and drag the
  selection between the press caret and the current one.
- A press focuses the element under the point and places an input's caret at
  the click's proportion of the field; `click_count` 2 selects the word and 3
  the line.
- Wheel and gesture events scroll the scrollable ancestor under the pointer
  (falling back to the document) with positive deltas moving content down or
  right; `Ctrl`+wheel zooms the page, `Shift`+wheel turns vertical motion
  horizontal, and a wheel notch is 100 points.
- DOM coordinates are CSS pixels, so they are divided by the page's user
  zoom; the computed `cursor` under the point is reported through
  `Engine::cursor`.
- In a pane host the `gtk::Fixed` wrapper and the pane layer have
  `can_target(false)`, so a click over the native widget reaches the page
  area's controllers; the widget still draws the page.

## The window and the host

- `PointerEvent` gains `click_count` (1 by default, omitted on the wire when
  it is 1) and `anansi-view` gains `Cursor` (the CSS/cursor-theme name of the
  shape) with `Engine::cursor(view)`.
- The window state's pane gains an additive optional `cursor` name, so a window
  applies the shape over the page area and re-applies it when a state changes
  without the pointer moving.

  The hosted-engine wire gains `engine-cursor {"view":id,"cursor":"name"}`,
  pushed only when a view's shape changes; the host reads each view's shape on
  the frame tick and shows it.
- GTK's `GestureClick` press and release counts become the pointer's click
  count, and the pointer controllers share one small `Pointer` value instead
  of two parallel handles.

## What is still not here

Touchscreens are still pointer-emulated (GTK's tap and drag reach a page as
mouse events, not `TouchEvent`s), click-to-focus of a pane in the core is
unchanged, and a WebKit page's CSS cursor is transiently the previous shape
until the evaluation that reports it answers.

# v1.1.17 -- the README shows the film again, and the chapters lose their numbers

This is `v1.1.17`.  Two fixes to how the project reads.  The README's figure is
the animated GIF now, in Markdown image syntax, linking the long MP4: GitHub's
Markdown sanitizer strips a raw `<video>` tag, so the front page had been
showing the caption and the links and no film at all (ADR-089's update).

And the chapters no longer number their sections: the `1.`, `3.6`, `7.5`
prefixes are gone from the headings and every "Section N.M" citation in the tree
is a named reference now.

## The README's figure

`[![anansi's window in motion: the short film](resources/anansi-demo.gif)](resources/anansi-demo.mp4)`
-- the animated image plays inline in every Markdown renderer (a forge's
sanitizer keeps `![]()`; a checkout's viewer shows it too), and clicking it
opens the H.264 film with all forty scenes.

The caption says so, and the link line under it still names the MP4, the GIF, a
feature clip and the manual.

## No numbered sections

- The 46 numbered headings of `design.md`, `architecture.md`, `core.md`,
  `host.md`, `quality.md` and `repository.md` lost their prefixes: `## 3.6
  Engine capability matrix` is `## Engine capability matrix`, `# 1. What we are
  building` is `# What we are building`, and so on.
- Every "Section N.M" citation in the tree -- the chapters, the ADRs, the
  README, the docstrings the API reference renders, the source comments,
  `protocol/schema.json`'s descriptions, `maak.scm` -- is the heading's name:
  "Section 3.6" is "the engine capability matrix", "Section 4.9, item 4" is "the
  hackability contract, item 4", "Section 5.3" is "the IPC", "Section 16, rule
  3" (the guile-safe rules) and "Section 18, rule 4" (the sibling rules) and
  "Section 11, task M4-07" (the roadmap) keep their legacy names.

  A plural citation reads "Sections 5.4 and 7.3" as "the key routing and
  compiled policy".
- `scripts/docs-consistency.scm` no longer checks a "Section N.M" reference
  against a numbered heading (there are none), and its capability-matrix
  findings name "the capability matrix row", not "Section 3.6 row".

  The chapter preambles and the README no longer promise stable section numbers;
  they say the chapters are cited by name.  ADR-092 records the change.
- The prose and comments around the rewritten citations were re-flowed where
  the longer names overran the 96-column line limit.

## The gate on a fresh clone

Checking this release in a clean worktree found two gate bugs older than it,
both about the git-ignored `reports/` directory a fresh clone does not have:
`scripts/docs-consistency.scm`'s layout check asked for `reports/` on disk, and
`maak unit` wrote the Veritas log into a directory nothing had made.

The layout's generated paths (`reports/`, `target/`) now match with or without
their trailing slash, the unit suite gained a fixture test that removes
`reports/` from its copy of the tree and expects the gate to pass, and
`maak unit` makes `reports/` when it is missing.

## Checks

`maak docs` read 101 commands and 382 public exports; `maak docs-consistency`
read 66 documents and 50 ADR records and found nothing to report; `maak ci`
(format, lint, docs, docs-consistency, build, tiers, the Rust and Veritas
suites, the Emacs client, the sibling suites) was green.

The film and the manual's clips are unchanged.

## What this costs

A whole-tree sweep of citation text -- most of the diff is comments and prose
that now name a heading instead of a number.  The docs-consistency gate lost one
rule (a dangling "Section N.M" reference), since there are no numbered sections
to check.


# v1.1.16 -- every document is Markdown, and a link says the document's title

This is `v1.1.16`.  The org documents under `docs/`, the ADR index, the
generated API reference and the fixture and golden notes are Markdown now
(ADR-091): one syntax in the tree, one link form, one table form, and the docs
gates read Markdown only.

A link's text is the document's title -- "the manual", "the design", "the port
contract" -- no longer its file name.

## What changed

- `docs/architecture.md`, `core.md`, `design.md`, `glossary.md`, `hacking.md`,
  `host.md`, `manual.md`, `migration.md`, `port-contract.md`, `quality.md`,
  `release-notes.md`, `repository.md`, `roadmap.md` and `security.md` are
  Markdown, as are `docs/adr/README.md`, `docs/api.md`,
  `protocol/fixtures/README.md`, `siblings/README.md` and
  `host/crates/chrome/tests/golden/README.md`.  No `.org` file is tracked.

  The conversion is mechanical: `#+title` and `#+subtitle` become a `#` heading
  and an italic line, headings lose a `*`, tables become pipe tables with a
  `| --- |` rule, `#+begin_src` and `#+begin_example` become fenced code blocks,
  quotes become `>` blockquotes, a caption with an image becomes
  `![caption](path)` plus an italic caption line, `=code=` becomes backticks,
  `*bold*` becomes `**bold**`, file and URL links become `[text](target)` and an
  internal `[[*Heading][text]]` becomes `[text](#heading)`.
- **A link's text is a title.**

  Descriptions that were only a file name (`manual.org`, `design.org`,
  `port-contract.org`, `hacking.org`, `roadmap.org`, `README.md`) were replaced
  with the document's title while converting, in the chapters and in the
  README's documentation table.
- `scripts/docs-consistency.scm` reads every `.md` document and Markdown links
  and images only: the Org link reader is gone, the layout block is read from
  `docs/repository.md`'s fenced block, table rules are Markdown's `| --- |` (the
  parser still reads Org's `|---+---|` too), and `strip-code` strips backticks
  as well as `=`.

  The manual's settings and key tables and the Section 3.6 matrix are read from
  the Markdown tables they became.
- `scripts/docs-gate.scm` generates `docs/api.md` as Markdown: `## \`name\``
  headings, fenced examples, and a `# Names without a docstring` section.
- `scripts/release.scm` reads `docs/release-notes.md` and carries an entry into
  the release body a heading level deeper, with no Org-to-Markdown pass any
  more (fenced code stays untouched).
- `core/tests/veritas/unit/docs-consistency.scm` builds its fixtures in
  Markdown: a broken `[text](path)` link, a broken `![alt](path)` image, a
  backticked table cell, the layout block's closing fence, a Markdown ADR index
  row -- and still proves the same findings, plus the image one.

## Checks

`maak docs` read 101 commands and 382 public exports; `maak docs-consistency`
read 64 documents and 48 ADR records and found nothing to report; `maak ci`
(format, lint, docs, docs-consistency, build, tiers, the Rust and Veritas
suites, the Emacs client, the sibling suites) was green.

`docs/release-notes.md` keeps the file names its historical entries quoted; the
gate does not scan that file.

## What this costs

A large one-time diff: every `.org` file became `.md`, every reference to one in
the tree was updated, and most of the diff is prose.  The film and the manual's
clips are unchanged -- nothing a viewer of the browser sees moved.


# v1.1.15 -- the film shows the chrome, faster, and the README is Markdown

This is `v1.1.15`.  The demo film covers the browser's own interface -- the tab
strip, the preset prompt and the shapes it applies, the frosted glass, splits and
the navigation that walks them -- and holds each scene for less (ADR-090's
update).  The README is `README.md` now.

## The film: forty scenes, nineteen of them in the GIF

The long film (77 s, 40 scenes, H.264, 1280x1080, 30 fps) keeps everything
v1.1.14 showed and adds: the tab strip **walked page by page** through three
live tabs (`C-x t o`, recorded) and a tab opened through `M-x tab-new <URL>`,
which is also the palette collecting an argument; `M-x ui-preset` listing the
ten shapes with the rows they set and a preview, then `emacs-vertical` (tabs
down the left at twenty columns, the Emacs interface's inverse mode line) and
`chrome-glass` (CUA keys, browser chrome, frosted surfaces); the frosted glass
at 50% opacity over a live page with the same pointer menu opaque beside it
(`set-chrome-opacity 50`, `set-blur 24`, then `toggle-frosted-glass`); `C-x 3`
(a split to the right) and the four windmove chords walking three panes, the
last direction one with no pane in it so the film shows that it does not wrap.

The short cut is nineteen scenes (about 36 s, 960 wide, 12 fps).

Every hold is shorter than v1.1.14's and the long cut's extra is a third of a
second instead of eight tenths: the film shows more and stays fast-paced.

## Three motion scenes

`web-scroll` is joined by `tabs-cycle` and `split-nav`: the strip's active row
moving across the pages, and the focus ring walking the three panes, both
recorded with `x11grab` at 30 frames a second like the scroll.

## The film proves its own typing

v1.1.14's find scene had filmed `no match`: the query "Lisp" reached the engine
as "Lpsi", and a palette line a busy display mis-typed can match no command at
all.

The script now waits for the prompt's last published snapshot to show the rows a
typed line names before it presses Return, and types the line again (`Escape`,
reopen, retype) up to three times; the find query is waited for in the engine's
own order.  Typing runs at 40 ms a key instead of 8.

## The clips: fifteen features

`preset`, `glass` and `vertical` join the film's feature list, so =maak
doc-gifs= writes fifteen GIFs into `resources/docs/` and `docs/manual.org`
embeds `preset.gif`, `glass.gif` and `vertical.gif` where a paragraph used to
talk around them.

## README.org is README.md

The README is Markdown now: the same content (the video figure as raw HTML, the
tables as pipe tables, the links as Markdown links), with the badges linked to
what they name.

`scripts/docs-consistency.scm` reads `README.md` and checks its Markdown links
the way it checks the org ones -- a relative link that is not in the tree is a
finding, an external URL or a bare anchor is not -- and
`core/tests/veritas/unit/docs-consistency.scm` gains the two tests for that.

`guix.scm` and `default.nix` install `README.md`, and the tree's own citations
of the spec read "README.md, Section …".

## Checks

`maak reshot` ran both sessions on a private Xvfb with the packaged CEF: 40 of
40 scenes captured, the long video (77.1 s, 11.1 MB, h264 30 fps 1280x1080) and
the short GIF (35.9 s, 2.5 MB, 960 wide, 19 scenes) written with their manifests
and checksums, then the fifteen feature clips (720 wide, 4.7 MB with their
records).

`maak ci` (format, lint, docs, docs-consistency, build, tiers, the Rust and
Veritas suites, the Emacs client, the sibling suites) was green, and the two new
docs-consistency tests prove a broken Markdown link is refused and an external
URL or bare anchor is not a tree link.

The film's typing check was exercised by the run itself: an early full run of
the new script died on a palette line it had typed wrong and typed it again, and
the `C-x t O` chord turned out not to match a real Shift-o in this tree, so that
scene reaches the previous tab through `M-x tab-previous`.

With the version bumped, the client spec failed on its own warm bytecode cache
-- the same inlining hazard the endpoint's `core-version` already works around
-- so the spec resolves the version at run time too and a bump no longer fails
that assertion.

## What this costs

Fifteen clips and a 77-second film are more media in the tree, and the film's
own typing retries can add a few seconds to a run that hits a hiccup.  The one
behaviour change is the README's name: a link to `README.org` outside this tree
is now a dead link.

# v1.1.14 -- the film visits live sites, moves, and the manual gets clips

This is `v1.1.14`.  The demo film now browses: it fetches real pages over the
network, glides a page down under the wheel, and the manual embeds a short GIF
for each feature that prose cannot carry (ADR-090).

## The README's film is a real browser on real sites

The long film (74 s, H.264, 1280x1080, 30 fps) opens on the start page and then
**browses**: Hacker News fetched live, the front page glided down on the host's
frame clock, a right click on a page full of links, the Wikipedia article on GNU
Guile in a child tab, find in page counted by the engine, a zoom, reader mode's
quiet column, a third site (`srfi.schemers.org`) in a tab of its own, and the
visit tree across all three.

Then the browser's own chrome: which-key under a held `C-x` and under `C-x 4`,
the `M-x` palette and its narrowing, the config file and the settings it
resolves to, a split with `guix.gnu.org` in the bottom pane and the gold accent,
`C-x 4 n` / `C-x 4 b` / `C-x 4 o`, the config reloaded under the running browser
(the theme flips to light, the strip moves left, the context menu becomes the
Emacs + Vertico prompt) and Chrome DevTools opened with `M-x devtools`.

Twenty-nine scenes.  The short cut -- thirteen of them, 25 s -- is the GIF
beside it.

## What changed in the script `scripts/demo-gif.scm`

- **Live sites.**  `%web-sites` names the pages the film visits and each scene
  waits for that page's own `view.load-changed ... finished` line, so a slow
  network slows the film rather than breaking it.

  A run that keeps a web scene probes the sites at start-up (one `curl` each)
  and refuses with a sentence naming the site and the way out; a run that keeps
  only local scenes (`ANANSI_FILM_FEATURE=devtools maak gif`) needs no network
  at all.
- **Motion.**

  A motion scene records the display with `x11grab` at 30 frames a second while
  its action runs, and appends each frame to the film with a one-frame hold: the
  video plays the real motion, the GIF samples it, and a cut decides how long a
  page is shown and never how fast it moves.
- **A clip per feature.**  `--by-feature DIR` films the whole session once and
  writes one GIF per feature into DIR (at `--gif-width`, 720 for the docs), each
  with its own manifest and SHA-256.

  Every output's manifest also names the sites the film visited in a `network:`
  line and a motion scene's frame count.
- The scene table carries the new scenes and features (`web` joins the list);
  `--list` marks a scene as `still` or `motion`.

## The manual's clips

`maak doc-gifs` writes twelve clips into `resources/docs/` --
`buffers`, `config`, `context-menu`, `devtools`, `find`, `history`, `palette`,
`start`, `tabs`, `web`, `which-key` and `zoom` -- and `docs/manual.org` embeds
each where a paragraph describes something easier to show than to say: a split,
an independent buffer and the four `C-x 4` commands in one clip; the config file
and its reload; which-key; the pointer menu on a live page; find's count on a
real article; the visit tree; zoom; DevTools.

## Tasks for a release's media

| Task | What it does |
| --- | --- |
| `maak gif` | the short film, as a GIF, into `reports/demo-gif/` |
| `maak video` | the long film, as an H.264 video, into `reports/demo-gif/` |
| `maak film` | both cuts from one session |
| `maak doc-gifs` | one GIF per feature into `resources/docs/` |
| `maak reshot` | every published film: the README's video and GIF, then the manual's clips |

`maak reshot` is what a contributor (or an agent) runs when a change is one a
viewer would see, before `maak ci`, `maak release` and `maak release-publish`;
`docs/hacking.org` has the checklist and `docs/roadmap.org`'s "Taking a task"
names it.

None of the film tasks is in `maak ci`: a film needs a display, a browser and
the network, and the gate needs none of the three.

## Checks

`maak reshot` ran both sessions on a private Xvfb with the packaged CEF: 29 of
29 scenes captured, the long video (74.2 s, 9.8 MB, h264 30 fps 1280x1080) and
the short GIF (25.3 s, 2.0 MB, 960 wide, 13 scenes) written with their manifests
and checksums, then the twelve feature clips (720 wide, 3.0 MB with their
records).

`maak ci` (format, lint, docs, docs-consistency, build, tiers, the Rust and
Veritas suites, the Emacs client, the sibling suites) was green.
`--feature devtools --format gif` and `ANANSI_FILM_FEATURE=devtools maak gif`
were run and produced a two-scene, 3.9 s clip.

The window was not driven by hand: the film **is** the hand-driven check, and it
ran.

## What this costs

The film is no longer reproducible to the byte: the pages it visits are live, so
the manifest records the commit, the hash, the sites and the tools instead of a
promise.  The published media grew -- 9.8 MB of video, 2.0 MB of GIF and 3.0 MB
of clips -- and a film run needs the network unless it keeps only local scenes.

# v1.1.13 -- the pinned CEF runtime is a package the installed browser finds

This is `v1.1.13`.  It closes the last in-tree packaging blocker for 1.0: an
installed anansi ships Chromium, out of the store it was installed from, with
no cache and no network (ADR-088, M8-06, #43).

## `anansi-cef`, the distribution as a package

Both package recipes now carry the pinned CEF runtime as a package of their own
-- `cef.scm` for Guix and `cef.nix` for Nix, exposed as `packages.anansi-cef`.
It is one fixed-output source, the archive the bindings pin
(`cef_binary_158.0.6+g23f1736+chromium-158.0.8127.89_linux64_minimal.tar.bz2`,
339,902,305 bytes, SHA-256
`01yvcdlvpwsv08dy0yiyi05mlgy8qrl9grfm82cy85dwy0ncgfn0`), unpacked and arranged
into `158.0.6/cef_linux_x86_64/` exactly as `cef-dll-sys` expects to find a
distribution: `Release/` and `Resources/` side by side with the headers, the
CMake project and an `archive.json` naming the archive and its SHA-1.

CEF's own `LICENSE.txt` (BSD-3-Clause) and `CREDITS.html` install under
`share/doc/anansi-cef`.  Nothing is downloaded by a build phase and CEF's
sandbox stays at its default.

## The packages link Chromium and name it

`guix.scm` and `default.nix` take `anansi-cef` as an input and compile
`anansi-host/cef-runtime` in beside `webkit-runtime`: the packaged launcher is
the program a person installs, and a browser that ships an engine it was built
without is not that.

`CEF_PATH` is set to the store path for the build, so the bindings link the
library from there; the binaries' RUNPATH names the same directory; the
runtime's resources (locales, the `.pak` files, `icudtl.dat`, `chrome-sandbox`)
are installed beside the three binaries as links into that store path; and the
launcher's wrapper exports `ANANSI_CEF`, which is what `anansi --engines` and
`--doctor` read.

An installed `anansi --engines` now answers `chromium: available` with no
`~/.cache/anansi/cef` and no network.  `maak cef-fetch` stays for checkouts, and
`maak ci` stays browserless: `cef-runtime` is still off by default in the
workspace.

## Two new proofs

The packaging smoke asks a fourth question: after the launcher's version, the
host's version and the doctor report, `maak guix-package` and `maak nix-package`
require `anansi --engines` to report Chromium available from the installed tree,
and the flake's `checks.anansi-smoke` asks the same.

The new =maak packaged-conformance= drives the whole Chromium conformance suite
-- the scenarios, the popup and permission process trees, M6-01's
proxy/block/storage/ save-page checks, M7-03's accessibility tree, and the
packaged find script -- against the distribution the recipes built rather than a
developer's cache, with CEF's sandbox on.

Both print a named skip on a machine without their tool.

## Checks

`guix time-machine --channels=channels.scm -- build -f cef.scm` built
`anansi-cef-158.0.6`, and its store path was inspected against what
`cef-dll-sys` reads: the `158.0.6/cef_linux_x86_64` layout, its `archive.json`,
and a RUNPATH on `libcef.so` that resolves every one of its DT_NEEDED entries.

`maak guix-package` built the browser from `guix.scm` and smoked the installed
program: `anansi --version` (`anansi-core 1.1.13`), `anansi-host --version`
(`1.1.13`), `anansi --doctor`, and `anansi --engines` answering chromium
available at 158.0.6 from `/gnu/store/…-anansi-1.1.13`, with the CEF
distribution named at `/gnu/store/…-anansi-cef-158.0.6`.  `maak nix-package`
asked the same four questions of the Nix package and got the same answers.

`maak packaged-conformance` drove every Chromium suite -- the scenarios, the
popup and permission process trees, M6-01's proxy/block/storage/save-page
checks, M7-03's accessibility tree and the packaged find script -- against the
packaged distribution with the sandbox on.

`maak ci` (format, lint, docs, docs-consistency, build, tiers, the Rust and
Veritas suites, the Emacs client, the sibling suites) was green.  The window was
not driven by hand for this release: the packaging changed, not the chrome.

Two docstring lines `v1.1.12` left over sift's 96-column limit in
`core/anansi/keys.scm` are reflowed, so `maak lint` is green again, and the
Veritas run names `LC_ALL=C.UTF-8` (as `sift` already did): a Guile that cannot
install a UTF-8 locale read the emoji in `session.scm`'s echo-area assertion as
bytes, so the gate's result depended on the shell's locale.

## What is still open

M8-07 (#44, a distribution-repository recipe beyond Guix and Nix), the CI runner
image that would let the packaging and conformance jobs run rather than skip
(#28, #2), and the other platforms' CEF archives (M10, M11).

# v1.1.12 -- smoothly eased scrolling, page keys and prompt traversal keys

This is `v1.1.12`.  It makes wheel and page-key scrolling glide instead of
jump, adds `C-v` / `M-v` and `PGDN` / `PGUP` page scrolling, and completes the
prompt's list keys (ADR-087).

## Eased scrolling in the host

The host now keeps a pending scroll distance per view.  An unmodified wheel
notch adds 80 logical points instead of jumping the engine, and `view.command`
`scroll` -- the protocol's thirteenth command, with bounded `deltaX` and
`deltaY` -- adds the distance the core asks for.

On its 16 ms frame clock the host sends at most one `ScrollEvent` per view,
taking 28% of what is left and never more than 72 points in a frame; the steps
are rounded to whole points so CEF's integer wheel path loses no fraction, and
they add up exactly to the requested distance.

Trackpad gestures, which already arrive in fractional points, and modified
wheels (Ctrl-wheel zoom, Shift-wheel horizontal scroll) keep the engine's own
path.  Navigating, reloading, hiding or suspending a view drops a scroll that
belonged to the old page.

The window input queue is drained before each browser tick, so a wheel notch
takes its first step on the very next frame.

## Page keys and prompt keys

`scroll-page-down` and `scroll-page-up` are new core commands; they move the
focused page by 90% of the focused pane's height, rounded to a whole pixel, by
sending one `view.command` `scroll`.  Emacs binds `C-v` and `M-v` to them, and
`PGDN` and `PGUP` are bound in all three schemes.

In the find prompt `C-r` now opens a backward search (`find-in-page-backward`);
`S-F3` stays `find-previous` in CUA.

Prompts and completion lists accept `C-n` / `C-p`, `TAB` / `S-TAB`, `M-n` /
`M-p`, `C-g` to abort, `PGDN` / `PGUP` and `C-v` / `M-v` to page, `HOME` / `END`
and `M-<` / `M->` to jump, and `C-r` / `C-s` to walk find matches; the host maps
each scheme's spelling to a canonical `prompt.input` key value.

Prompt and menu windows carry a styled selection row and a count, and the
traditional pointer menu ignores typing and Backspace while the Emacs + Vertico
prompt filters as you type.

## Checks

The Rust workspace tests (`cargo test --workspace --locked`), the full Veritas
unit suite (49 files, 61 suites, 807 tests, 3,793 assertions), `maak docs`,
`maak docs-consistency`, `maak fmt-check` and `maak release-check` passed.

The window was not exercised by hand: the eased scrolling is proved by the host
and core tests, not by a visual check.

# v1.1.11 -- a configurable right-click context menu and Chrome DevTools through CEF

This is `v1.1.11`.  It makes the right-click context menu configurable, adds
Chromium's DevTools window, and regenerates the README demo GIF with both
(ADR-085, ADR-086).

## Context menu: traditional by default, or Emacs + Vertico

The configuration gains a `context-menu` row with the choices `traditional` and
`emacs`; a file that leaves it out gets `traditional`.

A right click now opens a traditional menu at the pointer by default: the menu
is anchored at the click, the row under the mouse is selected as the pointer
moves, and a click runs that row.  The arrows, Return and ESC still work, and
typed text or Backspace does not change the selection.

With `(anansi! 'context-menu 'emacs)` a right click opens the existing Emacs +
Vertico bottom prompt instead, where typing narrows the rows and hover input is
ignored.  `M-x context-menu` is always the ordinary prompt.

The prompt gains an optional `menu` presentation and frame anchor; the schema
and host require an anchor for a menu prompt and refuse an anchor on an ordinary
prompt.

The window places the overlay at the anchor (clamped inside the page area),
keeps it there across hover republishes, and reports pointer motion as
`prompt.input` kind `hover` for menu prompts only; the core selects that row.
The `context-menu` face class styles the menu.

Veritas tests cover the setting, prompt event, traditional pointer menu with
hover and emacs mode; host tests cover the anchor rule and hover gating, schema
fixtures pin valid anchored-menu and hover lines with both anchor refusals, and
the real-window input test hovers and clicks a menu row.

## Chrome DevTools through CEF

Chromium's devtools row is no longer a refusal: the adapter reports `Devtools`
as `yes`, and `open_devtools` calls `CefBrowserHost::ShowDevTools` for the
view's browser and pumps CEF's external message loop until `HasDevTools` reports
the native DevTools window.

`M-x devtools` now opens Chrome's DevTools for the focused page on Chromium as
it already did WebKit's inspector.  `cef-probe` requires the capability and
opens DevTools; `cef_capture` opens it through the host's
`view.command devtools` and requires success.

Section 3.6's matrix, manual, design and quality notes now record `yes`.

## The README demo GIF

`resources/anansi-demo.gif` was regenerated with the real Chromium window: 24
scenes, 42.3 seconds, 1,531,139 bytes (SHA-256
`eb7a90533bdb59068a7263b3465b4cf9a0b26fe4602c09c62a9c0b81dec3e958`).

It adds scene 7 (a traditional right-click menu at the pointer with Reload
selected), scene 21 (the same right click after the config flips `context-menu`
to `emacs`, showing the Vertico bottom prompt) and scene 23–24 (`M-x devtools`
opening and showing the native Chrome DevTools window).

The manifest and sha256 beside it are regenerated.

## Checks

`maak ci` passed in the pinned Guix shell: formatting, clippy, the docs gate (94
commands, 371 public exports), the docs-consistency gate (59 documents, 44 ADR
records), the Rust workspace tests, the core's Veritas suite (61 suites, 798
tests, 3,707 assertions) and the sibling suites (106 checks).

The Emacs client byte-compiles and its 10 ERT tests pass, and `cef_capture` ran
against the pinned CEF 158.0.6 under Xvfb: save-page wrote a PDF and a BMP,
DevTools opened, accessibility carried the page's heading and the permission was
accepted.

# v1.1.10 -- the windowed WebKit session measured: first frame, input to paint and one call's round trip (#48)

This is `v1.1.10`.  It settles issue #48, the follow-up ADR-080 left: the
windowed native shape (the WebKit widget hosted in the chrome window and driven
over the engine-control wire) now has its own measurement, artifact and budget
suite beside the off-screen adapter's.

## What is measured

`host/crates/chrome/examples/webkit_native_bench.rs` hosts the real
`ChromeWindow` -- the same window `anansi-window --engine webkit` opens -- with
a 1280×720 page pane and a private Xvfb display it re-executes itself under.

It loads `data:` pages (no network) and reads pixels with Xlib's `XGetImage` and
`XGetPixel` loaded at run time, then writes `reports/bench/webkit-native.json`:

- `webkit-native.first-frame` (20 samples): a fresh view attached, shown in the
  pane and navigated, to the first painted red pixel.
- `webkit-native.input-to-paint` (20 samples): typed text sent through the
  engine-control wire's `text` call to a page whose `input` handler flips the
  body from red to blue, to the painted blue pixel.

  Every typed input must reach the page (the field's value and an input counter
  are checked), so a fast number cannot come from a page that ignored the text.
- `webkit-native.call-round-trip` (30 samples): one `evaluate` across the wire and
  back, including the window's 4 ms poll.

The run on 2026-12-17 (Void Linux, x86_64, WebKitGTK 2.50.3, release build in the
pinned Guix shell):

| Scenario | p50 ms | p95 ms | p99 ms | ceiling ms |
| --- | --- | --- | --- | --- |
| `webkit-native.first-frame` | 218.9 | 251.3 | 270.4 | 1000 |
| `webkit-native.input-to-paint` | 30.4 | 32.4 | 32.5 | 160 |
| `webkit-native.call-round-trip` | 6.2 | 6.4 | 6.5 | 40 |

Across seven release runs on the same tree, p95 stayed within 32.4–37.3 ms for
input to paint and 6.4–7.2 ms for one call's round trip; the first frame's p95
was 251.3–281.5 ms in six runs and 578.0 ms in one run while the host was busy,
which is why its ceiling is 1000 ms rather than a tighter number.  The question
#48 asked -- whether the windowed shape's latency is measurable and stays in the
same range ADR-080 claimed -- is answered yes: input to paint is p95 32.4 ms.

That sample starts at the wire's `text` call; the off-screen
`webkit.input-to-frame` p95 of 66.1 ms also includes the host's 16 ms frame
clock, so the like-for-like comparison is about 48 ms against 66.1 ms and the
windowed shape is still faster.

One call across the wire is p95 6.4 ms (the 4 ms poll plus the pipe and GTK
answer).

## The gate, and where it runs

`config/budgets.scm` gains `webkit-native-scenarios`, a separate list with one
ceiling per path (1000 / 160 / 40 ms): the native shape is measured through a
different artifact and gets its own rows rather than hiding in the off-screen
suite.

`scripts/budget-gate.scm` gains `--webkit-native` (defaults to
`reports/bench/webkit-native.json`, maps `webkit-native.<path>` to the artifact
with hyphens as underscores, and keeps the same 10% tolerance and `UNMEASURED`
failure rule); `maak budget-seed` seeds the third suite too;
`host/crates/anansi-host/tests/budget.rs` proves the pass, the 1.11x regression
naming the scenario, the `UNMEASURED` failure and the seeded coverage on every
`maak ci`.

`maak bench-webkit-native` builds `anansi-window` and the example in release
with `anansi-chrome/webkit-runtime`, runs the harness and then the gate.

The CI WebKit budgets job now runs `maak-bench-webkit` and
`maak-bench-webkit-native`; a machine without WebKitGTK development files, with
no display and no `xvfb-run`, or without `Xvfb` or Xlib prints a named skip,
writes no artifact and compares no budget (the task itself prints a named skip
when the development files are absent).

## Named limits

The artifact's gap list keeps what the numbers do not cover: GTK's own
frame-clock timestamp (the bench polls pixels with a sub-millisecond `XGetImage`
round trip instead), the core's keymap and command routing (the bench sends
`text` straight to the engine), fractional scale and multiple monitors, and
network access (every page is a `data:` URL).

The input-to-paint sample starts at the wire call, so the core's routing is not
in that number; adding the host's 16 ms tick gives the host-to-paint part.

## Documentation and gates

`docs/quality.org` Section 7.5 has the scenario table, the measured numbers and
the skip rule; ADR-080's latency paragraph records the measurement (confirming
"tens of milliseconds"), ADR-072 notes the second WebKit suite; the manual,
README and roadmap describe the task.

`maak ci`, `maak docs-consistency`, `maak bench-webkit-native` and the budget
tests pass on this tree.

# v1.1.9 -- the editor client's first slice and M7-04: a two-pass input method, scaled pages, monitors and bidi

This is `v1.1.9`.  It pulls forward the first slice of M13 (#22, ADR-049): the
core now serves an editor client on a socket of its own, and an Emacs client in
`editors/emacs/` reads the running session's state and runs its commands by name
(ADR-083).

The page stays in anansi's window and keeps its keys; the client is a remote
control, not a second browser.

It also settles M7-04 (#11, ADR-084), the last open task in M7: the window
consults the core's compiled keymap before its input method, WebKit draws the
pre-edit and inserts the commit through a page-owned input method context, the
window reports its display's scale and monitors so pages render at device
pixels, and a bidi fixture is laid out by the WebKit probe.

## The core's editor client endpoint

The core serves an opt-in client endpoint on `client.sock` beside the host's
socket in the runtime directory, mode `0600`, behind the new `client` config row
(or `ANANSI_CLIENT`).

The launcher mints a token for it and passes the socket path and token as
`ANANSI_CLIENT_SOCKET` and `ANANSI_CLIENT_TOKEN`; the core publishes the token
mode `0600` as `client.token` beside the socket so a same-user editor process
can read it.

The wire has its own protocol version (1, separate from the host/core socket's),
so an old client and a new core disagree by name instead of misreading a field.

The handshake is `client.hello` carrying the token and protocol version,
answered by `client.hello-ack` with the core's name and version; a wrong token
or a different version is refused by closing the connection without an answer.

The four methods are a projection, never an API: `client.state` answers the
workspace and its tabs (with depth and lifecycle), the buffers, the focused
frame's windows and rectangles, the mode line spans, the echo rows and the open
prompt; `client.registry` answers every interactive command with its docstring,
argument names and interactive kinds plus the current keymap's bindings and
prefixes; `client.search` ranks the visit tree, bookmarks and buffers with the
prompt's orderless matcher and answers rows carrying their id, source, title,
detail, annotation and URL; and `client.command` runs a command name through the
same `call-interactively` a keypress reaches, refusing `needs-arguments` (unless
the client passes them), `unknown-command`, `command-error` and `unknown-method`
by name.

Two projections are pushed back to a connected client after a change,
`client.state` and `client.registry`.  Each is coalescible: a client has one
pending slot per projection and a newer snapshot replaces an unwritten older
one, never queueing, so a client that stops reading loses intermediate states
and never delays the browser.

Answers to requests are reliable and are not coalesced.  The socket's threads
only read and write; every request is answered by the event loop that owns the
session, and the loop's maintenance interval drops to one millisecond while a
client is attached.

## The Emacs client and `maak emacs`

`editors/emacs/anansi-client.el` is the transport (discovery of the socket and
token, the handshake, request ids, reconnect and the two projections) and
`editors/emacs/anansi.el` adds the commands: `anansi-session` mirrors the state in
a buffer, `anansi-open` opens a URL, `anansi-run-command` offers `completing-read`
over the live registry and prompts for the command's arguments, `anansi-next-tab`
and `anansi-previous-tab` switch tabs, `anansi-tabs-outline` writes the tab tree
as an Org outline, `anansi-insert-org-link` inserts (and `anansi-org-store-link`
stores) an Org link to the focused page, and `anansi-search` with
`anansi-search-history` and `anansi-search-bookmarks` searches through
`client.search`.  The transport uses no core API and no page text.

The new `maak emacs` byte-compiles the client into a temporary directory with
warnings treated as errors and runs its ERT suite against an in-Emacs protocol
double that speaks the handshake, the four methods, the refusals and the coalesced
state event; the suite needs no Guile core, no browser and no display.  =maak
emacs= runs in `maak ci` and prints a named skip when there is no `emacs` on PATH.

## Tests and docs

`core/tests/veritas/unit/client.scm` drives a real socket and session: the
socket and token file are mode 0600, a wrong token and a wrong protocol are
refused, the handshake agrees to version 1, `client.state`, `client.registry`,
`client.command` and `client.search` answer as described, the refusals carry
their kinds, a command's change arrives as a coalesced `client.state` event, and
a client that never reads does not make the drain wait.

The launcher's tests assert that the child command carries the client socket and
token.

ADR-083 records the endpoint's shape and ADR-049 becomes accepted; the manual (a
new *The editor client* section and the settings and env rows), security,
quality, roadmap, README, glossary and repository layout record the change.

## M7-04: two-pass composition, scaled pages, monitors and bidi

The window attaches a `GtkIMContext` again, and the core's compiled map is
consulted before it (ADR-084).

The host sends the chords `Router::claimed_next` claims at the current prefix
with every window state (`KeyClaims`); the window keeps only that set, filters
its `GtkIMMulticontext` by hand inside the key controller, cancels a composition
on a claimed key and passes the key to the host, and treats GTK's ordinary
commit of a key's own character as the key and text it always was.

WebKit's page owns the pre-edit drawing and the commit insertion through a
`WebKitInputMethodContext` installed on every `WebKitWebView`; the probe proves
a pre-edit changes a focused field's pixels and its commit fills it, and a
pane-hosted view commits an IME event across the engine-control wire.

The window writes `display <json>` after `ready` and on changes: the scale of
its `GdkSurface` (fractional on Wayland) and each `GdkMonitor`'s geometry, scale
and primary mark.  The host attaches, re-rects and presents every view at that
scale, and a scale change re-tells each engine with `set_view_rect`.

Off-screen WebKit renders at device pixels (widget sized
`device_size(rect, scale)`, page zoomed by the scale), so the snapshot is not
resampled and a fractional scale is sharp; a pane-hosted widget is scaled by
GTK.

An `anansi_chrome::display` monitor model picks the monitor a rectangle is
mostly on.  `resources/fixtures/bidi.html` is the bidi fixture the WebKit probe
lays out (computed directions, visual order, and a composition committed into an
RTL field).

Verified: the client Veritas spec (9 tests, 41 assertions) and `maak emacs` (10
ERT tests) pass; `cargo test` for the launcher's updated plan; =maak
docs-consistency= is clean.

For M7-04: `host/crates/chrome/tests/windowed.rs` (X11/XTest dead key,
claimed-key cancellation, commit and ordinary typing),
`host/crates/chrome/tests/wayland_ime.rs` (headless `labwc` and `wtype`),
`host/crates/chrome/tests/monitors.rs` (`GDK_SCALE=2`), `native_engine` (a
pane-hosted IME commit), the WebKit probe's pre-edit, crisp-line and bidi
checks, the router `claimed_next` and monitor-model unit tests, =cargo clippy -D
warnings= with and without `webkit-runtime`, `maak docs` and
`maak docs-consistency`; `manifest.scm` names `libxtst` so the X11 input proof
runs in the pinned shell.

# v1.1.8 -- M7-03's accessibility export, the experimental Servo engine and engine build presets

This is `v1.1.8`.  It closes M7-03 (#10): Chromium's page accessibility tree is
now exported by the CEF adapter, and the chrome's smoke test walks the
accessibility bus the way a real screen reader does (ADR-081).

It also starts M12 (#21) as an opt-in experiment: the experimental Servo
adapter, marked experimental everywhere and never a release gate (ADR-082), and
one-word engine build presets.

## Chromium's page tree is CEF's accessibility handler

The adapter's render handler returns CEF's accessibility handler for each view,
and `on_before_command_line_processing` appends `--force-renderer-accessibility`
so a windowless renderer builds the tree with no screen reader present.

`on_accessibility_tree_change` turns CEF's `CefValue` into JSON and applies
Chromium's `AXTreeUpdate` stream to a per-view `Accessibility`: the main frame's
tree is the one whose `tree_data` names no `parent_tree_id` (a navigation gives
the new document a tree id of its own), iframe trees are kept by their
`ax_tree_id`, and `node_id_to_clear`, `root_id` and the node list are applied in
order.

Each node keeps its role, name, description and child ids.

`Engine::accessibility_tree` pumps the message loop briefly and exports the tree
as JSON with `role`, `name`, `description` and `children`, naming
`source: "cef-ax"` and `engine: "chromium"`, capped at 1,200 nodes and depth 40
with `truncated` when it stops; a page with no tree yet is a refusal sentence,
never an empty export.

Section 3.6's accessibility row and `EngineCapability::AccessibilityTree` are
`yes` for Chromium, with the real-browser check as evidence, and
`anansi --capabilities` prints it.

## Real-browser and host checks

The new `host/crates/engine-chromium-cef/tests/m7_03.rs` (run by
`maak conformance-chromium`) loads a page with a heading, a link and a button
and requires each in `Engine::accessibility_tree` by role and name, the export
to name `cef-ax`/`chromium` and not be truncated, and a second navigation to
replace the first page's tree.

`host/crates/engine-chromium-cef/src/bin/cef-probe.rs` requires the local page's
heading by role and name, and `host/crates/anansi-host/tests/cef_capture.rs` now
requires `view.command accessibility-tree` through the host to carry the page's
heading (it used to assert the capability-missing refusal; devtools is the one
operation left refusing by name).

## The screen-reader run

`host/crates/chrome/tests/native.rs` now also walks the accessibility bus the
way an assistive technology does -- `org.a11y.Bus.GetAddress` on the session
bus, the accessibility bus, the registry's applications, this process's own root
— and requires the `tab list` named `Tabs` with its two `tab` nodes (`Selected`
and `Expanded` states included), the `status` mode line, the echoed `alert` and
the `Prompt rows` list with its selected list item.

The walk runs on a worker thread while the main thread pumps the GLib main
context, which serves this process's accessible objects.

A session with no session bus, no accessibility bus service or an unreachable
advertised address prints a named skip and passes; a run under
`dbus-run-session` read 26 nodes and passed.

## The experimental Servo adapter (M12, #21, ADR-082)

`host/crates/engine-servo` (`anansi-engine-servo`) implements the view contract
for `libservo` 0.9 behind an off-by-default `servo-runtime` feature, pinning
`servo = "=0.9.0"` with `default-features = false` and only `aws-lc-rs`,
`bundled`, `js_jit` and `harfrust`.

One `Servo` per process and one `WebView` per view render on a
`SoftwareRenderingContext` at the view's device size; a frame is `paint` +
`read_to_image` converted from straight RGBA to the contract's premultiplied
BGRA, and `save_screenshot` writes a 24-bit BMP.

Navigate, reload, URL/title/load events (a `WebViewDelegate`), `evaluate`, zoom,
resize/HiDPI scale, pointer/wheel/key/composition input and committed text (as
an input-method commit) work; the WebView's own initial `about:blank` load
settles in `attach` so the core's first navigation is not lost.

Section 3.6's Servo column and the adapter's audit are honest about every gap:
`stop`, `find`, a document-start preload, request rules, downloads, permissions,
per-view cookies/storage/proxy, devtools, the accessibility tree and inject CSS
(libservo 0.9 has no `document.adoptedStyleSheets`) are named refusals, and
there is no print-to-PDF.

The adapter is marked `experimental: true` in `--engines` and in a new `servo`
object of `--doctor` (with its pin and absence reason), the host prints one
sentence on the first session that uses Servo, and the CI Servo job is
`continue-on-error: true`: Servo is never a release gate.

`maak servo-probe` built real `libservo` 0.9 and passed every check (attach,
load started/finished, title, URL, evaluate, zoom, a multi-colour frame, a typed
key, committed text, a click, a screenshot BMP, and the stop/preload refusals)
on a displayless machine.

`anansi-store` moves to `rusqlite` 0.38 so `servo-net` and the index share one
`libsqlite3-sys` (Cargo forbids two crates that both link `sqlite3`).

## Engine build presets

`anansi-host` names one feature preset per engine -- `chromium` (`cef-runtime`),
`webkit` (`webkit-runtime`), `servo` (`servo-runtime`) and `all-engines` -- so a
build that carries only CEF, only WebKit, only the experimental Servo or all
three is one feature; the default and `maak ci` still link no engine.

The new `maak build-chromium`, `build-webkit`, `build-servo` and
`build-all-engines` tasks build the workspace with each preset and name a
missing prerequisite (a CEF cache root, `webkitgtk-6.0.pc`) before cargo starts;
`maak servo` and `maak servo-probe` drive the experimental engine through the
pipeline and its probe.

## Docs and checks

ADR-081 records the Chromium accessibility decision and its rejected
alternatives (a CDP endpoint, AT-SPI for Chromium, exporting the update stream
verbatim, a DOM synthesis); ADR-082 records the experimental Servo adapter, its
opt-in feature, the engine presets and its exit ramp.

The architecture matrix (whose Servo column `maak docs-consistency` now checks
against the adapter's audit) and prose, manual Accessibility, Inspector, engine
and task sections, quality notes, host, security, design, roadmap, README and
`docs/adr/README.org` record the changes.

Verified: `m7_03`, `cef-probe` and `cef_capture` pass against the pinned CEF
158.0.6; the screen-reader walk passes under `dbus-run-session` and skips by
name without a bus; `maak servo-probe` passes every check against real
`libservo` 0.9 without a display; the feature presets compile (`chromium` and
`servo` checked here; `webkit` and `all-engines` need this machine's missing
`webkitgtk-6.0.pc`); clippy `-D warnings` and rustfmt are clean with and without
`servo-runtime`; =maak docs-consistency= is clean; `maak ci` and
`maak conformance-chromium` are green.

# v1.1.7 -- Chromium's permission requests reach the core (M6-01c, #30)

This is `v1.1.7`.  It closes M6-01c (#30): Chromium's permission handler now
asks the core instead of silently denying, and the core's stored decision or
fresh prompt answer goes back to the requesting view and origin.

## The protocol and core path

`view.permission-request` (host to core, reliable) carries `view`, `origin` and
`kind`; `view.permission-decision` (core to host, reliable) carries `view`,
`origin`, `kind` and `verdict`.

The schema, valid and invalid fixtures and the policy fixture were updated
first, and IPC, view, mock, chrome wire and host translate both events without
an engine branch.

The core canonicalises the origin, checks the privacy store, answers a
remembered `once`, `session` or `always` decision directly, or opens the
duration prompt for that view.

A pending-prompt marker means closing or replacing the prompt sends a deny
instead of leaving the page's callback waiting, and choosing a row clears the
marker before sending its verdict.  A stored decision is answered without a new
prompt.

## Chromium and the host

The CEF adapter installs `PermissionHandler`: `on_show_permission_prompt` and
`on_request_media_access_permission` hold CEF's callback, map the mask to the
protocol kinds, canonicalise the origin and queue
`ViewEvent::PermissionRequest`; `apply_permission` resolves every kind of a
multi-kind prompt (one deny denies the request) and answers the matching
callback.

Unknown masks and non-http origins are denied deterministically, pending
callbacks are denied or cancelled on destroy and drop, and CEF's own content
setting is reset before the next visit or reload so every visit goes through the
core's store.

Section 3.6's permissions row and `EngineCapability::Permissions` are `yes`,
with evidence and a unit test, and `anansi --capabilities` prints the row.

## Real-browser and process-tree checks

`host/crates/engine-chromium-cef/tests/m6_01.rs` drives a real page asking for
geolocation through a real Chromium: the first visit is denied and a second
visit to the same origin is granted and prompts again.

The new `host/crates/anansi-host/tests/cef_permission.rs` starts two real
launcher, host, CEF and Guile sessions against a seeded `privacy.scm` with an
`always` denial: both visits report denial to the local server, both transcripts
show `view.permission-request ... (deny)` with no prompt, and `cef_capture` now
accepts the permission command.

`maak conformance-chromium` runs the new check beside the existing ones.

## Docs and checks

The manual's Privacy section says what the browser asks, what is remembered and
where the record lives; architecture, host, design, quality, roadmap, README and
ADR-053 state the closed gap and the handoff.

The core's M-6-01 tests, the `cef_capture`, `cef_permission` and `m6_01`
real-browser checks, and the capabilities audit pass; `maak ci` and
`maak conformance-chromium` are green.

# v1.1.6 -- a pane-hosted WebKit view exports its own accessibility tree

This is `v1.1.6`.  It closes ADR-080's last named gap (#45): in a windowed
WebKit session `M-x accessibility-tree` now answers for a pane-hosted view, and
two views in a split return their own pages.

## Each pane's wrapper carries the view's accessible name

A pane-hosted view has no window of its own, so its `gtk::Fixed` wrapper in the
chrome window's page area is now an accessible group: `AccessibleRole::Group`
with `Property::Label` `anansi webkit view <n>`.  Off-screen the view's window
keeps that same title.

`WebKitEngine::accessibility_tree` no longer refuses in pane mode; it validates
the view and runs the same AT-SPI walk, and `a11y.rs` searches this
application's accessible tree for the per-view name -- a window off-screen, or
the labelled pane wrapper in the chrome window -- before taking the WebKit
subtree beneath it.

Attaching, moving, hiding, resizing and destroying a view now acts on the
wrapper so the WebView follows it, and the walk's depth cap rises to 12 for the
chrome window's widget tree.

A failed `org.a11y.Bus.GetAddress` call names the missing accessibility bus
service, and the errors say "view accessible" rather than "window" where either
shape can answer.

## The native session checks a split

`host/crates/chrome/tests/native_engine.rs` now attaches a second view beside
the first, loads a blue page with `second heading` next to the red =first
heading= page, and polls each view's `accessibility_tree` export.

It requires both exports to name `at-spi`, not be truncated, carry their own
page's heading and never the other's.  The test skips by name when the session
has no accessibility bus (the child does not inherit `NO_AT_BRIDGE`; a
`dbus-run-session` is enough), while a missing view or page fails.

A run under `dbus-run-session` passed with real AT-SPI trees, and a run with an
invalid session bus printed the named skip and passed.

## Docs and checks

ADR-080's limitation paragraph now describes the labelled pane group and the
split check; ADR-064 and ADR-067 have update notes, and the manual, architecture
Section 3.6 row and prose, design, host, quality, roadmap, README, hacking
guide, capabilities evidence and `maak conformance-webkit` description state the
closed gap.

Verified: `native_engine` passes with and without an accessibility bus; clippy
`D warnings` and rustfmt are clean for `anansi-engine-webkit` and
`anansi-chrome` with and without `webkit-runtime`; `maak lint`,
`maak fmt-check`, `maak docs` (94 commands, 371 public exports),
`maak docs-consistency` (53 documents, 38 ADR records) and `maak release-check`
(1.1.6 in `Cargo.toml`, `Cargo.lock`, `core/anansi/api.scm`, `guix.scm`,
`default.nix` and this entry) are clean.

# v1.1.5 -- the docs consistency gate and chrome golden images

This is `v1.1.5`.  Two gates close risks #27 named: the documentation is now
checked against the live modules and the tree on every `maak docs-consistency`
(part of `maak ci`), and the chrome's fixed states are pinned as golden images
drawn by the real window on a private Xvfb and compared in
`cargo test --workspace` (#46, #49).

## The documentation reads the tree

`scripts/docs-consistency.scm` walks README.org, the docs chapters and the ADR
records and compares what they say with the live `(config key-specs)` and
`(anansi keys)` modules and the files on disk: every Org file link, ADR number
against the records and numbering gaps, numbered Section reference, inline tree
path, the repository layout example, every `maak` task, every `ANANSI_*`
variable, the manual's settings and default values, its key tables, the Section
3.6 capability matrix cells against the adapters' audits, and each ADR's
heading, Status/Date/Milestone header and index row.

History (`docs/release-notes.org`) and two named intentional exceptions
(`host/cef` and `maak emacs`) are excluded, and the script exits 0 clean, 1 with
findings and 2 for a usage error.  `maak docs-consistency` is a `maak ci` step,
and the hacking guide and quality chapter name it.

`core/tests/veritas/unit/docs-consistency.scm` adds 19 fixture tests (37
assertions) for each finding kind, the clean pass and the usage error.  The
first run fixed the Section 3.6 cells to start with their answer, dropped a
stale `host/cef/` layout row, and updated the gate tables.

## The chrome's fixed states have golden images

`host/crates/chrome/tests/golden.rs` is a display-backed test with its own
`main`: it copies itself and stages the real `anansi-window` program in a
private temporary directory, starts its own Xvfb, renders fixed chrome states
and compares crops of each named region against committed PNGs under
`host/crates/chrome/tests/golden/`.

The states are a full browser window with three tabs (one active, one pinned,
one crashed), a mode line with all six span roles, an echo row and the which-key
panel in the default dark theme and in the light theme with an error echoed; the
M-x palette with ten rows and one selected; and the vertical-left tab strip.

Tolerance is 8 per colour channel and at most 0.1% of a region's pixels; the
crop rectangles, tolerance and state builders live together in
`tests/golden.rs`.  A mismatch names the state, region, differing count and
first differing pixel.

The test runs in `cargo test --workspace` (`maak unit` and `maak ci`), skips by
name without ImageMagick or Xvfb, and skips by name when the display's monospace
font is not the family recorded in `tests/golden/font.txt`.
`ANANSI_UPDATE_GOLDEN=1` rewrites the goldens and font record;
`tests/golden/README.org` names the states, regions and command.

`docs/quality.org` Section 9 and #27's visual-regression row link the check.

## Docs, tests and checks

- `docs/quality.org` Section 9 names the docs-consistency gate and the
golden-image check; `docs/repository.org` and `docs/architecture.org` reflect
the layout and the Section 3.6 cells.
- `maak docs-consistency`: 53 documents and 38 ADR records, clean;
`core/tests/veritas/unit/docs-consistency.scm`: 19 tests and 37 assertions
pass; `maak docs`: 94 commands and 371 public exports.
- `cargo test --locked -p anansi-chrome --test golden`: 12 regions across 4
states pass; clippy `-D warnings` and rustfmt clean.
- `maak release-check` agrees that 1.1.5 is in `Cargo.toml`, `Cargo.lock`,
`core/anansi/api.scm`, `guix.scm`, `default.nix` and this entry.

# v1.1.4 -- independent tabs and buffers, a highlighted split, and a longer film

This is `v1.1.4`.  Tabs and buffers are independent now: a split can hold two
buffers that navigate on their own, navigating away from a shared buffer forks a
new one for the focused pane, three commands under the new `C-x 4` prefix give a
pane a buffer of its own, and the window marks a split whose panes show
different pages with the gold accent border.

The demo film is re-shot with the new behaviour and expanded to twenty scenes.

## A split's buffer is a choice

The new `split-buffer` config row has two values.  `same`, the default, is
Emacs's `C-x 2`: the new pane shows the focused pane's buffer and both views
draw one page.

`independent` clones the focused pane's buffer into a fresh buffer id -- same
page, engine, modes and visit cursor -- so navigating one pane never moves the
other.  `(anansi! 'split-buffer 'independent)` takes effect on the next split,
and a reload writes it.

## Navigating away forks a new buffer

When the focused pane shares its buffer with another pane or tab and a
navigation would take it to a different page -- `open`, `M-x open-url`, `H`
(back), `L` (forward) or the start page -- the core forks a new buffer for the
focused pane first.

The panes and tabs that shared the old buffer keep the page they were reading,
and the focused pane's navigation is recorded as a child of the cloned buffer's
visit.  A navigation to the page already showing (a re-open or a retry) keeps
the shared buffer, as reload does.

## Three commands under C-x 4

`new-buffer` (`C-x 4 n`) gives the focused window a fresh buffer on the start
page; `open-url-new-buffer` (`C-x 4 f`, and a URL argument in `M-x`) opens a URL
in a new buffer here; and `switch-buffer-here` (`C-x 4 b`) opens a prompt over
every buffer any tab shows and points the focused pane at the chosen one without
activating its tab or moving focus to another pane.

The existing `switch-buffer` (`C-x b`) still goes to the pane that already shows
a buffer.  The buffer prompts now show a buffer's readable address
(`anansi:start`) rather than its data document.

The emacs keymap gains the `C-x 4` prefix, and
`protocol/fixtures/keys-emacs.json` and `policy.json` were regenerated with it.

## The window highlights different pages

`view.show` gained an optional `buffer` field naming the buffer a pane shows (an
additive change within window-state version 1, recorded in the state-line
fixture and the port contract).

The window keeps the buffer id per view and strokes the pane border with the
warm accent when two visible panes name different buffers -- thicker on the
focused pane -- keeping the neutral focus ring when they share one page.  A
state without the field draws as it always did.

## A longer film

`scripts/demo-gif.scm` is expanded from twelve scenes to twenty: the `C-x 4`
which-key panel, the M-x palette narrowed to the three new commands, a split of
one buffer followed by a navigation that forks it (showing the gold accent), a
focus move, `new-buffer`, the `switch-buffer-here` prompt and a buffer from
another tab, `open-url-new-buffer`, zoom, the visit tree, find in page, the
config edited and reloaded (light theme, strip left), and the second tab's
independent panes kept across the switch.

The manifest now lists every scene by name and duration, and
`resources/anansi-demo.gif` is re-shot with Chromium.

## Docs, tests and checks

- `docs/manual.org` documents the independent buffers, the `split-buffer` row,
  the `C-x 4` commands and the highlight; `docs/core.org`, `docs/design.org` and
  the port contract are updated, and `docs/api.org` was regenerated.
- The session spec covers the fork on navigation, the same-URL case, an
  independent split, `new-buffer`, `open-url-new-buffer` and `switch-buffer-here`;
  the keys, api and config specs name the new prefix, commands and row.
- `maak docs`: the gate read 94 commands and 371 public exports, found every
  command named in `docs/manual.org`, and `docs/api.org` equals the live module.
- Every Veritas unit test file is green (47 files, 59 suites, 759 tests and 3,548
  assertions), including the new session tests and the regenerated key and policy
  fixtures.
- `cargo test --workspace --locked` (including the chrome's split-content test
  and the state-line fixture), `sift format --check`, `sift lint --severity
  warning` and `scripts/portability-lint.scm` are green.
- `maak release-check` agrees that 1.1.4 is in `Cargo.toml`, `Cargo.lock`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and this entry.

# v1.1.3 -- the C-x 8 character and emoji pickers

This is `v1.1.3`.  Emacs's `C-x 8` prefix is where a person types a character
the keyboard has no key for; anansi now has the same prefix with two pickers
behind it: `C-x 8 RET` is `insert-char` and `C-x 8 e` is `insert-emoji`.

Both open one prompt, both are reachable from `M-x` by name, and choosing a row
inserts its glyph at the caret of the focused page's editable field.

## The character picker

`insert-char` searches a curated table of 327 characters -- accented Latin
letters and ligatures, dashes, quotations and punctuation, invisible spaces and
combining marks, currency, mathematical operators, arrows, the Greek alphabet,
fractions, box drawing and geometric shapes and common symbols -- by name, alias
or code point.

It also reads a code point typed by hand: plain hex such as `2014` or `e9`,
`#x2014`, `0x2014`, `U+2014` or the decimal `#d8212`.  A code point outside the
table is offered by its label (for example `U+4E2D` as `中`) and inserts that
scalar value, so any printable Unicode character is one prompt away.

A row shows the glyph and name, its group and alias words in the detail, its
code-point label in the annotation and all of it in the preview.

## The emoji picker

`insert-emoji` searches a curated table of 409 emoji grouped the way a person
thinks of them -- smileys and emotion, gestures and people, animals and nature,
food and drink, travel and places, activities, objects, symbols, and flags and
celebration.

A query matches the emoji's name, group, alias words or code points in any
order, so `grin`, `heart love` and `U+1F600` each find the rows a person means;
the row shows the emoji and name, its group and aliases, and its code points.

The picker's prompt shows fifteen rows at a time and scrolls as the selection
moves, like `M-x`.

## Inserting at the page's caret

The core sends one `view.command evaluate` script per insertion.

The script looks at `document.activeElement`: a text-like input or a textarea is
edited through `setRangeText` at its selection, a `contenteditable` element
through the current Selection range (or the end when the selection is
elsewhere), and the page's `input` (and, for a field, `change`) events are
dispatched so a framework's model sees the edit.

The text travels as a JSON string literal, so a quote or a control character
cannot end the script; the script answers `inserted` or `no-editable`.  A page
with no focused editable element refuses by name and leaves the picker prompt
open for another try.

`session-evaluate!` gained a purpose sentence so a password script and an insert
script each name which script the page could not run.

## Docs, keys and fixtures

The manual gained a **Characters and emoji** section and the two commands in its
navigation and completion tables; `docs/api.org` was regenerated from the live
module; the emacs snapshot gains `C-x 8 RET` and `C-x 8 e` with the `C-x 8`
prefix, and `protocol/fixtures/keys-emacs.json`, `protocol/fixtures/policy.json`
and the host snapshot test were regenerated with it.

## Checks

- `maak docs`: the gate read 91 commands and 367 public exports, found every
  command named in `docs/manual.org`, and `docs/api.org` equals the live module.
- Every Veritas unit test file is green, including the new `characters` spec (6
  tests, 38 assertions) and the session file's 10 suites, 229 tests and 1,185
  assertions.
- `cargo test -p anansi-input --locked` (21 tests) and `cargo test -p
  anansi-host --locked --lib` (141 tests) are green with the regenerated
  fixtures.
- `sift format --check`, `sift lint --severity warning` and
  `scripts/portability-lint.scm` are clean.
- `maak release-check` agrees that 1.1.3 is in `Cargo.toml`, `Cargo.lock`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and this entry.

# v1.1.2 -- more UI presets, consult keys under M-s, and appearance commands

This is `v1.1.2`.  Three threads of the chrome's everyday use are finished in one
release: more shapes to switch the browser into, a more Emacs-shaped `emacs`
keymap with the completion stack under its own prefix, and commands that change
the frosted glass and the rows beside it without editing a file.

## Ten UI presets

`(anansi preset)` ships ten presets now instead of three: the original `emacs`,
`chrome` and `vi`; each with a `-glass` variant (the same shape with frosted
surfaces, blur 12 and opacity 85) and a `-vertical` variant (the same shape with
the tab strip down the left at 20 columns); and `minimal` (CUA keys, the browser
interface, no strip, no hints, no glass).

The `ui-preset` config row's closed set, the manual's table and the prompt all
name the ten, `M-x ui-preset` shows twelve rows at a time so a mode's own preset
is visible beside them, and every variant is a plain bundle of the same
inventory rows, so it overrides and reloads exactly as the three did.

## The Emacs keymap and the M-s consult prefix

`C-x C-f` stays `open`; the emacs scheme gains the two habits Emacs users reach
for -- `C-x b` for `switch-buffer` and `C-x C-s` for `save-page` -- and gives
the search prefix its Emacs meaning.

`M-s l` opens `consult-open`: one consult prompt over the buffers, bookmarks,
history and finished downloads, the places a person opens, without the command
source.

`M-s r` opens `consult-search`, the interactive half: every character narrows
all five consult sources and a non-empty query adds one row that searches the
web for it on the engine the `search-engine` row names.

The compiled snapshot's prefixes gain `M-s`, and
`protocol/fixtures/keys-emacs.json` and `protocol/fixtures/policy.json` were
regenerated with it; the host's snapshot and golden-bundle tests read the new
files.

## Appearance commands

The rows that describe the glass are commands now: `enable-frosted-glass`,
`disable-frosted-glass`, `toggle-frosted-glass`, `set-blur`,
`set-chrome-opacity`, `set-accent-color`, `toggle-which-key` and `set-theme`.

Each is the same instruction as a reload with that row changed -- the row is
overlaid on the settings in force and the faces, layout, keymap and policy are
republished through the same comparisons -- so a command that changes nothing
the window draws sends nothing, and the change lasts until the next reload or
preset.

The manual gained a table of the eight and a description of what each one
changes.

`config-overlay` also copies the configuration's explicit alist before replacing
a row, so an overlay no longer mutates the configuration it was given; that is
what makes the appearance command's "previous settings" comparison see a real
change and send one new stylesheet.

## Checks

- `maak docs`: the gate read 89 commands and 365 public exports, found every
  command named in `docs/manual.org`, and `docs/api.org` equals the live module.
- The Veritas unit suite: every one of the 46 test files is green, including the
  session file's 224 tests and 1,166 assertions, the keymap and preset specs, and
  the policy bundle's golden fixture.
- `cargo test -p anansi-input --locked` (21 tests) and `cargo test -p
  anansi-host --locked --lib` (141 tests) are green; the policy-filtered host
  suite and the input snapshot test read the regenerated fixtures.
- `scripts/portability-lint.scm` read 343 source files and found nothing outside
  the crate families that may name a platform.
- `maak release-check` agrees that 1.1.2 is in `Cargo.toml`, `Cargo.lock`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and this entry.

# v1.1.1 -- a documentation pass: the docs scanned against the tree and the reports they describe

This is `v1.1.1`, and no code changed.

Every document in the tree -- the chapters under `docs/`, the README, the 38
decision records and the manual -- was scanned against the tree it describes:
local links, ADR references, file and directory paths, `maak` task names, issue
numbers, numbered-section references, the manual's settings table against the
configuration inventory, the manual's key tables against the compiled schemes,
the environment variables and the CLI flags, and the claims the recent releases
changed.

What the scan found wrong is fixed here; what it found missing is written.

## The Section 3.6 matrix now matches what the adapters answer

The capability matrix in `docs/architecture.org` had drifted from the adapters'
own declarations -- the same declarations `anansi --capabilities` prints, row
for row.

Chromium's column said `yes` to **evaluate script, preload scripts**,
**permissions**, a **CEF window** for devtools and an **accessibility tree**;
the adapter answers `no` to the preload half, to permissions (#30), to devtools
(#31) and to the accessibility tree (#10), each by name.

The **navigate/reload/stop/back/forward** row said `yes` on both engines while
the prose below it explained that back and forward are the visit tree and that
the row is `negotiated`; the table now says `negotiated` and the prose stays.
WebKit's accessibility row gained the native shape's named refusal (#45).

The section now says outright that `anansi --capabilities` is the authority on a
row's answer in a given build.

## The decision records got an index, and their headers one shape

`docs/adr/README.org` is new: the table of all 38 records -- number, title,
status, date, milestone -- and the two facts a reader following a reference into
an empty page needs.

The numbering has gaps that are deliberate: `ADR-001` to `033` and `035` to
`040` are cited by the records and chapters that followed them but were decided
before the directory kept the log (the index says what each one was about and
where the decision now lives), and `073`, `074` and `077` were skipped while
M9's measurements were recorded -- the native widget the older records called
`ADR-077` is `ADR-080`.

ADR-076's dangling pointer to `ADR-077` is fixed to `ADR-080`.

Ten records (054-063) had their own header shape -- `# 054 -- …` with a
`## Status` section and no date or milestone; they now carry the standard
`# ADR-NNN — …` heading and the `Status`, `Date`, `Milestone` and `Related`
bullets the rest of the log uses, with the dates from the commits that added
them.

ADR-041 to ADR-048 said `proposed` though every one of them shipped years of
releases ago; they are `accepted`.  ADR-049, the post-1.0 editor client, is the
one that is still a proposal, and the index says so.

## The repository layout and the process diagram were rebuilt from the tree

`docs/repository.org`'s layout block listed files that do not exist (a
`keymap.scm`, `permission.scm`, `outline.scm`, `linkcheck.scm` and a `pages/`
directory under the core; `engines/`, `a11y/`, `chrome-ui/`, `webkit-helper/`,
`cef/` and `editors/` under the host) and left out most of what does.

It is now the real tree: the core's modules one by one, the host's crates one by
one (including `anansi-chrome`'s window program, the two engine adapters, the
conformance suite and the prompt ranker), the scripts the tasks run, the
`config/`, `protocol/`, `resources/` and `reports/` directories, and the
versioning sentence, which no longer names a WebKit helper protocol that was
never built.

Its "Section 14" pointer is the new index.

`docs/architecture.org`'s process diagram had the same problem in a different
shape: `chrome-native`, `chrome-page`, `engine-webview2` and `engine-servo` are
not crates in this tree, `anansi-window` was not drawn at all, and the platforms
were drawn as children of the host's crate list.

The diagram now names the crates that exist, with the window program and its two
shapes, and marks the port crates as the stubs they are.

## The engine-control wire is in the port contract

ADR-080 gave the window a second kind of line on the pipe it already had, so
`docs/port-contract.org` gained **The engine-control wire**: the optional
`--engine <name>` on a window that hosts an engine, the `engine` request lines
and their answers by id, the pushed `engine-event` and `engine-download` lines,
and a fourth row in the versioning table (`ENGINE_WIRE_VERSION` in
`anansi-chrome`).

A port that hosts no engine is never sent one and refuses a name it cannot host
on open.

## The rest of the scan's findings

- `docs/manual.org`: the three KeePassXC settings rows (`keepassxc-database`,
  `keepassxc-key-file`, `keepassxc-password-command`) joined the settings table,
  which now equals the inventory's 22 rows, and the stray empty cell in the
  `accent-color` row is gone.

  The WebKit section and the page-area description now say which shape is
  off-screen and which one is the native window (ADR-080), and the REPL's budget
  pointer is `Section 7.1` (the budget table) rather than a `7.6` that does not
  exist.
- `docs/hacking.org`: the gate table is the order `maak ci` runs in -- `siblings`
  before `docs`, and `maak tiers` between `build` and `unit` -- and the
  conformance paragraph names `maak conformance-webkit`'s third check, the
  windowed native session.
- `docs/design.org`: §1.5's heading is v1.1.0 and its WebKit paragraph names both
  shapes; §1.6's ordered list no longer says M9 is the active milestone, adds
  #30 and #45 to the 1.0 list, and drops the "#36" the input-method row waited
  on.
- `docs/quality.org`: the M7-04 matrix is described as what the code stands at in
  v1.1.0 (it was labelled v0.31.0) and its two IME rows no longer point at the
  closed #36.
- `docs/core.org`: the paths bullet named a `--data-dir` flag that does not
  exist and a launcher runtime directory "not yet on the platform crate" -- both
  fixed: the four `ANANSI_*_DIR` overrides, the XDG fallbacks, `--config <file>`,
  and the launcher's runtime directory on the `Platform` trait since v0.36.0.
  `docs/api` is `docs/api.org`.
- `docs/host.org`: "Section 13, question 1" is issue #27; the native shape has
  its bullet, and "what this slice does not do" no longer says no widget is
  embedded in the chrome window.
- `docs/security.org`, `docs/design.org` and `docs/architecture.org`: the native
  shape is named where the page surface and pixels are described (no page surface
  is written for a windowed WebKit session).
- `docs/glossary.org`: **pane host** and **engine-control wire**.

## What the scan checked, and what it found clean

54 documents; 0 broken local links; 0 dangling numbered-section references; the
manual's 22 settings rows equal the inventory and the manual's key tables match
every binding in the three schemes; every `ANANSI_*` variable and every `maak`
task a document names exists; the `docs/adr/` numbering gaps are the two
documented ones and nothing else.

## Checks

The tree is `1.1.1`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint`, `maak docs` (79 commands and
  355 public exports, `docs/api.org` equal to the live module), `maak build`,
  `maak tiers`, `maak unit` and `maak siblings`;
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading).

# v1.1.0 -- M9: WebKit on Linux -- the window hosts the WebKit widget, and the host drives it over an engine-control wire

This is `v1.1.0`, and it closes M9: the second engine is not only behind the
same contract as Chromium, it is now the pane a person looks at.

A **windowed** WebKit session hosts the adapter in the chrome window itself --
`ANANSI_ENGINE=webkit maak window` -- so each view's `WebKitWebView` is a child
of the page area at its pane's rectangle: no snapshot per frame, no resample at
a fractional scale, no page surface written and read back four megabytes at a
time, and no minimised window per view.

The off-screen adapter stays exactly what it was for every session with no
window, and it is what the conformance suite, the probe, the budget bench and
the headless `frame` backend still measure.

## M9-07: the widget is the pane

ADR-080 records the decision M9's last task asked for, with the numbers the
milestone measured first (first frame p95 228.6 ms, steady snapshot p95 49.0 ms,
input-to-frame p95 66.1 ms, a fractional scale whose snapshot is resampled soft,
and a window that cannot own an input method without taking the core's
bare-letter bindings).

Every one of those costs belongs to the snapshot path or to a toolkit that draws
the page somewhere else than the person looks, so the decision is option 2 of
ADR-064's list:

- **The window hosts the engine.**

  `anansi-host` opens `anansi-window --engine webkit` when the session's engine
  is WebKit and a window was asked for (`ANANSI_WINDOW=1`); the window builds
  the `WebKitEngine` and hands it the page area's `gtk::Fixed`
  (`host_in_panes`).

  A window that cannot build the engine -- no display, a build without
  `webkit-runtime` -- refuses the session before `ready` with the engine's own
  sentence.
- **The view's widget is the pane.**

  `attach` puts the `WebKitWebView` in the page area at the pane's rectangle
  plus the frame's origin, `set_view_rect` moves and resizes it,
  `set_pane_origin` follows a window resize, `show_only` shows the views the
  core's frame shows and hides the rest, `destroy` removes it.

  The window lays the pane area over the page under its which-key panel, with a
  ring layer above it that strokes the pane borders the drawing area would
  otherwise draw -- one `stroke_pane` for both shapes.
- **The engine-control wire is the window's own pipe.**

  `anansi-chrome`'s `engine_wire` owns the encoding (the contract's types are
  not serializable and should not be: the module converts at each end, as
  `page_input` does in the other direction).

  The host writes `engine {"version":1,"id":N,"call":…}` lines beside the state
  lines and reads answers by id and pushed `engine-event` / `engine-download`
  lines back; one shared write end holds its lock across a whole line and its
  flush, so a state and a call never interleave; an unanswered call is a
  sentence after 30 s, and a window that ends wakes every call in flight with
  the disconnection.

  `WindowEngine` is the host's `Engine` over it and `Engines::Hosted` is the arm
  a windowed session drives.
- **No frames cross in this shape.**  `take_frame` answers `None` for a
  pane-hosted view and the page surface stays empty: the widget paints itself.
- **Input keeps ADR-045's path.**

  The window's controllers report, the host routes the core's compiled keymap
  and forwards the rest (ADR-048), and the widget is neither a pointer target
  nor a focus widget (`can_target(false)`, `can_focus(false)`) -- so a key never
  reaches the widget before the core's keymap and a click reaches the
  controllers that report it.
- **Named limitation: the accessibility export.**

  Off-screen a view's window is named `anansi webkit view <n>` and the AT-SPI
  walk finds the page by it; a pane-hosted view has no window of its own, and
  the browser window carries no per-view name to tell two pages apart in a
  split.

  `accessibility-tree` refuses by name in the native shape and names the
  off-screen adapter that answers it; #45 tracks a per-view accessible name.
- **The feature gates what needs WebKit.**  `anansi-chrome` grows a
  `webkit-runtime` feature that forwards to the adapter's, and `anansi-host`'s
  forwards to both.

  Without it the window still compiles the wire, the poll (4 ms while hosting,
  16 ms otherwise), the pane visibility and the refusal, and `maak ci` still
  needs no WebKitGTK.

  `anansi_view::Engine` and the core are unchanged; the adapter's new API
  (`host_in_panes`, `set_pane_origin`, `show_only`, `take_events`) is its own.

## The rest of the milestone, as it stands

M9's ten task lines are closed: the in-process adapter (#34 closed in v0.43.0,
ADR-064), lifecycle and the capabilities (#34–#39), the quality bar (#37, #39,
#40), and the last two decisions that needed measurements first (#41 and #40 in
v0.53.0, #36 here).  `maak conformance-webkit` now runs three checks in one task:
the conformance suite against real WebKitGTK (13 checks and one named skip), the
real page driven through the `frame` backend (M6-04), and the windowed native
session.

## Checks

The tree is `1.1.0`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint` (clippy over every target,
  sift and the portability lint over 343 source files), `maak docs` (79 commands
  and 355 public exports, `docs/api.org` equal to the live module), `maak build`,
  `maak tiers`, `maak unit` (700 Rust tests and Veritas's 737 tests and 3,428
  assertions over 46 files and 57 suites, the display-backed chrome tests
  included) and `maak siblings` (`106 passed, 0 failed`);
- `maak conformance-webkit` is green on this machine (WebKitGTK 2.50.3 behind the
  pinned profile's headers, GTK 4.22.5): the conformance suite passed 13 checks
  with one named skip, the `frame` backend's real-page check passed, and the new
  `host/crates/chrome/tests/native_engine.rs` passed -- the window hosted the
  WebKit page in its pane and drew it;
- `maak webkit-probe` passed its 32 checks under a session bus (the accessibility
  check needs the AT-SPI bus; without one it is the one check that fails, which
  is the environment's and not the adapter's);
- `cargo clippy --workspace --all-targets --features anansi-host/webkit-runtime --
  -D warnings` is clean, so the feature-gated half is linted too;
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading).

## What 1.0.0 still waits for

The Linux 1.0 blockers beside M9 are open and named: #2 and #28 (the Chromium
conformance suite on a runner image with a toolchain and the pinned CEF
distribution), #30 (Chromium's permission prompt handler), #10 (a screen-reader
run on Wayland/X11), #11 (the IME, bidi, scaling and multi-monitor matrix), #13,
#43 and #44 (the packaged CEF runtime and a distribution-repository package).

# v0.56.0 -- UI presets: switch the browser's shape at once with M-x ui-preset, or start from one in the config

This is `v0.56.0`, a release about the browser's shape.  A UI preset is a name,
a docstring and a short list of the chrome's ordinary settings; three ship
(emacs, chrome, vi), one prompt (`M-x ui-preset`) switches between them without
a restart, and a `ui-preset` row starts a session from one.

A mode can define a preset of its own.

## A UI preset is a checked bundle of the chrome's rows

The chrome's shape is spread across a dozen settings -- the key scheme, the
interface, where the strip goes, which-key and the glass -- so wanting "the
browser way" meant knowing six row names.

`(anansi preset)' names a shape once: a preset is a name, a docstring and an
alist of the configuration inventory's rows.

It is a **base layer of ordinary settings** and not a mode -- every row it sets
is a row the configuration has, so a preset can be overridden row by row -- and
the registry is the session's, as the mode and face registries are.

A row is checked where it is written: a setting the inventory has not got, a
value its row refuses or a setting named twice is refused by name, and the
string spellings a config file accepts ("key-scheme", "cua") are normalised to
the symbols the table holds.  The three the core ships:

- `emacs` -- Emacs keys, the Emacs interface, no tab strip, which-key on;
- `chrome` -- CUA keys, the browser interface, tabs across the top, no key hints;
- `vi` -- modal keys, the Emacs interface, the mode word on the mode line.

## One command, M-x ui-preset, switches the shape now

`M-x ui-preset` opens a prompt listing every preset the session has: each row
carries the settings it would set in its detail line and its documentation as
the preview, the preset in force is marked `current` and offered last, so Return
on an empty query flips to another shape and the same command flips back.

Choosing one applies the rows at once -- keys, interface, tab strip, which-key
and glass -- through the same writer a reload uses, so the keymap, faces, layout
and policy are republished the way a reload publishes them, and the session's
buffers, tabs, visit tree and an open prompt stay where they were.

The rows win over the settings in force until the next reload or preset.  A name
the session has no preset for is refused by name.

## ui-preset in the configuration, and a mode's own preset

`(anansi! 'ui-preset 'chrome)` starts the session from a preset as a base layer
under the rest of the file: a row the file names itself wins, so
`(anansi! 'ui-preset 'chrome 'strip-width 33)` is Chrome with a wider strip, and
the default `custom` keeps the rows as written.

A preset name the session does not have is a row in `*Messages*` and the session
starts on the table's own shape.  `M-x reload-config` reads the row again with
the rest of the file -- a preset chosen by `M-x ui-preset` lasts until the next
reload, which puts the file's shape back.

A mode file adds a preset of its own with `define-ui-preset` on
`(session-ui-presets session)`; it joins `M-x ui-preset` after the shipped
three.  The `ui-preset` row is a closed set (custom, emacs, chrome, vi), and the
manual gains a **UI presets** section and the settings table row.

## Checks

The tree is `0.56.0`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint` (clippy over every target,
  sift and the portability lint over 339 source files: nothing outside the
  allowed crates), `maak docs` (79 commands and 355 public exports, `docs/api.org`
  equal to the live module), `maak build`, `maak tiers`, `maak unit` and =maak
  siblings= (`106 passed, 0 failed`); the Rust suite is 682 tests passed and 0
  failed and the Veritas suite is 737 tests and 3,438 assertions across 46 files
  and 57 suites;
- the display-backed chrome tests ran in the gate: `tests/native.rs` printed
  "native backend: ok", `tests/tabs.rs` "tab strip layout: the strip is above the
  page and the active row is visible", and `tests/windowed.rs` its input paths ok;
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading).

# v0.55.0 -- the chrome shows more: a close mark on every tab, zoom and find on the mode line, a search engine setting

This is `v0.55.0`, a small release about the browser's face.

Every tab now carries a close mark beside its title, the mode line carries the
page's zoom factor and the match a find is on, the prompt's annotation and the
close mark have faces of their own and the pointer gets an answer, and `open`'s
searches go to the engine a new `search-engine` setting names.

## A close mark on every tab

Closing a tab was a middle click or `C-x t 0`.  Each tab row is now a box
holding its title and a close mark (`×`) beside it, with its own gesture: a
primary click on the mark closes the tab, and a primary click on the title still
selects it and a middle click still closes it.

The mark is decoration and its accessible name is the sentence a reader hears
("Close Documentation"), with the `Button` role set when the label is built --
GTK fixes a widget's role once its accessible context is realised, which is the
rule every role in the window follows.

The chrome's bounds test asserts one close mark per row, visible the row is
visible, and the accessibility check asserts one named button per tab.

## Zoom and the find count on the mode line

The mode line is the core's row, and two spans join it that appear only when
they have something to say: `zoom` (such as `1.5x`, or `2x` for a whole factor,
rounded to two decimals and printed without them when whole) for a page that is
not at its own size, and `find` (`3/17`: the match the engine is on over how
many it found) while a page search is open.

A page at 100% and a buffer nobody is searching add nothing to the row.  The
span roles are the protocol's closed vocabulary, so the schema widens it
(`zoom`, `find`) as v0.50.0 widened it for other facts, and both are styled by
faces of their own (`anansi-zoom`, `anansi-find`).

## The prompt's annotation and the tab's close mark have faces; hover answers the pointer

`anansi-prompt-annotation` was a class the window applied and the default faces
never defined, so the prompt's right-hand note (a command's key, a row's count)
was unstyled.  It has a face now, and the close mark has one too.

A span of `Echo` role in the mode line was styled with the echo **area**'s class
-- it maps to the message face now.

And the window installs a small interaction sheet after the theme's: hovering a
tab, its close mark or a prompt row tints whatever the theme drew, the same in
light and dark, because hover is not a colour any one face owns.

## The search engine is a setting

`open` sent plain text to one hard-coded DuckDuckGo prefix -- the wrapper's own
comment said a settings file could replace it in M3.

There is a `search-engine` row now (closed set: `duckduckgo`, `startpage`,
`wikipedia`, `google`; DuckDuckGo by default) and the session resolves the
endpoint from it: the classification is unchanged (a known scheme or a
host-shaped token is a URL, anything else is a search) and the encoding is still
this browser's, so a space is `%20` whatever the engine.

The wrapper gained `search-url-with` and `url-or-search-with`, and the existing
`search-url` / `url-or-search` delegate to them with the default prefix.

## Checks

The tree is `0.55.0`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint` (clippy over every target,
  sift and the portability lint over 337 source files: nothing outside the
  allowed crates), `maak docs` (78 commands and 343 public exports, `docs/api.org`
  equal to the live module), `maak build`, `maak tiers`, `maak unit` and =maak
  siblings= (`106 passed, 0 failed`); the Rust suite is 682 tests passed and 0
  failed and the Veritas suite is 726 tests and 3,356 assertions across 45 files
  and 56 suites;
- the display-backed chrome tests ran in the gate: `tests/native.rs` printed
  "native backend: ok" (the accessible tree with one named close button per tab),
  `tests/tabs.rs` "tab strip layout: the strip is above the page and the active
  row is visible" with one close mark per row, and `tests/windowed.rs` its input
  paths ok;
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading).

# v0.54.0 -- M6-04 and M7-06 settle: a page through the frame backend, a socket that names its peer, a capability granted, a config bounded

This is `v0.54.0`.  Four of the Linux 1.0 blockers beside M9 close: a real page
is driven through the headless `frame` backend with its bitmap and screencast
asserted (#4, M6-04), and the three in-tree findings of #42 (M7-06) are settled
in ADR-079 -- the socket checks peer credentials (R-2), a mode's declared
capabilities are a closed vocabulary asked for and granted (R-3), and the
configuration language is a positive allow-list whose evaluation has a
wall-clock bound (R-1).

M9-07 (#36) is still M9's one open task and is not in this release.

## A real page through the frame backend (M6-04, #4)

`host/crates/anansi-host/tests/view_frame.rs` is the line M6-04 left open: it
attaches a real `WebKitEngine` to a `FrameBackend` over the `Screencast`
surface, navigates a `data:` page, waits for the engine's frame, presents it,
reads the downloaded bitmap and requires the contract's `device_size` **and**
the page's own background colour in the pixels, drives a pointer press/release,
a key and text through the backend and reads the field back, resizes through the
backend and requires the new frame's size, and requires one screencast line per
presentation naming the view, the frame and the rectangle.

`maak conformance-webkit` runs it beside the conformance suite, with the same
named skip (the target is built without the feature, so `maak ci` still needs no
WebKitGTK; a build with the feature and no display prints its own sentence).
The scripted double's half stays `view-frame/tests/backend.rs` in `maak ci`.

## The socket names its peer (M7-06, R-2)

`anansi-platform`'s local transport gains `PeerCredentials { uid, gid, pid }` --
three numbers and no OS type -- and `BoxedStream` carries what the accept
learned beside the stream; `LocalListener::owner()` reports the uid and gid of
the socket it bound.

`platform-linux` reads `SO_PEERCRED` from every accepted socket through tokio's
`peer_cred()` (no `unsafe`, no libc -- the obstacle the old refusal named), so
the `peer-credentials` service row is the first row of the inventory Linux
reports available, and `--doctor` prints it.

The handshake compares the two **before** it reads a hello and refuses a peer
from another user with `HandshakeError::ForeignPeer`, naming both uids; a tier
that reports no credentials answers `None` on both sides and the mode, the
directory and the token remain its two gates.

What it does not claim: a process already running as the same user can still
read the token.

## A mode's capability is a vocabulary, a prompt and a grant (M7-06, R-3)

`mode-capability-vocabulary` is the closed list of five -- `network`,
`filesystem`, `clipboard`, `page-write`, `process` -- and `make-mode` refuses a
declaration outside it, naming the five.

`enable-mode` checks a mode's declared capabilities against the session's
grants: an ungranted one opens a prompt ("The mode <name> asks for
<capabilities>", with `Allow` and `Deny` and nothing else) and the call answers
`#f` rather than enabling the mode.

`Allow` records the grant for the session and enables the mode; `Deny` leaves it
off and says so in the echo area.  The configuration's own `modes` row passes
`#:grant #t` -- the file is the person's instruction -- and records the grant
without asking.

The session holds the grants in memory (`session-mode-grants`,
`session-mode-granted?`, `grant-mode-capabilities!`), and `M-x describe-mode`
prints "Granted capabilities: ..." beside the declaration.

It is a record of consent, not an OS sandbox: a mode is Scheme in the core's
process and the core cannot take back what the language gives it; module-level
enforcement stays a later decision.

## The configuration language is an allow-list with a clock (M7-06, R-1)

The config module no longer imports the whole of `(guile)`: `%language-names` is
a positive allow-list of the syntax and pure procedures a settings file needs
(`define`, `lambda`, `let`, `cond`, `map`, `filter`, `string-append`, `format`,
`number->string`, `getenv` and the rest), copied one binding at a time from
`(guile)`, `(srfi srfi-1)`, `(srfi srfi-13)`, `(ice-9 format)` and
`(ice-9 receive)`.

A name outside the list is an unbound variable the loader reports as a
`failed-form` finding naming the name, so a future Guile export is outside by
construction; the refusing procedures stay installed beside it, so `system`,
`eval`, `load`, `open-file`, `use-modules` and `dynamic-link` still get the
sentence that says why.

The evaluation is bounded in wall-clock time: `load-config-file` runs it under
`SIGALRM` through a continuation for `#:evaluation-seconds` (5 by default) and
refuses a load that runs longer with a `timeout` finding that is fatal like a
refused form, so a loop cannot hang `--check-config` or a reload; the handler is
restored afterwards.

Reflection into `(anansi config)`'s own definitions, the include confinement and
the dropping of a failed file's settings are unchanged.

## What is not in this release

M9-07 (#36), the native WebKitGTK widget in the chrome window, is still M9's one
open task and #18 stays open for it.

R-4's client-wire half waits for M13 (#22); the host wire's fuzz smoke is
unchanged.  #2 (the Chromium conformance suite as a required CI gate) and #30
(Chromium's permission prompt) are M6's remaining tasks.

## Checks

The tree is `0.54.0`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint` (clippy over every target,
  sift and the portability lint over 337 source files: nothing outside the
  allowed crates), `maak docs` (78 commands and 343 public exports, `docs/api.org`
  equal to the live module), `maak build`, `maak tiers`, `maak unit` and =maak
  siblings= (`106 passed, 0 failed`); the Rust suite is 682 tests passed and 0
  failed and the Veritas suite is 724 tests and 3,337 assertions across 45 files
  and 56 suites;
- =cargo clippy --locked -p anansi-host --all-targets --features webkit-runtime --
  -D warnings= is clean, and `host/crates/anansi-host/tests/view_frame.rs` prints
  its named skip in `maak ci` (built without the feature) and passes with it in
  the pinned shell; `maak conformance-webkit` ran it beside the conformance suite;
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading).

# v0.53.0 -- M9-10 and M9-04 settle: the churn is soaked, the window composes nothing (measured), WebDriver is retired

This is `v0.53.0`.  Two of M9's last three tasks close: the WebKit bench soaks a
tab opened and closed, the window's input method is a named, measured
limitation, and a spike retired the `webkit-webdriver` question by measuring it
(ADR-076, ADR-078).

M9-07 (#36, the native widget in the chrome window) is M9's one open task and is
not in this release; the off-screen view and the page surface are unchanged.

## The window's input method: written, measured, reverted

M9-10's remaining window half was a `GtkIMContext` producer: the page area's
input method on the window's key controller, its `commit`, `preedit-changed` and
`preedit-end` collapsed into the contract's three phases and sent to the focused
view as `PageEvent::Ime`.

It was built, and then measured by the gate itself: a `GtkIMContext` on the key
controller makes GTK 4.22 **consume** printable keys and emit `commit`.

`host/crates/chrome/tests/windowed.rs` types `t` through XTest while the `C-x`
panel is up and requires the key to reach the page; with a method attached the
host received

```
PageInput { view: 2, event: Ime(Commit { text: "t" }) }
```

and no `PageEvent::Key` at all.  That is the same result with
`GtkIMMulticontext` (the display's method) and with `GtkIMContextSimple` (dead
keys only): GTK's contexts own the printable keys.

The window keeps no keymap of its own -- the core's compiled map does, and every
key the page area sees is a key the host has not claimed (ADR-045, ADR-048) --
and the shipped schemes bind bare letters: `g` reloads, `R` restarts, `H` and
`L` go back and forward, in `emacs`, and `R` restarts in `cua`.

A method that takes printable keys takes those bindings with it.

So the window attaches no input method (ADR-078), `PageEvent::Ime` keeps its
producer at the wire, the host and both adapters, the WebKit adapter's
`ime(Commit)` stays the probe's check (ADR-075), and composition in a page waits
for the page to own the method: the native WebKitGTK widget of #36, whose
`WebKitWebView` composes with its own context while the window's controller
keeps the chords it claims.

`tests/windowed.rs` is the regression guard for any later attempt: it still
requires a typed key to reach the page as a key press and its text.

## WebKit's attach/destroy churn is soaked

`webkit_bench` gains a sixth scenario, `churn`: 60 views attached, navigated to
a `data:` page, waited for their load, framed and destroyed -- one tab opened
and closed per cycle, with a fresh view id each time so a map entry a destroy
failed to remove cannot be answered by a reused one.

The process tree is sampled every 10 cycles with
`anansi_host::soak::sample_tree` and judged by the same `soak::evaluate` and the
same 15% threshold as the navigation soak; `Verdict::sentence_over` names the
unit the samples counted (`cycles`, where the navigation soak's line says
`navigations`).

The artifact carries it under `churn` beside `memory`, and a run over the
threshold fails `maak bench-webkit` the way the memory soak does.  The two soaks
leak differently: the navigation soak keeps views alive and moves them; the
churn soak opens and closes tabs.

The 2026-12-15 run on this machine (WebKitGTK 2.50.3, the pinned Guix shell)
measured the five budgeted rows at p95 246.7 ms first frame, 51.6 ms snapshot,
65.6 ms input-to-frame, 26.3 ms attach and 9.7 ms destroy -- all inside their
ceilings -- with 200 navigations growing 1.2 MiB (0.2%) to 660.4 MiB across 14
processes, and 60 churn cycles in 7 processes going from 455.3 MiB at the first
sample to 454.1 MiB at the last (1.2 MiB down, 0.3%).

## A pre-edit is still not drawn in a WebKit page

The adapter still inserts a commit through WebKit's `InsertText` and does
nothing with a pre-edit: WebKitGTK has no public call that draws an uncommitted
composition in a page from outside the widget, and the adapter's view is not the
focused GTK widget whose input method context owns one (ADR-064, ADR-075).

ADR-078 leaves that where it was.

## webkit-webdriver is retired

M9-04's second half asked whether a `webkit-webdriver` fallback earns its keep
for CI or a headless runner.  A spike against `WebKitWebDriver` 2.50.3 -- whose
scripts and transcripts live under `reports/webdriver-spike/` -- measured what
it can and cannot do.

It can start a session, navigate, evaluate, find an element, type into it,
click, screenshot (a 29 KB PNG), open a second tab and set the window rectangle.

It answers `unknown command` to every row M9 was measured on: content blockers,
a permission prompt, the Web Inspector, the accessibility tree, print to PDF,
download behaviour and request interception.

Its cookie set read back empty, and without `DISPLAY` the session never opens --
the driver logs `Failed to open display` -- so it is not a headless path either.

ADR-076 retires the fallback: `maak conformance-webkit`, `maak webkit-probe` and
`maak bench-webkit`, each with its named skip when `webkitgtk-6.0.pc` is absent
or no display exists, are the CI and headless contract.  No capability row
moves: none was ever answered by WebDriver.

## What is not in this release

M9-07 (#36): the native WebKitGTK widget in the chrome window.

The widget and its `Engine` live in the host process and the chrome window is
another process (ADR-043), so the native path needs an engine-control wire
between them -- a codec for the `Engine` vocabulary, an RPC server driven from
the window's GLib loop and a proxy `Engine` in the host.

It is M9's last open task, and #18 stays open for it.

## Checks

The tree is `0.53.0`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint` (clippy over every target,
  sift and the portability lint over 336 source files: nothing outside the
  allowed crates), `maak docs` (78 commands and 343 public exports, `docs/api.org`
  equal to the live module), `maak build`, `maak tiers`, `maak unit` and =maak
  siblings= (`106 passed, 0 failed`); the Rust suite is 678 tests passed and 0
  failed and the Veritas suite is 719 tests and 3,298 assertions across 45 files
  and 56 suites;
- `host/crates/chrome/tests/windowed.rs` ran under the pinned `Xvfb` and its
  input paths passed: pointer, wheel and keys reach the page, which is the check
  that failed while the input method was attached and is what proves the revert;
- =cargo clippy --locked -p anansi-host --all-targets --features webkit-runtime --
  -D warnings= is clean (the bench harness only compiles with the feature on);
- `maak bench-webkit` ran end to end in the pinned Guix shell against WebKitGTK
  2.50.3: all five budgeted rows inside their ceilings and both soaks inside the
  15% threshold (the numbers are above);
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading);
- the palette test skipped by name this run: its core load needs
  `ANANSI_GUILE` to find the repository's `config` modules and this run pinned it
  to the system interpreter.  A skip is named, never counted as a pass.

# v0.52.0 -- M9-10 starts: WebKit's video, IME and fractional scale are probed

This is `v0.52.0`.  M9-10's verification begins and its first half lands: three
new probe checks and the generated video fixture, each either proving the claim
or naming the limit by name (ADR-075).

The window's GTK IMContext producer, a pre-edit drawn in a page, the churn soak
and the two open decisions (#36, #40) are parked in #41 and named in the
roadmap.

## Video: the probe asks before it plays

`webkit-probe` gains a video check and `maak webkit-probe` generates a
one-second VP8 WebM fixture with `ffmpeg` (the same fixture `maak cef` makes),
passing it as `ANANSI_VIDEO`.

The check navigates to a page with no video source, asks the engine's own media
layer `document.createElement('video').canPlayType('video/webm; codecs`"vp8"')=
and: when the answer is the empty string it prints a named skip naming
GStreamer's matroska and vpx plugins and keeps `EngineCapability::Video`
`negotiated`; when the answer is non-empty it loads the fixture page and
requires `readyState` 4 and an advancing `currentTime`.

Asking first is the decision: on this machine's pinned Guix shell WebKitGTK has
GStreamer 1.28.9's base and bad plugins but not the good plugins'
`libgstmatroska.so`/`libgstvpx.so`, and a page that names a WebM source takes
the Web Process down there rather than answering the check (measured through
WebKitWebDriver and MiniBrowser, ADR-075).

## IME: a commit is proved, a pre-edit is named

The probe focuses a field, calls `ime(Commit)` with committed text and requires
the field to hold it; a following `Preedit` and `Cancelled` must leave that text
unchanged.

That is the named limitation: the adapter accepts a pre-edit and does not draw
an uncommitted composition in the page -- it is not the GTK widget whose input
method context owns one -- while a commit lands through WebKit's `InsertText`
editing command.

## Fractional scaling: frame size and hit test proved, sharpness named

A second view attaches at 800×600, scale 1.25, loads a page with a button at a
logical point and requires a frame and bitmap of exactly =device_size(rect,
scale)= (1000×750); a click at that logical point must still reach the button.
A resize to 640×480 at scale 1.5 must deliver a 960×720 frame.

The sharpness is the named limitation (a bug, ADR-075): the page is rendered at
the widget's logical size and `texture_to_bitmap` resamples it up to the device
size, so a fractional scale upscales the snapshot and blurs it, the same class
of named bug the Chromium arm of the M7-04 matrix carries.

## A deterministic storage check

The storage check's page now sets a `ready` marker after its Cache API
`cache.put` resolves and the probe waits for it before clearing.

A reused `ANANSI_CACHE_DIR` profile from an earlier run could otherwise leave a
site-data entry for the host that made the second clear look non-empty; the
check now fails only for the engine's own reason.

## Parked, and named

The chrome window's `GtkIMContext` producer (the wire and the Chromium adapter
already carry all three phases; the window still connects no input method), a
pre-edit drawn in a WebKit page, the bounded attach/destroy churn soak (the
navigation soak and its 15% threshold are already in `reports/bench/webkit.json`
from v0.51.0), and the two decisions that follow the measurements: the
off-screen view (#36) and `webkit-webdriver` (#40).

They are recorded in #41 and the roadmap rather than half-built.

## Checks

The tree is `0.52.0`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint` (clippy, sift and the
  portability lint over 336 source files: nothing outside the allowed crates),
  `maak docs` (78 commands and 343 public exports, `docs/api.org` equal to the
  live module), `maak build`, `maak tiers`, `maak unit` and `maak siblings`
  (`106 passed, 0 failed`); the Rust suite is 678 tests passed and 0 failed and
  the Veritas suite is 719 tests and 3,298 assertions across 45 files and 56
  suites;
- =cargo clippy --locked --features webkit-runtime --bin webkit-probe -p
  anansi-engine-webkit -- -D warnings= is clean (the probe's checks only compile
  with the feature on, and `maak lint` is the build without WebKit);
- `maak webkit-probe` ran against real WebKitGTK 2.50.3 in the pinned Guix shell
  with the generated VP8 fixture and a fresh cache profile: 30 of its 32 checks
  passed and the video check printed its named skip (this WebKitGTK's GStreamer
  has no matroska/vpx plugins).

  The two failures are this machine's: no AT-SPI accessibility bus, and no audio
  capture device (the permission check's `getUserMedia` answers
  `OverconstrainedError` before the permission step), both recorded for the
  previous release;
- `maak conformance-webkit` passed its 13 conformance checks with 1 named skip
  (the capability the driver cannot lack, which only the scripted double builds);
- `maak budget-seed` refuses all 9 walking-skeleton rows and all 5 WebKit rows
  at 1.11x (unchanged from `v0.51.0`);
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading).

# v0.51.0 -- M9-09: the WebKit adapter is measured

This is `v0.51.0`.  M9's remaining measurement task lands: the real WebKitGTK
adapter has budgets of its own on Linux, measured by a second bench harness and
compared by the same gate, so a change that slows the engine's first frame, its
snapshots, its input-to-frame path or its view lifecycle has a ceiling to trip
(ADR-072).

## A second benchmark artifact, for the real engine

`maak bench` measures the host seams with the scripted double.  =maak
bench-webkit= measures the other engine: it builds
`host/crates/anansi-host/examples/webkit_bench.rs` in release with
`webkit-runtime` and writes `reports/bench/webkit.json` with five path
histograms at 1280x720, scale 1.0:

- `webkit.first-frame` -- a fresh view attached, navigated to a `data:` page,
  waited for its load to finish and for the first resampled snapshot;
- `webkit.snapshot` -- a loaded view marked dirty with the frame path's own
  `set_view_rect` and the time until `take_frame` delivers the new frame;
- `webkit.input-to-frame` -- typed text and a press/release click delivered on
  the host's 16 ms frame clock (`anansi_host::serve::FRAME_INTERVAL`, drained the
  way `serve::pump` drains the window's input) to the next `take_frame`, with the
  field's value checked afterwards so a frame for an ignored input cannot count;
- `webkit.attach` and `webkit.destroy` -- one fresh view's setup and teardown.

The same artifact carries a memory soak in M7-02's shape: two views navigated
`ANANSI_SOAK_NAVIGATIONS` times (200 by default) in alternation, a frame taken
after every load, the process tree sampled every 50 navigations and judged by
`anansi_host::soak::evaluate` against the same 15% threshold.

## The gate learns a second suite

`config/budgets.scm` gains `webkit-scenarios`, one millisecond ceiling per path,
and `scripts/budget-gate.scm` gains `--webkit`: the same 10% tolerance, the same
`UNMEASURED` refusal for a row the artifact does not carry, and the same seeded
proof.

`maak budget-seed` now seeds both suites (1.11x refuses every row; 1.05x refuses
to invent one), and `host/crates/anansi-host/tests/budget.rs` proves the WebKit
half of the gate on every `maak ci` -- with no WebKitGTK on the machine.

## Two pieces the two harnesses now share

The nearest-rank `Histogram` and `elapsed_ms` move from the walking-skeleton
example into `anansi_host::bench`, and the `/proc` process-tree sampler moves
from the Chromium soak example into `anansi_host::soak` (`sample_tree`), so the
two artifacts are read with one percentile rule and the two memory soaks count
the same thing.

## A skip is named, never a number

`maak bench-webkit` skips by name when `webkitgtk-6.0.pc` is not on pkg-config's
path, or when there is no `DISPLAY`/`WAYLAND_DISPLAY` and no `xvfb-run`; a
harness that prints `skipped:` because GTK cannot open its display writes no
artifact, and the task then compares no budget.

The CI workflow runs `maak-bench-webkit` as a job of its own beside the gate,
the two conformance jobs, the Chromium budget job and the packaging job.

## The pinned Guix shell's interpreter check

Running a task that starts the core **after** another step inside the pinned
Guix shell failed with "no Guile on this machine can load (json)": the shell's
profile Guile found `(json)` through the shell's load path, but the tasks hand
their interpreter `GUILE_LOAD_PATH=./core:.`, which dropped it; and with Guile
3.0.9 a `system*` whose output port is a void port exits 127 once the process
has forked, so every candidate looked broken after the first step.

The interpreter check now asks the candidate with the same load path the tasks
give it and silences it through a real `/dev/null` file port, so
`maak bench-webkit` (and any task that starts the core after another) picks the
interpreter that works in the shell and out of it.

## This machine's numbers

The recorded run on 2026-12-15 (Void Linux, x86_64, WebKitGTK 2.50.3, the pinned
Guix shell's rustc 1.98.1, Guile 3.0.11) at 1280x720, scale 1.0: a fresh view's
first frame p50 220.8 / p95 228.6 / p99 357.8 ms (ceiling 1000); a steady
snapshot p50 46.4 / p95 49.0 / p99 52.3 ms (ceiling 160); input-to-frame on the
16 ms clock p50 63.8 / p95 66.1 / p99 85.4 ms (ceiling 220); attach p50 12.3 /
p95 15.5 / p99 16.6 ms (ceiling 80); destroy p50 4.0 / p95 7.2 / p99 17.1 ms
(ceiling 40).  The memory soak in the same artifact: 200 navigations over two
views, 658.4 MiB after the warm-up to 659.4 MiB at the last sample across 14
processes -- growth 0.95 MiB (0.14%), inside the 15% threshold.

Every ceiling sits at three to five times the measured p95, the same kind of
headroom the startup rows carry; `maak budget-seed` refuses all five WebKit rows
at 1.11x and refuses to invent one at 1.05x.

## `default.nix` joins the version copies

`maak release-check` now reads `default.nix`'s `version` beside `Cargo.toml`,
the core and `guix.scm` -- and the Veritas suite asserts the same copy --
because `v0.50.0` and `v0.50.1` shipped with `default.nix` still saying
`0.49.0`: a Nix package whose own `maak nix-package` smoke check would have
refused the launcher it built.

It says `0.51.0` now.

## Checks

The tree is `0.51.0`.  What ran, and what it said:

- `maak ci` is green: `maak fmt-check`, `maak lint` (clippy, sift and the
  portability lint: 336 source files read and nothing outside the allowed
  crates), `maak docs` (78 commands and 343 public exports, `docs/api.org` equal
  to the live module), `maak build`, `maak tiers`, `maak unit` and
  `maak siblings` (`106 passed, 0 failed`);
- the Rust suite is 678 tests passed and 0 failed, and the Veritas suite is 719
  tests and 3,298 assertions across 45 files and 56 suites, both green -- one
  more Veritas test than `v0.50.1`, the new `default.nix` version copy;
- `maak budget-seed` refuses all 9 walking-skeleton rows and all 5 WebKit rows
  at 1.11x; `scripts/budget-gate.scm --webkit --seed 1.05 --expect-failure`
  exits 1, as it must;
- `maak bench-webkit` ran end to end inside the pinned Guix shell (with a
  display and `webkitgtk-6.0.pc`): the harness measured the real adapter, wrote
  `reports/bench/webkit.json`, and the gate reported every WebKit row inside its
  ceiling (`first-frame` 234.3 ms, `snapshot` 52.0 ms, `input-to-frame` 68.2 ms,
  `attach` 18.2 ms, `destroy` 8.3 ms on that second run);
- on this machine outside the Guix shell `maak bench-webkit` printed its named
  skip (no `webkitgtk-6.0.pc`) and exited 0 without comparing a budget;
- `maak release-check` passed with the version in five copies (`Cargo.toml`,
  `core/anansi/api.scm`, `guix.scm`, `default.nix` and the release-notes
  heading);
- `maak conformance-webkit` and `maak webkit-probe` were not re-run for this
  release: no adapter code changed.

# v0.50.1 -- the film shows the new chrome

This is `v0.50.1`.  `v0.50.0` made the chrome's appearance and interface Scheme
values but left the demo film as it was: the GIF still showed the old palette and
only ever a strip above the page.  The film is re-shot with the new UI and the
settings page no longer claims a stale count.

## The demo config wears the new appearance

`resources/demo/config.scm` turns the frosted glass on with a 12-pixel blur and
85% surface opacity, and sets an accent colour (`#d63384`) so the URL, the mode,
the prompt title, the pinned tab and links all show the accent in both themes.

The config page in the film is generated from that same file, so the new rows
are visible in the source and in `anansi --print-config`'s resolved list.

## The final reload also shows the vertical strip

The film's last scene edits the config file under the running browser and runs
`M-x reload-config`.  It now flips the theme from dark to light **and** rewrites
`strip-position` from `horizontal` to `left`, so the same tabs move from the row
above the page to a column beside it at the configured 24-column width.

That is the `chrome.layout` event v0.50.0 added, drawn by the window without a
restart and without losing the page, the prompt or the split.

## The settings caption counts its rows

The rendered settings page used to say "six settings" in its footer no matter
how many rows the table held.  It now counts the resolved rows it printed, which
is 19 in this build.

## The artifacts

`resources/anansi-demo.gif`, its manifest and its SHA-256 are re-shot and
committed; the manifest records the engine, the Git commit and the config hash
the film ran against.

## Checks

The tree is `0.50.1`.  What ran, and what it said:

- `maak fmt`, `maak lint` (sift and the portability lint; clippy and the Rust
  build were already green at `v0.50.0` and the host code is unchanged),
  `maak docs` (78 commands, 343 public exports) and `maak release-check` passed;
- the Rust suite is 671 tests passed and 0 failed, and the Veritas suite is 718
  tests and 3,296 assertions across 45 files, both green;
- the film ran end to end with `ANANSI_ENGINE=chromium` under a private Xvfb on
  display `:160` at 1400x1200 and 96 dpi: twelve scenes, 19.4 s, 12 fps, 960
  wide, 1,042,740 bytes, sha256
  `f766a873f26e8ac604925fb166a6f850cdef6dec6e61b68006e61c1f50587f1a`, and the
  manifest records the Chromium engine and the config's hash.

  The final two scenes were inspected: the light theme is applied and the tab
  strip is drawn as a vertical column on the left of the page;
- the WebKit conformance suite and the CEF adapter conformance checks were not
  run for this release: no engine code changed;

# v0.50.0 -- the chrome is Scheme all the way down

This is `v0.50.0`.  The appearance and the arrangement of the chrome are now
values the core owns: a frosted glass switch, a blur radius, a surface opacity,
an accent colour and two interfaces (a browser one and an Emacs one), all
config rows in `config.scm` and all applied by `M-x reload-config` without a
rebuild (ADR-071).

## The face vocabulary can say glass, blur and transparency

`defface` gains three attributes that GTK 4.22's CSS renders: `:opacity` (a
number from 0 through 1), `:shadow` (a CSS `box-shadow`) and `:backdrop-blur` (a
CSS length such as `"12px"` or a number of pixels, emitted as
`backdrop-filter: blur(...)`).  They sit beside the existing colours, weights,
slants, padding and radii, so a mode still describes any surface it draws.

## Appearance is one transformation of the faces the core already has

`apply-appearance!` rewrites the session's face registry rather than adding a
second palette:

- `frosted-glass` converts every surface face's hex background into an
  `rgba(...)` colour, with the alpha `chrome-opacity` selects, and adds the
  `blur` pixels' `backdrop-filter` to the surface faces that do not name their
  own;
- `accent-color` replaces the accent faces' foreground (the URL, the pinned tab,
  the mode, a link and the prompt title);
- `interface` `emacs` draws the mode line inverse, the way an Emacs status bar
  reads.

A mode's own redefinition still wins, and a reload that changes the appearance
rebuilds the sheet from the default faces with the mode's own faces copied over,
so turning the glass off restores the table's colours.

## The interface row chooses the chrome's arrangement

The new `interface` row (browser or emacs) and the existing `strip-position` and
`strip-width` rows are drawn by the window now.

A new `chrome.layout` event carries the interface, the strip position and the
strip width; the window keeps the tab strip, the page and the bottom bar as
separate widgets and reparents them for a horizontal strip above the page, a
vertical strip on the left or the right at the configured width, or no strip at
all.

`browser` keeps the strip above the page; `emacs` hides the strip unless the
file names a `strip-position` row itself and draws the inverse mode line.  The
prompt, echo area, mode line's facts and which-key panel are unchanged, so
switching interfaces loses no state.

## The rows, and what a reload does with them

| Row | Type | Default | Meaning |
| --- | --- | --- | --- |
| `interface` | `browser`, `emacs` | `browser` | the chrome's arrangement |
| `frosted-glass` | `#t` or `#f` | `#f` | translucent surfaces with a backdrop blur |
| `blur` | integer 0-64 | `12` | the blur radius in pixels |
| `chrome-opacity` | integer 20-100 | `85` | the surfaces' opacity percentage |
| `accent-color` | CSS text | `""` | the accent; empty keeps the built-in one |

`M-x reload-config` reads the file again and recomputes the faces and the layout
from the rows now named, sending a new `faces.changed` and `chrome.layout` only
when the values differ: a reload that changed nothing sends nothing.

## What it costs the wire

The window state line grows one optional `layout` field (interface, strip
position, strip width), defaulting to the browser arrangement, so an older
window reads a newer line and an older host's line is still drawable.

The fixture `protocol/fixtures/window-state.jsonl` and `docs/port-contract.org`
move with it, and the socket gains one coalescible core-to-host event,
`chrome.layout`.  No protocol version changes.

## Checks

The tree is `0.50.0`.  What ran, and what it said:

- `maak fmt`, `maak lint` (clippy over every target with warnings denied, sift
  lint and the portability lint), `maak tiers` (the host checked against the
  macOS and Windows platform crates), `maak build` and `maak release-check`
  passed;
- the Rust suite is 671 tests passed and 0 failed, including the new
  `chrome.layout` state, host and protocol tests and the updated window-state
  fixture;
- the Veritas suite is 718 tests and 3,296 assertions across 45 files, all
  green, including the new face-vocabulary, appearance-reload and layout tests;
- `maak docs` read 78 commands and 343 public exports and found nothing to
  report;
- the WebKit conformance suite, the CEF checks and the demo film were not run
  for this release: the changes are in the chrome's core value, its face
  stylesheet and the GTK layout, and the tree's checks above need no engine and
  no display.

# v0.49.0 -- a README you can read, and a film that shows the browser

This is `v0.49.0`.  No browser behaviour changed: the README's status section
was a wall of one paragraph that recounted every release, and the demo film
could only be made on a machine that could link Chromium.  Both are fixed, and
the GIF in `resources/` is re-shot.

## The README says what anansi is now, in one screen

The status section had grown into a single paragraph of every release from
`v0.17.0` to `v0.48.0`.  It is now: one sentence about what anansi is today and
where the history lives (the [release notes](release-notes.md) and the
[roadmap](roadmap.md)), a bullet list of what works -- browse, the
keyboard, live reload, pages, two engines, the window, install and check -- and a
short list of what is not here yet, named rather than implied.  124 lines to 51,
and no version by version replay: that is what the release notes are for.

## The film drives either engine, and its steps are chords (ADR-070)

`scripts/demo-gif.scm` demanded a CEF distribution, built the host for
`cef-runtime` and clicked a fixed coordinate to follow a link.

It now takes `ANANSI_ENGINE` the way `maak window` does -- `chromium` (the
default) needs the pinned CEF distribution, `webkit` needs WebKitGTK 6.0 and no
CEF -- and the manifest beside the GIF records which engine made it.

Two measurements came out of running it against WebKit, and both are in the ADR:

- **a click is a coordinate.**  The page area is 1280x800 in a 1280x1080
  surface: Chromium fills the pane and WebKit centres the page in it, so the
  fixed click at (1068, 100) landed 145 pixels above the button it was aimed at.

  The film is keyboard-driven now -- the child tab is opened with
  `M-x tab-new <url>` instead, which is the command a person would type.
- **a per-view window can take the focus.**  WebKitGTK's adapter gives each view
  a GTK window (ADR-064), so a second view means a second window and a chord
  sent with XTEST went to whichever window held the focus.

  The film now raises and focuses the chrome window before every chord.

## The film is longer in scenes and shorter in seconds

Twelve scenes in 19.4 s at 12 fps, where the old film was nine scenes in 23.0 s:
shorter holds, a shorter settle before each capture, and three new scenes --

- **which-key**: a held `C-x` shows the panel of what the prefix leads to
  (`2 split-window-below`, `3 split-window-right`, `C-+ zoom`, `h visit-tree`,
  `o other-window`, `t + more`);
- **zoom**, `M-x zoom 1.6` and back to the page's own size;
- **the config edited under the running browser**: the film flips
  `(anansi! 'theme 'dark)` to `'light` in the file the browser is running from and
  runs `M-x reload-config` -- the chrome turns light with the window still there,
  and the reloaded page shows the row that did it.

The released GIF was shot with `ANANSI_ENGINE=webkit` on a machine that cannot
link CEF; the manifest says `engine: webkit`.  The script's default is still
Chromium.

## What is not here

- **No browser change at all.**  The engine adapters, the host, the core, the
  protocol and every capability row are as `v0.48.0` left them.
- **No film of the WebKit-only features** (the accessibility export, devtools) and
  no CI job that re-shoots the GIF: it stays a maintainer's tool (ADR-070).
- **The demo film no longer shows a mouse click**: clicking is covered by the
  host's tests and by the probe's scripted pointer press on a `target`_blank=
  link.

## Checks

The tree is `0.49.0`.  What ran, and what it said:

- `maak lint` (clippy over every target, sift and the portability lint), =maak
  build=, `maak tiers` and `maak release-check` passed; the Rust suite is 664 of
  668 with the four crawl tests that need the pinned `araneola`'s Guile
  dependencies on the load path, as in the last three releases.
- `maak conformance-webkit` passed its 13 checks with one named skip and =maak
  webkit-probe= its 29 (28 with an accessibility bus running, the one failure the
  permission check that needs an audio capture device this machine has none of),
  exactly as `v0.48.0` left them.
- The film ran end to end with `ANANSI_ENGINE=webkit` under a private Xvfb:
  twelve scenes, 19.4 s, 12 fps, 960 wide, 903 kB, manifest and SHA-256 beside it.

# v0.48.0 -- M9-03: a filter compiled once, and tracking prevented by default

This is `v0.48.0`.  It closes M9-03: WebKit's content blocker now keeps what it
compiles, every view's session carries WebKit's Intelligent Tracking Prevention,
and the ephemeral path has the checks that make it worth having.

## A filter is content-addressed, and loaded before it is compiled (ADR-069)

The adapter's saved filter was already named by a hash of its own JSON
(`anansi-rules-<hash>`), and every install compiled the rule list again and
rewrote the same file.

`webkit_user_content_filter_store_load` exists beside `save`, so the install is
now: the identifier in force is the same one -- nothing to do; a different one
-- load it, and compile only when the store has nothing under that name; a rule
set that replaces another removes the saved filter it replaced; clearing the
rules removes the saved filter **and** takes the filter off every view, so a
cleared bundle leaves nothing behind in the profile and no view keeps blocking.

A fresh engine handed the same rules loads the file rather than writing it,
which is the restart path.

## Intelligent Tracking Prevention is on, deliberately

`webkit_network_session_set_itp_enabled(TRUE)` is now called for every view's
session -- ephemeral or not.

WebKitGTK's default is off, so this is a decision: the core's blocklist is the
user's explicit policy and ITP is the engine's own cross-site tracking
prevention, which needs no policy bundle to work and which Safari ships on by
default.

The trade-off WebKit documents is named in `docs/security.org` rather than
discovered later: while ITP is on, a `NO_THIRD_PARTY` accept policy is ignored
and ITP's statistics decide; this tree sets no accept policy of its own.

There is no switch for it in this release, and ADR-069 says why rather than
hiding it: turning it off would be an `Engine` contract addition and a design
question (policy or per-site exception?), and M9's "no core change" criterion is
worth more than a hypothetical toggle.

## The probe, and what it asserts

Three new checks and one extended, all against local listeners and with no
network:

- "an unchanged rule set reuses its saved filter and a changed one replaces it"
  reads the store directory before and after each install: one file after the
  first, the same file with the same length and modification time after the same
  rules again and after a fresh engine is handed them, one **different** file after
  a changed rule set, and an empty directory after clearing.
- "a block rule keeps a request to its host from reaching its listener, and
  clearing it lets the request through again" adds the clearing half: after
  `set_intercept_rules(&[])` the request must arrive at the listener, which is the
  filter off the view and not only out of the store.
- "the view's network session has tracking prevention on" asks the session itself
  (`is_itp_enabled`) through one inherent accessor on `WebKitEngine`; the `Engine`
  trait is untouched.
- "a cookie set in one view is not visible in another" sets a cookie through one
  view's page and reads `document.cookie` back from a second view on the same
  origin -- the cross-view isolation that makes per-view sessions worth having.

`maak webkit-probe` is 29 checks.

## The capability evidence

Section 3.6's `cookies / clear storage / proxy` row now names ITP and the
cross-view cookie check; `request blocking / header rewrite` names the store
reuse and the clearing check beside the block one.  `anansi --capabilities` prints
both.  The core, the host and the protocol are untouched.

## What is not here

- **A switch or per-site exception for ITP** (ADR-069's "what this does not
  decide"), and ITP's summary report in the core's UI.
- **Content-blocker store sharing across profiles** and an `ANANSI_CACHE_DIR`
  retention policy.
- **WebKit's budgets on Linux** (#38), the **native widget in the chrome window**
  (#36), **the `webkit-webdriver` decision** (#40) and the
  video/IME/fractional-scale/memory checks (#41).
- **Nothing about the request actions WebKitGTK does not apply changed**: upgrade,
  redirect and header rewrite are still refused by name (ADR-068).

## Checks

The tree is `0.48.0`.  What ran, and what it said:

- `maak lint` (clippy over every target, sift and the portability lint), =maak
  build=, `maak tiers` and `maak siblings` passed, and clippy with
  `webkit-runtime` on is clean.
- The Rust workspace is 668 tests across 91 test binaries: 664 passed, 4 failed
  -- the crawl tests in `host/crates/anansi-host/tests/m6_06.rs`, which need the
  pinned `araneola`'s own Guile dependencies on the load path; this shell does
  not carry them.

  The core's Veritas suite is 680 tests and 3,153 assertions over 45 files with
  the same 7 files failing as on trunk before this change.
- `maak fmt-check`'s `sift format --check` half and `maak docs`'s API-reference
  half are red on trunk in this shell for the reasons the last two releases named
  (formatting drift in untouched core files; `docs/api.org` stale under a `C`
  locale); neither names a line this change wrote.
- `maak webkit-probe` passed 28 of its 29 checks against real WebKitGTK 6.0 with
  an accessibility bus running: all four new checks are green, and the one
  failure is the permission check, which needs an audio capture device this
  machine has none of.

  (In a shell with no accessibility bus the accessibility check fails too, with
  a sentence naming the bus -- the checks no longer run in that shell.)
- `maak conformance-webkit` passed 13 conformance checks with one named skip,
  unchanged.

# v0.47.0 -- M9-08: WebKit's request rules, measured

This is `v0.47.0`.  It settles Section 3.6's `request blocking / header rewrite`
row for WebKit by measuring what the engine does instead of reading the format's
prose — and the measurement found a bug in the block rule this adapter has been
shipping since `v0.43.0`.

## A block rule that blocked the wrong thing (ADR-068)

WebKit's content-blocker trigger has `if-domain` and `url-filter`, and they
answer different questions.  `if-domain` is about the **top-level document's**
domain; `url-filter` is matched against the request's URL.

The adapter built its block rules with `if-domain`, so a rule for `ads.example`
meant "block everything while you are on ads.example":

- a page on another host that embedded a subresource from the blocked host was
  left alone — which is what a blocklist is mostly for;
- and the navigation to the blocked host itself was blocked only because that
  page's own domain was the host.

The trigger is now `^[a-zA-Z][a-zA-Z0-9+.-]*://([^/?#]*\.)?<host>[:/?#]` in
`url-filter`, which is the contract's "the host is the pattern or a subdomain of
it" said where the engine reads it.

Measured against local listeners: a subresource to the named host never arrives,
and the page from another host still loads.  (The filter's own grammar refused
alternation — **"Disjunctions are not supported yet"** — so the authority ends
with one character class.)

## make-https and modify-headers are parsed and not applied

WebKit's content blocker **has** the actions this row was refused for:
`libwebkitgtk-6.0.so` carries the parser for `make-https` and `modify-headers`
(with `request-headers` / `response-headers`, `set` / `append` / `remove`, and a
required `priority`), and the rule list saves without complaint.

WebKitGTK 2.50.3 then applies neither of them: an `http://` navigation and a
subresource whose host matched a `make-https` rule both went out as plain HTTP,
and a request matching a `modify-headers` rule arrived at the listener with no
rewritten header.

There is no `redirect` action in the format at all, and the other routes are
closed: `WebKitPolicyDecision` has `use`, `use_with_policies`, `ignore` and
`download`; `webkit_navigation_action_get_request()`'s own documentation says
modifications to the request it returns are not taken into account;
`webkit_uri_request_get_http_headers` is a read-only view of a copy.

So `upgrade`, `redirect` and `headers` are refused by action name, each with its
own measured reason in the sentence, and a rule set that holds one is refused
whole — the block rules beside it are not installed either, because a policy
half-applied is one nobody wrote.

The one API that can rewrite a request in flight is
`WebKitWebPage::send-request`, which lives in the **web process extension**
interface: a shared library inside the sandboxed web content process, with a
rule channel from the UI process.

ADR-068 names that route as the follow-up it is, rather than implying the row is
finished.

## The probe proves the block, with a control

`webkit-probe` now loads a page on `localhost` that embeds one image from
`127.0.0.1`: with no rule in force the image's listener must be reached, and
with a block rule for the image's host it must stay empty while the page still
loads.

Each load embeds a fresh image URL so the page cache cannot answer for the
engine, and the two hosts are two origins on one machine, so nothing leaves it.
A second check requires an `upgrade`, `redirect` and `headers` rule each to be
refused with its action's name.  The probe is 26 checks.

## The capability row

Section 3.6's `request blocking / header rewrite` stays `negotiated` for WebKit,
and its reason now says what works: block rules match the host a rule names,
subresources included; `make-https` and `modify-headers` are parsed and not
applied; there is no redirect action.

`anansi --capabilities` prints that, and the probe's two checks are the
evidence.

## What is not here

- **Content-blocker store reuse, a blocked-request counter and ITP** (#39).
- **A web process extension** — the route that would apply all four actions.
- **WebKit's budgets on Linux** (#38), **the native widget in the chrome window**
  (#36), **the `webkit-webdriver` decision** (#40) and the
  video/IME/fractional-scale/memory checks (#41).
- **Nothing on Chromium's side changed**: its resource handler applies all four
  actions already, and the core and the protocol are untouched.

## Checks

The tree is `0.47.0`.  What ran, and what it said:

- `maak lint` (clippy over every target, sift and the portability lint),
  `maak build`, `maak tiers` and `maak siblings` passed, and clippy with
  `webkit-runtime` on is clean.
- The Rust workspace is 668 tests across 91 test binaries: 664 passed, 4 failed,
  and the four are the crawl tests in `host/crates/anansi-host/tests/m6_06.rs`,
  which need the pinned `araneola`'s own Guile dependencies (`(scriba auto)`,
  `(htmlprag)`) on the load path; the shell this was built in does not carry
  them.
- The core's Veritas suite ran 680 tests and 3,153 assertions over 45 files, and
  7 files failed — the same seven, with the same totals, on trunk before this
  change.  The core itself is untouched.
- `maak fmt-check`'s `sift format --check` half reports a formatting difference in
  core files this change does not touch, and `maak docs`'s API-reference half
  reports `docs/api.org` stale in a `C` locale; both are true of trunk as it
  stands in this shell.
- `maak webkit-probe` passed 25 of its 26 checks against real WebKitGTK 6.0: the
  two request-rule checks are green, and the one failure is the permission check,
  which needs an audio capture device this machine has none of.
- `maak conformance-webkit` passed 13 conformance checks with one named skip,
  unchanged.

# v0.46.0 -- M9-06: WebKit's page tree, read from the AT-SPI bus

This is `v0.46.0`.  It closes the last of the WebKit adapter's `no` rows: the
page's accessibility tree.  WebKitGTK has no accessibility API to call, so the
adapter reads the tree WebKit already publishes for assistive technology, and
`M-x accessibility-tree` answers with the engine's own tree on WebKit.

The core and the protocol are unchanged.

## The tree is not a WebKit call, it is on the session bus (ADR-067)

`webkitgtk-6.0`'s public headers contain no accessibility declaration at all,
and `libwebkitgtk-6.0.so` exports no accessibility symbol: WebKit's page tree is
internal (`WebCore::AccessibilityAtspi`).

The inspector protocol has no accessibility domain and W3C WebDriver — which
`WebKitWebDriver` implements — has no accessibility endpoint, so neither of the
other two routes exists either.

What does exist is the AT-SPI bus.

WebKit publishes the page's `org.a11y.atspi.Accessible` objects there for screen
readers, and the adapter now walks them the way a screen reader does:
`org.a11y.Bus.GetAddress` on the session bus, the registry's application list,
`GetConnectionUnixProcessID` to pick this process's application, that
application's windows, and the node WebKit publishes for the view in its own
object namespace, whose subtree is the page.

Nothing is queried through the page's DOM, no script runs in the page and no
HTML is parsed (invariant 1): the export is the engine's own answer, read from
the bus.

Three measurements made the walk what it is, and all three are in the ADR:

- **the page's nodes are served by the web content process**.

  The window's accessible objects are on this process's connection and the
  page's are on the web content process's, so every `GetChildren` reference has
  to be followed with its own bus name and path; a walk that assumes one
  connection fails with "Object does not exist".
- **`GetRoleName` is empty on most of WebKit's own objects**, and
  `GetLocalizedRoleName` answers instead, so both are asked; the numeric role is
  exported beside the name as `role_id`, because a role's name belongs to a
  version of the accessibility specification and the number is what the engine
  said.
- **the window's objects are answered by this process's GLib main context**, so
  a synchronous D-Bus call made on that thread waits for a reply only that
  thread could send: `Properties.Get(Name)` on our own application root times
  out at five seconds when the context is not pumped.

  The walk therefore runs on a thread of its own while the adapter's thread
  pumps, the same shape every other wait in the adapter has.

## The export, the capability row and the probe

`Engine::accessibility_tree` answers JSON: ={"source": "at-spi", "engine":
"webkit", "role", "name", "children": [...], "truncated"}=, with each node
`role`, `role_id`, `name`, an optional `description` and its `children`.

The walk is capped at 1200 nodes and depth 40 and says `truncated` when it
stops, so a large page cannot block a frame's thread.

A session with no accessibility bus gets a sentence — no session bus, no
accessibility bus, no application for this process, no window with this view's
title, no node in WebKit's namespace — and never an empty tree that looks like
an empty page.

Each view's window is now titled `anansi webkit view <handle>`, which is how a
view is found on the bus when the engine has several and what a screen reader
announces.

`EngineCapability::AccessibilityTree` joins the supported set, and Section 3.6's
`accessibility tree` row for WebKit is `yes` with the walk and the probe check
as its evidence; `anansi --capabilities` prints both.

`webkit-probe` adds "a page's accessibility tree carries the heading, the link
and the button": it loads a real page, asks the engine for the tree, parses it
and requires a `heading` named `Hello heading`, a `link` named `A link` and a
`button` named `Press me` in it, with the export naming its source and not
truncated.

The probe is 25 checks.

## What is not here

- **Chromium's accessibility row is still `no`.**  CEF's accessibility needs a
  runtime flag and an export path this tree has not taken (#31 named it, #10 owns
  the screen-reader work).
- **Request rules are still block only.**  Block rules go through
  `WebKitUserContentFilter` and upgrade, redirect and header rewrite are refused
  by name, so the row stays `negotiated` (#37).
- **No native WebKit widget in the chrome window** (#36), *no WebKit budgets on
  Linux* (#38), **no content-blocker store reuse or ITP** (#39); the
  video/IME/fractional-scale/memory checks are #41 and the `webkit-webdriver`
  decision is #40.
- **The export is data, not action.**  No events, no geometry, no states and no
  actions: a screen reader acting on the page uses its own channel to the bus.

  The tree is also not cached between calls, because a stale tree is a wrong
  answer to "what is on the page now".

## Checks

The tree is `0.46.0`.  What ran, and what it said:

- `maak lint` (clippy over every target, sift, and the portability lint),
  `maak build`, `maak tiers` and `maak siblings` passed.
- The Rust workspace is 668 tests across 91 test binaries: 664 passed, 4 failed,
  and the four are the crawl tests in `host/crates/anansi-host/tests/m6_06.rs`,
  which need the pinned `araneola`'s own Guile dependencies (`(scriba auto)`,
  `(htmlprag)`) on the load path; the shell this was built in does not carry
  them, and the failure names them.
- The core's Veritas suite ran 680 tests and 3,153 assertions over 45 files, and
  7 files failed (`history-file`, `checks`, `page-tree`, `session`, `crawl`,
  `privacy`, `session-file`) — the same seven, with the same totals, on trunk
  before this change, in the same shell.
- `maak fmt-check`'s `sift format --check` half reports a formatting difference
  in core files this change does not touch, and `maak docs`'s API-reference half
  reports `docs/api.org` stale in a `C` locale, where the generator writes `?`
  for the middle dot the file holds.

  Both are true of trunk as it stands in this shell; neither names a line this
  change wrote.
- `maak webkit-probe` passed 24 of its 25 checks against real WebKitGTK 6.0: the
  new accessibility check is green, and the one failure is the permission check,
  which needs an audio capture device this machine has none of (GStreamer
  reports no `appsink` and no capture device, and the page ends on
  `OverconstrainedError`).

  It failed the same way before this change.
- `maak conformance-webkit` passed 13 conformance checks with one named skip,
  unchanged.

The version is one number in four places (`Cargo.toml`, `core/anansi/api.scm`,
`guix.scm` and the release-notes heading) with `default.nix` carrying the same,
and `maak release-check` refuses any copy that disagrees.

# v0.45.0 -- M9-05: WebKit prints a page to PDF without a dialog

This is `v0.45.0`.  It closes another of the gaps the WebKit adapter named in
`v0.43.0`: `print / PDF / screenshot` stops being `negotiated`, because the
adapter now writes a real PDF headlessly through the library it already binds.

The change is one adapter method, one host arm and one probe check, and it
settles Section 3.6's print row for WebKit.

## A headless PDF writer on WebKit (ADR-066)

`WebKitPrintOperation` wraps a `GtkPrintOperation`, and `v0.43.0` stopped at its
dialog: `run_dialog` opens a print window and a runner in CI has no one to click
it.  The same operation has a second entry point, `print()`, that opens no
dialog.

It runs the underlying `GtkPrintOperation` to completion, and GTK's "Print to
File" backend writes a PDF to a URI named in the print settings.

`WebKitEngine::print_pdf(view, path)` now builds one for the view's
`WebKitWebView`, sets a `GtkPrintSettings` with printer `Print to File`,
`GTK_PRINT_SETTINGS_OUTPUT_FILE_FORMAT` `pdf` and
`GTK_PRINT_SETTINGS_OUTPUT_URI` `file://<path>`, and calls `print()`.

The operation's `finished` and `failed` signals fill one shared slot and the
default GLib main context is pumped until it does or the deadline passes; a
finished operation that wrote nothing, or wrote something that does not start
with `%PDF-`, is a named refusal rather than a success (ADR-066).

## The host and the capabilities

`Browser::save_page`'s WebKit arm routes `kind: pdf` to `print_pdf` and =kind:
screenshot= to `save_screenshot`, the same two calls Chromium's arm makes, so
the core still chooses the kind from the path's suffix and there is one writer
per format.

Section 3.6's `print / PDF / screenshot` row for WebKit is `yes`, with evidence
naming both the BMP snapshot and the headless PDF; `EngineCapabilities` is
unchanged, because print is a control-plane row and not a view-seam capability.

The CLI test that pins the WebKit print row now requires `yes` and evidence that
names both formats.

## The probe is the proof

`webkit-probe` adds one check, "a headless print writes a PDF": it prints the
real scenario page through `print_pdf`, reads the file back and requires it to
begin with `%PDF-`.  `maak webkit-probe` passed its **24 checks** against real
WebKitGTK 6.0 -- the 23 that `v0.44.0` had plus the headless PDF.

## What is not here

- **No accessibility tree.**  The row stays `no` on both engines: neither adapter
  exports the page's tree yet (#35).
- **Request rules are still block only.**  Block rules go through
  `WebKitUserContentFilter` and upgrade, redirect and header rewrite are refused
  by name, so the row stays `negotiated` (#37).
- **No native WebKit widget in the chrome window** (#36), *no WebKit budgets on
  Linux* (#38), **no content-blocker store reuse or ITP** (#39), and the
  video/IME/fractional-scale/memory checks are still #41 and the `webkit-webdriver`
  decision is #40.
- **No page-setup UI.**  There is no print dialog, so there is no page size, margin
  or scale choice in this slice; GTK's defaults are what a saved PDF has.
- **Nothing about Chromium or the gate changed.**  CEF's print row was already `yes`,
  `cef-runtime` and `webkit-runtime` are still off by default, and `maak ci` still
  needs neither engine.

## Checks

The tree is `0.45.0`.  `maak ci` is green: `maak fmt-check`, `maak lint`,
`maak docs`, `maak build`, `maak tiers`, `maak unit` and `maak siblings` all
passed.  The core is unchanged: 45 files, 56 suites, 712 tests and 3,245
assertions.  The Rust workspace is 668 tests across 91 test binaries, 0 failed.

`maak webkit-probe` passed its **24 checks** against real WebKitGTK 6.0, the
newest being the headless PDF, and `maak conformance-webkit` passed *13
conformance checks with 1 named skip* (unchanged).

The version is still one number in four places (`Cargo.toml`,
`core/anansi/api.scm`, `guix.scm`, the release-notes heading) with `default.nix`
carrying the same, and `maak release-check` refuses any copy that disagrees.

# v0.44.0 -- M9 continues: WebKit's first gaps closed

This is `v0.44.0`.  It keeps M9 going and closes the first of the gaps the WebKit
adapter named in `v0.43.0`: devtools and permissions stop being `no` and
`negotiated`, a document-start preload becomes a real engine capability instead of
a blanket refusal, download cancellation gets its check, the WebKitGTK the machine
holds gets a version report, and `ANANSI_ENGINE` chooses the engine `maak browse`
and `maak window` drive.

## Devtools on WebKit is yes

The adapter enables WebKit's developer extras on each view, and
`open_devtools(view)` calls `WebKitWebInspector::show()`.

The call needs WebKit to create an inspector view, so the adapter holds the
`WebViewBase` wrapper alive while it checks for one -- a `show()` that answers
nothing is a refusal and not a success.

The probe has a check of its own, "the Web Inspector opens and creates an
inspector view", and Section 3.6's `devtools` row is `yes` for WebKit;
`EngineCapability::Devtools` is `yes` as well.

Chromium's `devtools` row is still `no` and its capability is still `no`.  Nothing
about CEF changed in this release, and `M-x devtools` on Chromium still refuses
with `capability-missing` and `devtools` in the reason.  The accessibility tree
stays `no` on both engines.

## Permissions on WebKit is yes, and it used to be negotiated

The row answered `negotiated` because nothing proved a request was resolved.

`v0.44.0` proves it: the adapter enables the media stream, a page's
`permission-request` queues a `WebKitPermissionRequest`, and `apply_permission`
resolves that queue -- including a decision that was stored before the request
arrived, which is the ordinary case when the core has already answered.

The probe loads a `getUserMedia({audio:true})` page on two local origins:
`apply_permission(..., "microphone", false)` makes the page reject with
`NotAllowedError`, and `apply_permission(..., "microphone", true)` lets the
request past the permission step.

A machine with no microphone can still fail the request after that step, which
is not a permission denial and is not what the probe checks.  Section 3.6's
`permissions` row and `EngineCapability::Permissions` are both `yes`.

## A new engine capability: document-start preloads (ADR-065)

`EngineCapability::Preload` (report name `preload`) joins the engine contract in
`anansi-view` and means "the engine can run a script in a document before the
document starts".

The set now has fifteen capabilities, in the order a report prints them:
navigate, reload, stop, zoom, evaluate, **preload**, find, forwarded-input,
frames, video, accessibility-tree, permissions, devtools, proxy, storage.

The `Engine` trait gains a defaulted `set_preload_scripts(view, scripts)`: it
installs scripts to run in every document of that view before the page's own
scripts, **replacing** any previous set; an empty slice removes them; and an engine
without the capability refuses a non-empty slice with `EngineError::Unsupported`
naming `Preload`.

The host's half is `Browser::set_policy`, which no longer refuses every
`document-start` content rule.

It asks the engine for the `Preload` capability: an engine without it still gets
the same `capability-missing` with `content` in the reason and the same sentence
that says the rule must use `document-end`, so ADR-059 still stands for
Chromium.

An engine that answers gets the rules compiled into preload scripts (each rule's
file is read at policy-set time, not per document), installed on existing
non-suspended views when the content changes, installed on a new view in
`view.create`, restored on a suspended view in `view.resume`, and cleared by an
empty list when the bundle drops the rule.

`document-end` rules still run through `evaluate` after the load and skip the
`document-start` ones, so a rule has one path.

WebKit implements it with the view's `WebKitUserContentManager`:
`remove_all_scripts()` and then one
`UserScript::new(source, AllFrames, Start, ...)` per script.

The probe sets `window.__anansiPreload` to the string `'yes'` and loads a page
whose inline script builds its title from that value; the check requires the
title to be `preload:yes`, which the page can only produce if the preload ran
before its inline script, and then clears the set and requires the next load to
report `preload:undefined`.

The scripted double answers `Preload` `yes` by default and `set_preload_scripts`
records the call as `Received::PreloadScripts` (the view and the script list); a
mock built with `anansi_engine_mock::without(EngineCapability::Preload)` still
refuses, so both halves of the host's rule have a test.

The host's unit tests cover the refusal, the forwarding on view create, the
absence of a second evaluation after the load, and the clearing when the bundle
drops the rule.

Chromium still answers `Preload` `no` and its Section 3.6
`evaluate script, preload scripts` row stays `no`; WebKit's row is `yes`, on the
evidence of the probe check.

## Download cancellation is tested on WebKit

The probe starts a slow `Content-Disposition` attachment, waits for an
in-progress report, cancels by id, requires a `Cancelled` terminal report, and
requires a second cancel to be refused.

The adapter only attaches a URL to the cancel report when it has one, because a
cancelled download may have no URL to name.

## The WebKitGTK version is reported

`anansi-engine-webkit::version()` asks the library this build links --
`webkit_get_major_version`, `_minor_` and `_micro_` -- and answers `None` in a
build without the `webkit-runtime` feature, so the answer is what the machine
that renders the page holds and not a pin or a `.pc` file (ADR-058's rule,
applied to the second engine).

`anansi --doctor` gains a `"webkit"` object with `adapter` (bool), `version`
(omitted when absent) and `reason` (omitted when present), and the WebKit entry
of `--engines` and `--doctor` carries `version` when there is one.

The CLI tests are feature-aware: a build with `webkit-runtime` reports WebKit
available, and one without reports it absent naming the feature.

## `maak browse` and `maak window` choose the engine with `ANANSI_ENGINE`

`ANANSI_ENGINE` selects the engine both tasks drive, defaulting to `chromium`:
`ANANSI_ENGINE=webkit maak window` puts WebKitGTK 6.0 behind the same window and
page surface, and `maak browse` likewise.  A name that is neither `chromium` nor
`webkit` is refused by name.

The untouched CEF default path still requires `ANANSI_CEF` or the standard
cache, and the WebKit path requires `webkitgtk-6.0.pc` on pkg-config's path.
`maak webkit`, `maak webkit-probe` and `maak conformance-webkit` are unchanged.

## What is not here

- **No accessibility tree.**  The row stays `no` on both engines: neither adapter
  exports the page's tree yet, so `M-x accessibility-tree` refuses by name.
- **No headless PDF writer.**  `print/PDF/screenshot` stays `negotiated`: a BMP
  screenshot is `yes` (the snapshot), and a PDF would need WebKit's print dialog,
  so a `.pdf` destination is refused with a reason on WebKit.
- **Request rules are still block only.**  Block rules go through
  `WebKitUserContentFilter` and upgrade, redirect and header rewrite are refused
  by name, so the row stays `negotiated`.
- **No native WebKit widget in the chrome window.**  The WebKit view is still the
  host-side off-screen view plus the page surface; embedding the widget in
  `anansi-window` crosses that process boundary (ADR-043) and is follow-up work.
- **No preloads on Chromium.**  A `document-start` content rule there is still
  refused with `capability-missing` and `content` in the reason (ADR-059).
- **No WebKit budgets on Linux, and no macOS WKWebView.**  WebKit's budgets are
  M9's own gate (Section 7) and the WKWebView adapter is M10.
- **Packaging tasks were not run for this release.**  `maak guix-package` and =maak
  nix-package= are not claimed as run here.

## Checks

The tree is `0.44.0`.  `maak ci` is green: `maak fmt`, `maak lint`, `maak docs`,
`maak build`, `maak unit`, `maak tiers` and `maak siblings` all passed.  The core
is unchanged: 45 files, 56 suites, 712 tests and 3,245 assertions.  The Rust
workspace is 668 tests across 91 test binaries, 0 failed.

`maak webkit-probe` passed its **23 checks** against real WebKitGTK 6.0 -- the
19 that `v0.43.0` had (load and failure events, evaluate, find and scroll, zoom,
frame and pixels, BMP screenshot, typing into a focused field, injected style,
new-tab request, an attachment download written and read back, per-origin clear
storage, proxy, block filter and refused header rule) plus the document-start
preload, download cancellation, the inspector and the permission deny/allow
pair.

`maak conformance-webkit` passed **13 conformance checks with 1 named skip**
(unchanged).  `maak webkit` still drives a real WebKitGTK page through the
launcher, the host and the core, and its mode line settles with the engine
`webkit`.

The sandbox was on for every run: bubblewrap enabled and
`WEBKIT_DISABLE_SANDBOX` unset.

The version is still one number in four places (`Cargo.toml`,
`core/anansi/api.scm`, `guix.scm`, the release-notes heading) with `default.nix`
carrying the same, and `maak release-check` refuses any copy that disagrees.

# v0.43.0 -- M9 starts: the WebKit adapter

This is `v0.43.0`.  It opens M9 with a second engine in the tree: an adapter that
implements the same view seam Chromium does, over WebKitGTK 6.0 on GTK 4.

## The crate, and the feature that keeps the gate browserless

`host/crates/engine-webkit` (package `anansi-engine-webkit`, crate
`anansi_engine_webkit`) implements `anansi_view::Engine` over WebKitGTK 6.0
through the `webkit6` 0.6.1 bindings on GTK 4.  The real adapter sits behind a
`webkit-runtime` feature that is off by default, exactly as `cef-runtime` gates
Chromium's: `maak ci` needs no WebKitGTK, and without the feature the crate
still compiles and answers its capabilities and its availability with a named
reason.

A build with the feature and no library on the machine is unavailable with the
library's own sentence.

## One view, one WebView, one minimized window (ADR-064)

The M9-01 spike's decision is an **in-process** GTK 4 `WebKitWebView` owned by
the host on its main thread
([ADR-064](adr/064-the-webkit-adapter-is-an-in-process-gtk-view.md)). Each view
is a WebView in a fixed-size, undecorated, **minimized** GTK window, so the GTK
surface is mapped -- a snapshot fails without one -- and is not in the user's
face.

The host runs a current-thread tokio runtime (ADR-042's shape) and pumps the
default GLib main context from its frame clock and from the engine calls that
need progress; WebKitGTK has no CEF-style external message pump to call.

A frame comes from `webkit_web_view_get_snapshot`, whose `GdkTexture` is
`B8g8r8a8Premultiplied`: the adapter downloads it to premultiplied BGRA and
resamples it to the contract's `device_size(rect, scale)`, and from there it is
the path that already existed -- the host writes it into the view's page surface
and the window composites it (ADR-044).

The sandbox stays on: WebKitGTK's bubblewrap sandbox runs, and
`WEBKIT_DISABLE_SANDBOX` is never set.

Each view gets its own ephemeral `NetworkSession`, so a per-view proxy
(`WebKitNetworkProxySettings`) and per-view cookies and storage are the engine's
own facilities rather than a shared jar with a filter in front of it.

`ANANSI_CACHE_DIR` is honoured as the data directory when the session is not
ephemeral.

## What the spike had to get right

- **A snapshot needs a mapped surface.**  An unmapped window loads a page,
  evaluates script and reports its title and URL, and
  `webkit_web_view_get_snapshot` fails.

  That is what the minimized window is for.
- **A failed load that returns true is not a handled load.**  WebKit then
  reports `Started`, `load-failed`, and `Finished` with an **empty** URI.

  The adapter reports `Failed` by name and ignores the trailing empty-URI
  `Finished` that follows its own failure.
- **Stopping a load reports `Finished` with an empty URI too.**  The adapter answers
  the terminal load event the contract promises and does not read the empty URI as
  the page's address.
- **Counting matches with a maximum of 0 answers `G_MAXUINT`.**  That is what
  `WebKitFindController`'s `count_matches` does, so the adapter takes the count
  from `search`/`found-text`, which reports the real number of matches.
- **Typing is the `InsertText` editing command**, which is how the probe types into
  a focused field and reads the value back.
- **The `create` signal carries the new-tab URL.**

## Pixels, and the seam they belong to

`Bitmap` and `BitmapError` moved out of `anansi-engine-chromium-cef` into
`anansi-view`: premultiplied BGRA is what a frame of the engine contract **is**,
so the type belongs beside the contract.

The chromium crate re-exports both names, so no caller changed, and the host is
now engine-agnostic about engine pixels.

## The host, the CLI and the tasks

`anansi-host` grew a `webkit-runtime` feature that forwards to
`anansi-engine-webkit/webkit-runtime`, an `Engines::WebKit` arm, and
`ANANSI_ENGINE=webkit`.

`--engines`, `--doctor` and `--capabilities` report WebKit's availability from
the build feature plus the library, and print WebKit's Section 3.6 rows from the
adapter's always-compiled capability audit -- the shape Chromium's rows already
had, so a build with no WebKitGTK still prints them.

With the feature off, WebKit is absent with a sentence naming the feature.

The answers, row by row:

- create/destroy, URL/title/load events, inject CSS, find with a match count
  (`WebKitFindController`'s search and `found-text`), zoom and viewport
  (`set_zoom_level`), downloads (a real `Content-Disposition` attachment the
  probe writes and reads back) and cookies/clear storage/proxy are `yes`;
- navigation is `negotiated` for the reason Chromium's is, because back and
  forward are the core's visit tree;
- permissions is `negotiated`, because the adapter connects `permission-request`
  and queues a request for `apply_permission` but no real permission prompt has a
  test in this slice yet;
- request rules are `negotiated`, since block rules are applied through
  `WebKitUserContentManager`/`WebKitUserContentFilter` and upgrade, redirect and
  header rewrite are refused by name;
- print/PDF/screenshot is `negotiated`, since the snapshot writes a 24-bit BMP
  and a PDF would need WebKit's print dialog;
- script is `no` (`evaluate` works, a preload script does not exist, and a
  `document-start` content rule is refused by name as ADR-059 says);
- devtools and the accessibility tree are `no`.

`EngineCapabilities` answers `Video` and `Permissions` as negotiated --
GStreamer's codecs are the system's, and the permission prompt has no test yet
-- and **yes** to every other view-seam capability except accessibility and
devtools, which are `no`.

Three tasks drive it: `maak webkit-probe` (the adapter's own probe binary),
=maak webkit= (the build with the feature, then the launcher, host and core
against a real page, like `maak browse`) and `maak conformance-webkit` (the
conformance suite against real WebKitGTK 6.0, printing a named skip when
`webkitgtk-6.0.pc` is absent, mirroring `maak conformance-chromium`).

WebKit is never a build requirement of the gate: GTK 4.18 is still needed to
build the tree, and WebKitGTK 6.0's development files are optional.

## What is not here

- **No devtools and no accessibility tree.**  Both rows answer `no`: no inspector
  window is hosted and the accessibility tree is not exported yet.
- **No headless PDF.**  `save-page` gets a BMP from the snapshot; a `.pdf`
  destination is refused with a reason on WebKit.
- **No document-start preload.**  `evaluate` works and there is no preload-script
  call, so a `document-start` content rule is refused by name (ADR-059).
- **Block-only request rules.**  Upgrade, redirect and header rewrite are refused by
  name on WebKit; Chromium applies all four.
- **No native widget in the chrome window.**  This slice is the host-side
  off-screen view plus the page surface.

  Embedding a WebKitGTK widget in `anansi-window` means crossing that process
  boundary (ADR-043) and is follow-up work.
- **WebKit is not a build requirement**, and neither is Chromium: `cef-runtime` and
  `webkit-runtime` stay off by default, so `maak ci` links neither engine.

## Checks

The tree is `0.43.0`.  `maak ci` is green: `maak fmt`, `maak lint`, `maak docs`,
`maak build`, `maak unit` and `maak tiers` all passed, with 45 files, 56 suites,
712 tests and 3,245 assertions in the core and 666 tests across the Rust
workspace's 91 test binaries.

`maak conformance`, the engine-free half the gate runs, still passes against the
scripted double with the adapter's unit and capability-audit tests beside it.

`maak conformance-webkit` passed 13 conformance checks (with the one named skip
every real engine has: no engine built without a capability on purpose) and
`maak webkit-probe` passed its 19 checks -- load and failure events, evaluate,
find and scroll, zoom, frame and pixels, BMP screenshot, typing into a focused
field, injected style, new-tab request, an attachment download written and read
back, per-origin clear storage, proxy, block filter and refused header rule --
on this machine against the system WebKitGTK 6.0 runtime with the sandbox on
(bubblewrap, no `WEBKIT_DISABLE_SANDBOX` anywhere in the environment).  =maak
webkit= also ran the real launcher, host and core against a page in WebKitGTK
and the core's mode line settled with the page's title and the `webkit` engine.

The version is still one number in four places (`Cargo.toml`,
`core/anansi/api.scm`, `guix.scm`, the release-notes heading) with `default.nix`
carrying the same, and `maak release-check` refuses any copy that disagrees.

Not in this slice: the follow-ups listed above -- devtools, the accessibility
tree, a headless PDF writer, a document-start preload path, and the native widget
in the chrome window -- plus WebKit's budgets on Linux, which are M9's own gate
(Section 7), and the WKWebView adapter on macOS, which is M10.

# v0.42.0 -- M8-01: anansi installs from Guix and from Nix

This is `v0.42.0`.  It finishes M8 with packaging: the checkout is a package in
two package managers, and a smoke test proves the installed program answers.

## One tree, two recipes

`guix.scm` and `default.nix` install the same layout, and the flake exposes the
second as `packages.<system>.anansi` (and `default`, and `apps`):

- `bin/anansi`, `bin/anansi-host`, `bin/anansi-window` -- the launcher and the
  two siblings it starts (ADR-043);
- `share/guile/site/3.0/anansi/` -- the core, as the `(anansi ...)` modules;
- `share/guile/site/3.0/config/` -- the configuration vocabulary the core
  imports (`(config key-specs)`, `(config budgets)`);
- `share/applications/anansi.desktop` and an icon;
- `share/doc/anansi/` -- the README and the licence.

The launcher is **wrapped**: `ANANSI_CORE_DIR` names the store's core,
`ANANSI_GUILE` the store's interpreter, and `GUILE_LOAD_PATH` carries the site
directory plus `(json)`.

That is what makes an installed `anansi` run: without it the launcher looks for
`core` relative to the working directory, which is right for a checkout and
wrong for a store path.

## What the builds needed that the tree had not said

Two inputs that only a **packaged** build discovers: `sqlite`, because
`rusqlite` links `-lsqlite3` when it is not compiled against its bundled copy,
and a Rust 1.92 or newer, because `gtk4-rs` 0.11 declares that as its minimum --
a Guix release that still ships 1.85 stops in the build phase, so
`maak guix-package` builds through `guix time-machine --channels=channels.scm`,
the same pin the gate runs in.

Both are written down beside the inputs that need them.

## The smoke test, and where it runs

`maak guix-package` and `maak nix-package` build the package and then ask the
**installed** launcher three questions: `anansi --version` (which runs the core,
so it fails unless the wrapper, the load path, the interpreter and `(json)` are
right), `anansi-host --version` (the sibling the launcher starts), and =anansi
--doctor= (the host's JSON report, from a store path).

Each task prints a named skip when its tool is absent.  The flake's
`checks.anansi-smoke` asks the first two from inside a derivation, and a new
**Packaging** job in the CI workflow runs both tasks.

## Checks

The tree is `0.42.0`.  `maak ci` is green: 45 files, 56 suites, 712 tests and
3,245 assertions in the core (the two new ones are the version report's spec),
plus 106 sibling tests.

`maak guix-package` and `maak nix-package` both pass on the machine that cut
this release: each prints the store path it built, and the installed launcher
answers `anansi-core 0.42.0` with both sibling pins beside it,
`anansi-host 0.42.0`, and the host's JSON doctor report.

The version is still one number in four places (`Cargo.toml`,
`core/anansi/api.scm`, `guix.scm`, the release-notes heading) and `default.nix`
carries the same; `maak release-check` refuses any that disagrees.

One bug the packaging found and this release fixes: `anansi --version` crashed
in an installed build, because the version action asked `(siblings pins)` for
its pin list and Guile answers with an **empty module** for a name it cannot
find.

The lookup is now guarded (`pinned-sibling-rows`), the packages install
`siblings/pins.scm`, and a spec asserts both the two rows a checkout answers and
the empty answer for a build that has no pin file.

Not in this slice: no distribution package beyond Guix and Nix (Debian, RPM,
Arch, Void, Flatpak are #13's remaining asks), and the CEF runtime is still
fetched into a cache by `maak cef-fetch` rather than packaged (ADR-041).

# v0.41.0 -- M8-02: the ipc transport's socket becomes the platform's

This is `v0.41.0`.  It closes the last OS seam between `anansi-host` and a
cross-tier build: the socket the host and the core speak the protocol over is now
the platform crate's, so `anansi-ipc` names no OS type either.

## A portable local transport in the contract

`anansi-platform` gains a `local` module: `LocalStream` (a connected stream, as
the framing needs it -- asynchronous read and write, `Unpin`, `Send`, with a
blanket implementation for every type that already is one), `BoxedStream`,
`BoxedConnect` and `LocalListener` (a bound endpoint whose one question is
"accept the next connection").

`Platform` gains `bind_local` (bind the endpoint the host serves on) and
`connect_local_stream` (the asynchronous connect the protocol holds; the
synchronous `connect_local` stays for the REPL client), both refusing with
`io::ErrorKind::Unsupported` by default.

The trait now also requires `Send + Sync`, because a platform value is handed to
code that runs concurrently.  tokio enters the contract for two traits and no
runtime: the contract spawns nothing and owns no clock.

## The protocol crate holds the shape and not the socket

`anansi-ipc` drops `tokio::net::{UnixListener, UnixStream}` and
`tokio::net::unix::{OwnedReadHalf, OwnedWriteHalf}`.

`Listener` holds a `Box<dyn LocalListener>`, `Connection` a
`ReadHalf<BoxedStream>` and a `WriteHalf<BoxedStream>`, and `connect`,
`connect_as` and `Client::connect` take the `&dyn Platform` they now need -- the
same argument `Listener::bind` has taken since v0.36.0.  No source file in
`anansi-ipc` or `anansi-host` names a socket type any more, test modules
included.

## platform-linux binds and connects; the stubs refuse by name

`platform-linux`'s transport module lifts the listener and the asynchronous
connect out of tokio, with tests that bind, accept and talk over one stream and
that report `AddrInUse` for a taken path.

`platform-macos` and `platform-windows` refuse both with their own sentences,
naming an =AF_UNIX bind= for macOS (M10) and `CreateNamedPipe` /
`ConnectNamedPipe` for Windows (M11).

## Checks

The tree is `0.41.0`.  `maak ci` is green.

New tests: the contract asserts both defaults refuse by name (the connect's on
the first await, where a caller of an async connect is looking);
`platform-linux` proves the bound listener accepts a stream and the two halves
talk; both stubs assert their own refusals.  =maak tiers= still compiles the
host against the macOS and Windows platform crates; the portability lint is
clean; `anansi-host --version` is 0.41.0.

Not in this slice: `anansi-chrome` still links GTK 4 on every tier, so a real
macOS or Windows **build** of the browser still fails there -- that is the macOS
(M10) and Windows (M11) ports' own work, and it is the one thing left between
`anansi-host` and a genuine cross-tier build.

# v0.40.0 -- M8-02: the host's tier becomes a build choice

This is `v0.40.0`.  It continues M8-02 by making the platform crate the host
answers with a **feature** rather than a hardcoded import, and by moving the
`--doctor` report into the contract so the report derives from the trait instead
of belonging to one tier.

## One seam, three crates

`anansi-host` takes one of three features -- `platform-linux` (the default, the
tier 1.0 ships on), `platform-macos` or `platform-windows` -- each enabling one
optional dependency on that tier's platform crate.

The new `anansi_host::platform` module holds the one answer to "which crate
implements the trait here": a `HostPlatform` alias selected by feature and a
`platform()` accessor, and a `compile_error!` that refuses a build naming none
or two of them.

Every other file in the host writes the trait: `cli.rs`, `config_cli.rs`,
`launcher.rs`, `repl.rs`, `store.rs` and `serve.rs` no longer name
`anansi_platform_linux` at all.

The selection is a cargo feature and not a `cfg(target_os`...)=, which is
invariant 12 taken literally: the portability lint reads conditionals for an
operating system and would have failed on one.

## The doctor report derives from the trait

`anansi-platform` now holds the `doctor` module: `Doctor`, `Platform` (the tier
table's row), `ReportedPaths`, `PathsReport`, `ServiceReport` and
`VersionReport`.

`Doctor::for_platform(&dyn Platform)` asks the platform for its identity, its
four directories, each service's own answer and its version -- the report cannot
say anything the code does not do -- and it prints the same JSON on every tier,
so `anansi --doctor` on the macOS port prints a macOS report without the host
growing a second reporter.

The contract gains `Platform::crate_name` so the version section names the crate
whose version it prints.  `platform-linux` keeps its `doctor` module as a
re-export, so the names it has exported since M0-04 keep resolving.

## The tier seam is gated

`maak tiers` compiles the host against the macOS and Windows stubs
(`cargo check --no-default-features --features platform-macos`, and
`platform-windows`), and `maak ci` runs it after `build`.

That is the checkable form of M8-02's "a three-tier host build compiles" on a
single-tier machine: a host that still named `anansi_platform_linux` outside the
seam fails it at once.

What it cannot prove is a port -- `anansi-ipc`'s transport still names tokio's
Unix socket types and `anansi-chrome` still links GTK 4, which are the Windows
(M11) and macOS (M10) ports' own work.

## Checks

The tree is `0.40.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions in the core, plus 106 sibling tests.

New tests: `anansi-platform` builds a complete report from a fake platform with
no operating system (the four JSON sections, every service asked, the crate's
own version); the macOS and Windows stubs assert they report tier 2 and tier 3,
refuse every service, and say why the directories could not be resolved; the
host asserts its seam answers the tier the build named.

The Linux report's JSON is unchanged -- the existing `platform-linux` doctor
tests pass with their assertions untouched.

`maak tiers` compiles the host against both other tiers' platform crates and is
a step of the gate; the portability lint is clean; the docs gate reports
nothing; `anansi-host --version` is 0.40.0.

Not in this slice: the host still reaches a Unix socket through the ipc transport
and a GTK window through the chrome crate (M11 and M10), the engine lookup under
`$HOME` has not moved to `Platform::paths` yet, and the macOS and Windows path
rules are still refusals.

# v0.39.0 -- M8-02: the launcher and the REPL client name no OS type

This is `v0.39.0`.  It continues M8-02 by moving the last three OS calls the host
made for itself -- replacing a process, listening for a stop request and
connecting to a local socket -- behind the `Platform` trait.

## Three more capabilities

`anansi_platform::Platform` grows three methods, each with a default that
refuses with `io::ErrorKind::Unsupported` and names what it needs: `exec`
(replace this process with a `std::process::Command`, returning the operating
system's error when it cannot), `stop_request` (a `StopFuture` that completes
when the session asks this process to stop) and `connect_local` (a
`LocalConnection`: the reader and the writer halves of a connected local
socket).

The refusal is a sentence and never a silent no-op: a tier that cannot replace
itself has to say so, because a launcher that fell back to waiting would orphan
the child.

## Linux answers, macOS and Windows refuse by name

`platform-linux` implements all three: a `process` module (`exec` through
`CommandExt`, `stop_request` through tokio's signal driver for SIGINT and
SIGTERM) and a `transport` module (`connect_local` over a Unix socket, with
`try_clone` for the second direction).  tokio is the crate's third dependency
and the reason is narrow: it is the only way to install a signal handler without
`unsafe`, which this crate forbids.

The macOS and Windows stubs override all three with their own sentences, naming
`execvp` and `EVFILT_SIGNAL` and `AF_UNIX` for macOS (M10) and `CreateProcess`,
`SetConsoleCtrlHandler` and a named pipe for Windows (M11).

## The host uses them, and the imports are gone

`launcher.rs` drops `std::os::unix::process::CommandExt` and
`tokio::signal::unix`: the crawl, the bookmark check and the history import
replace the launcher through `Platform::exec`, and `supervise` awaits
`Platform::stop_request` beside its two children.

`repl.rs` drops `std::os::unix::net::UnixStream` and connects through
`Platform::connect_local`.  No file under `host/crates/anansi-host/src` names an
OS module any more.

## Checks

The tree is `0.39.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions in the core, plus 106 sibling tests, and the workspace's Rust
suites gain seven checks.

`anansi-platform`'s fake platform asserts each of the three defaults refuses by
name; `platform-linux` proves `connect_local` against a real listening socket
and `stop_request` against a real SIGTERM sent by a shell, and a
`harness = false` binary proves `exec` by having a child process **become** a
shell that exits 7 rather than a wrapper that waits for one; the launcher's own
SIGTERM test and the REPL client's socket test pass unchanged through the new
path; the portability lint is clean; the docs gate reports nothing (78 commands,
343 public exports); `anansi-host --version` is 0.39.0.

Not in this slice: the host still reaches a Unix socket through the ipc crate's
transport and a GTK window through the chrome crate, which are the Windows (M11)
and macOS (M10) ports' own work, and the engine lookup under `$HOME` has not yet
moved to `Platform::paths`.

# v0.38.0 -- M8-02: paths become a platform capability

This is `v0.38.0`.  It continues M8-02 by moving the `Paths` value and its error
into `anansi-platform` and adding path resolution and creation to the `Platform`
trait.

## The portable path value

`anansi-platform` now holds `Paths` (the four directories and the derived
socket, bookmarks, history and session paths, built with `Paths::new`),
`DirKind` and `PathError` (which gains an `Unsupported` variant for a platform
crate that has not implemented the rules).

The Linux rules stay in `platform-linux` as a `PathsExt` trait (`from_env`,
`resolve`, `create`) over the shared value.

## The trait carries paths

`Platform` gains `paths` (resolve the four directories) and `create_paths` (make
them with the modes the design promises), both refusing with
`PathError::Unsupported` by default.

`LinuxPlatform` implements them: `paths` runs the XDG and `ANANSI_*` rules,
`create_paths` makes the config and runtime directories private and the data and
cache directories with the umask.

The host's `config_cli` and `store` call `LinuxPlatform::new().paths()` instead
of `Paths::from_env()`; the macOS and Windows stubs inherit the refusal, and
their tests assert it.

## Checks

The tree is `0.38.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions, plus 106 sibling tests.

`platform-linux` adds a test that `create_paths` makes the four directories
through the trait; the host and doctor path tests still pass with `PathsExt` in
scope; the portability lint is clean; `anansi-host --version` is 0.38.0.

Not in this slice: the macOS and Windows path rules themselves (the stubs refuse)
and the rest of the service backends.

# v0.37.0 -- M8-02: the service vocabulary and the two service traits move to anansi-platform

This is `v0.37.0`.  It continues M8-02 by moving the `Service` vocabulary out of
`platform-linux` into `anansi-platform` and making the two traits M0-04 named --
`Clipboard` and `Notifications` -- part of the portable contract.

## One vocabulary for three tiers

`anansi-platform` now holds `Service` (the twelve services, their order, their
`name` and its `Serialize` spelling), `ServiceError` (which service refused and
the platform's sentence), and the `Clipboard` and `Notifications` traits.

The `Platform` trait extends both, so one value answers the identity, the
service inventory, the private-filesystem capabilities and the two service calls
the host's chrome will make.

`platform-linux` re-exports the shared names and keeps its Linux sentences in a
`LinuxServices` trait (`reason`, `refusal`, `availability`) and `linux_reason`,
so its own code and tests keep the method names they had.

## The three crates answer the trait

`LinuxPlatform` implements `Clipboard` and `Notifications` by delegating to the
refusing `LinuxClipboard` and `LinuxNotifications`.

The macOS and Windows stubs implement both traits with their own reasons
(NSPasteboard and the Win32 clipboard; UserNotifications and the WinRT toast
API), and their tests assert the refusal names that API.

A fake platform in `anansi-platform`'s own tests implements the whole trait with
no operating system.

## Checks

The tree is `0.37.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions, plus 106 sibling tests.

`anansi-platform` asserts that `Service::ALL` names equal `SERVICE_NAMES`;
`platform-linux` adds a test that the clipboard and notification calls refuse
through the platform; the portability lint is clean; `anansi-host --version` is
0.37.0.

Not in this slice: `Paths` is still a `platform-linux` type rather than a
`Platform` capability, and the macOS and Windows stubs remain compile-checked
refusals.

# v0.36.0 -- M8-02: the last two OS permission calls go through the platform trait

This is `v0.36.0`.  It continues M8-02: the two `std::os::unix::fs` uses that
still lived outside the platform crates -- the IPC socket's mode and the
launcher's private runtime directory -- now go through the `Platform` trait.

## Three private-filesystem capabilities

`anansi_platform::Platform` grows three methods with refusing defaults:
`make_private_directory` (create a directory mode 0700 with its parents),
`make_private_socket` (set a socket mode 0600) and `is_socket` (whether a path
is a socket).

A platform crate that has not implemented them returns an `Unsupported` error
naming the path, so the stub crates compile unchanged and refuse by name;
`platform-linux` implements all three in its paths module.

## The transport and the launcher use them

`ipc::transport::Listener::bind` and `ipc::Server::bind` take a `&dyn Platform`
and set the socket's mode through `make_private_socket`, asking `is_socket` for
the stale-socket check.

The launcher's `prepare` creates the runtime directory through
`make_private_directory` and checks the stale socket through `is_socket`.

Neither module imports `std::os::unix::fs` any more; the only `std::os::unix`
uses left outside the platform crates are the launcher's `CommandExt` for its
child processes and the REPL client's `UnixStream`, which belong to the tier's
process and transport model rather than to a file mode.

## Checks

The tree is `0.36.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions, plus 106 sibling tests.

`platform-linux` has a test that creates a private directory and a socket and
asserts their modes; the ipc and host tests bind against `LinuxPlatform` as the
host does; the portability lint is clean; `anansi-host --version` is 0.36.0.

# v0.35.0 -- M8-02's platform stubs: one trait the three tiers implement

This is `v0.35.0`.  It takes the first slice of M8-02: the portable platform
contract and the compile-checked stubs for the two tiers this tree has not
ported yet.

## The platform trait

`host/crates/platform` (`anansi-platform`) is the portable vocabulary: the
`Platform` trait (the platform's name, its tier and version, and its service
inventory), the twelve canonical service names of Section 3.5 plus the socket's
peer-credential gate (`SERVICE_NAMES`), and `ServiceStatus` (a service's name
and the reason it is unavailable, or none).

It names no operating system and calls no service, so its tests -- a fake
platform implementing the trait -- need no other OS.

## The three tiers

`platform-linux` now implements `Platform` through `LinuxPlatform`, and its
inventory comes from the existing `Service::ALL`, so there is one table and not
two; `check_inventory` is the shared assertion that the names and order match
the contract.

`platform-macos` and `platform-windows` (a new crate each) are compile-checked
stubs: tier 2 and tier 3, the same twelve services, every one refusing with a
sentence naming the macOS or Windows API it needs.

They carry no OS conditional, so the workspace compiles all three on this tier,
and the portability lint is green over 320 source files.

Not in this slice: the trait does not carry paths or the `Clipboard` and
`Notifications` methods yet (`platform-linux` owns those shapes from M0-04), and
no cross-compilation to macOS or Windows was run -- "compile-checked" means the
stub crates compile in the workspace, not that a macOS host built.

M8-01 (packaging) and the rest of M8-02 remain.

## Checks

The tree is `0.35.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions, plus 106 sibling tests.  The four platform crates' own tests
assemble the inventory against `SERVICE_NAMES`, the portability lint is clean,
and `anansi-host --version` is 0.35.0.

# v0.34.0 -- every exported procedure documented, so dokgen check passes

This is `v0.34.0`.  It finishes M8-04's documentation gap: every exported
procedure and macro in the core carries a docstring and =dokgen check
core/anansi= reports nothing, and the generated reference `docs/api.org` is
regenerated from the live module to match.

## The record accessors are documented wrappers

The records in `(anansi tab)`, `(anansi prompt)`, `(anansi proxy)`,
`(anansi orderless)`, `(anansi policy)`, `(anansi face)`, `(anansi bookmark)`,
`(anansi repl)`, `(anansi sitemap)`, `(anansi config)`, `(anansi crawl)`,
`(anansi download)`, `(anansi job)`, `(anansi password)` and `(anansi privacy)`
exported the accessors and predicates `define-record-type` generates, and those
carry no docstring at all.

They now follow the pattern `(anansi buffer)`, `(anansi mode)` and
`(anansi command)` already used: the generated names are private (`%tab-id` and
the rest) and each public name is a documented wrapper, so no export is an
undocumented procedure a macro produced.

The mode rule procedures (`blocklist-rules`, `dark-rules`, `reader-rules`,
`small-web-rules`, `user-css-rules`, `force-https-rules`, `upgraded-url`,
`upgrade-visit`) and the session's five event handlers (`note-url!`,
`note-job-progress!`, `note-job-finished!`, `note-download-progress!`,
`note-download-finished!`) gained docstrings in place.

## The reference is regenerated

`maak api-docs` regenerated `docs/api.org` from the live `(anansi api)` module.
Every exported procedure and macro now carries a docstring.

The reference keeps a one-name "Names without a docstring" list --
`proxy-kinds`, a variable bound to a list, which the reference documents as a
value and `dokgen check` does not report.

The docs gate still passes -- the reference is the module's own docstrings, and
every command is named in `docs/manual.org`.

## Checks

The tree is `0.34.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions, plus 106 sibling tests.  `dokgen check core/anansi` reports
every exported procedure and macro documented (zero undocumented), and
`anansi-host --version` is 0.34.0.

Not in this slice: M8-01 (Guix and distribution packaging) and M8-02 (the
platform stubs), which remain their own tasks.

# v0.33.0 -- the chrome you can click: tabs, mouse buttons and a page that stays still

This is `v0.33.0`, a usability release for the window: the tab strip becomes a
mouse target, the mouse's back and forward buttons walk the visit tree, and a
chrome-only state change stops repainting the page.

## A tab is a click target

The tab strip was drawn but not clickable: the labels had no gesture, so the
only way to switch tabs was `C-x t o` and its neighbours.  Each tab label now
handles a primary click (switch to that tab) and a middle click (close it).

The window's labels hit-test themselves, so no geometry crosses the process
boundary: the window writes `tab <json>` with the core's tab id and the action,
the host checks the id against the strip it last drew and sends one reliable
`tab.click` host-to-core event, and the core routes it through the same tab
switch and close paths the keyboard commands use.

The protocol's closed event list grows by one (`tab.click`, the tab named by a
`tab` field so it cannot be confused with the request envelope's `id`), with a
valid-tabs fixture and its direction and codec entries.

Closing a tab that is not active leaves the active tab where it is and destroys
only the closed tab's views; an id the workspace no longer holds is ignored, so
a click that races a strip change does no harm.

A refused close -- a tab with children, or the last tab -- is a sentence in the
transcript, not the end of the session.

## The mouse's back and forward buttons

A browser mouse's side buttons are the visit tree, not a page gesture: no page
asks for a back or forward pointer button, and the host used to forward them to
the engine, which ignored them.

The host now consumes both halves of a back or forward press and sends the same
`command` event `H`, `L`, `M-LEFT` and `M-RIGHT` run, so the visit tree stays
the core's and the page never sees a button it has no use for.  A right click
stays the context menu and a primary click stays the page's.

## The page is not repainted for a chrome change

A new window state used to re-check every pane's engine frame and repaint the
whole page area whatever changed -- so a mode-line title or an echoed message
repainted the page.

The window now refreshes the page's frames and queues the page area only when
the panes changed: a view moved, changed focus, or arrived with a frame.

The chrome widgets redraw themselves when their text or visibility changes, so a
mode line, an echo, a prompt or the tab strip no longer touches the page's
pixels.  The rule is a small value (`page_needs_redraw`) with its own unit test,
so a chrome-only change cannot quietly start repainting the page again.

## Checks

The tree is `0.33.0`.  `maak ci` is green: 44 files, 55 suites, 710 tests and
3,242 assertions, plus 106 sibling tests.

The new tests cover the parse of the `tab` line, the `page_needs_redraw` rule,
the host's `tab_click` forwarding and validation, the mouse back/forward
routing, and the core's `tab-click!` switch and non-active close; the ipc suite
pins the new event and the fixture corpus validates it.

`anansi-host --version` is 0.33.0.

Not in this slice: clicking the mode line's URL or a bookmark row, hover
highlighting, and a close button drawn on each tab (the text markers and a
middle click are what a tab offers now).

# v0.32.0 -- M8 starts: the release ritual, the port contract and the API reference

This is `v0.32.0`.  It starts M8 (packaging and 1.0) with three of its tasks:
the release ritual as a task and an SBOM (M8-05), the policy bundle and the
chrome state frozen as the port contract (M8-03), and the API reference, the
manual-coverage check and the v0.4 migration note (M8-04's first slice).

It is the first release cut by `maak release` rather than by hand.

## The release ritual, as a task (M8-05)

`scripts/release.scm` owns the ritual in four named steps, each a `maak` task:

- `maak release-check` refuses when the version copies disagree: `Cargo.toml`'s
  `[workspace.package]` version, the core's `anansi-version`, `guix.scm`'s
  package version, the release-notes entry, and a tag for the version that
  points somewhere other than `HEAD`.

  The Veritas spec for `(anansi api)` now checks `guix.scm` too, so a bump that
  forgets a copy is a red gate before it is a release refusal;
- `maak release-dry-run` writes the artifacts twice and requires them to be
  byte-identical: a source tarball from `git archive` (which stamps the commit's
  timestamp and sorts the tree) gzipped with `-n`, a CycloneDX 1.5 SBOM of every
  cargo package and the two pinned siblings (purl, licence, the Cargo.lock
  checksum, the sibling commit), the release notes rendered as Markdown, and a
  manifest naming each with its size and sha256.

  Nothing reads the clock, the user or the machine;
- `maak release` checks, dry-runs, and creates the annotated tag and the Markdown
  notes from the version's entry in `docs/release-notes.org`;
- `maak release-publish` pushes the trunk and the tag and creates the GitHub
  release with those notes, refusing unless the tree is clean, the tag points at
  `HEAD` and the release does not exist yet.

## The port contract (M8-03)

The window state line -- the host-to-window value a chrome backend on another
platform implements -- now carries a version: ={"version":1,"chrome":{...},
"panes":[...]}`, with =WINDOW_STATE_VERSION` exported from `anansi-chrome`.

A window refuses a version it does not speak by name ("the window state is
version 2, and this window speaks 1") and ends the session; a state with no
version is refused; an unknown field is ignored, so an additive change within a
version does not need a bump.

The canonical line is `protocol/fixtures/window-state.jsonl` and a test pins it
byte for byte to what the writer emits, so a field added to the chrome state
cannot land without the document and the fixture moving with it.

`docs/port-contract.org` is the document a port is written against: the window
state line field by field (the chrome's mode line, echo, tabs, prompt, faces and
which-key; the panes; the four enums and their wire spellings), the window's own
lines (`ready`, `closed`, `input <json>`, `prompt`), the page surface's header
and pixel layout, and the policy bundle's seven sections and their rules -- with
the versioning and compatibility rules that cover all of them (unknown version
refused by name, unknown field ignored, unknown enum value refused).

It is linked from `docs/host.org` and the README.

## The API reference and the manual (M8-04 slice)

`docs/api.org` is generated from the running `(anansi api)` module: the 290
exports that carry a docstring, rendered as Org with their docstrings, and the
53 that carry none (record predicates and accessors) listed by name so the gap
is visible.

`maak api-docs` rewrites it and the docs gate refuses when the file and the live
module disagree -- the gate never writes, the same rule as `maak fmt`.

The docs gate also checks that every registered command is named somewhere in
`docs/manual.org`; it found `describe-key` missing from the prose and the manual
now names it.

`docs/migration.org` is the v0.4 migration note: the rename from **navigisto**
(binaries, modules, `anansi!`, the `NAVIGISTO_*` variables, the config, cache,
data and state paths, the `anansi:start` page), the config sandbox's refusals
and include confinement that a v0.4 file has to change for, and the
public-surface diff since v0.4 (only `navigisto-version` was renamed; 133 names
and 37 commands were added, none removed).

## Checks

The tree is `0.32.0`.  `maak ci` is green: 44 files, 55 suites, 707 tests and
3,239 assertions, plus 106 sibling tests.  `maak budget` is green over 9
scenarios.

`maak release-dry-run` wrote the same four artifacts twice (the tarball, SBOM,
notes and manifest digests agree across two runs), and `maak release` and
`maak release-publish` created the tag, the notes and the GitHub release for
this version.  `anansi-host --version` is 0.32.0.

Not in this slice: `dokgen check` still reports the record accessors without
docstrings (the ones `docs/api.org` lists in its last section) -- their
docstrings are the rest of #16; the Guix and distribution packages (M8-01), the
platform stubs (M8-02) and the socket's peer-credential check are their own
tasks.

# v0.31.1 -- the window survives a long URL, and the chrome stops re-setting accessible roles

This is `v0.31.1`.  A patch for the window process, where two bugs met on a page
with a very long URL (a Google search redirect).

## The crash: a long URL sized the page area past the GPU's texture limit

A mode-line span had no ellipsis and no width cap, so its minimum width was the
whole text's width.

A search URL is thousands of characters, so the window's minimum width became
tens of thousands of pixels; the compositor gave the window that width, the page
area was allocated it, and GSK's cairo upload refused an image larger than the
GPU's maximum texture size --
`gsk_gpu_upload_cairo_op: assertion failed: (image != NULL)` -- which aborted
the window process and ended the session.

Mode-line spans and tab labels now ellipsize and cap the width they ask the
layout for (120 and 32 characters), so a long URL or page title is cut with an
ellipsis in the chrome instead of resizing the window; the full text is still
the accessible name (the mode line's label joins the spans' whole text).

`draw_page` also returns on an empty allocation and skips a pane with no
rectangle: GTK calls the draw function while a window is shrunk or closed, and a
cairo node with no area is one the renderer cannot upload.

## The warnings: accessible roles were set again on every render

GTK fixes a widget's accessible role when the widget is realised and logs a
`Gtk-CRITICAL` for every later `set_accessible_role` call
(`already has an accessible role`).  The render functions re-set the roles of
the tabs, the prompt, the mode line and the echo area on every state.

Every role is now set once when its widget is created (before it joins a
realised tree), and the render functions update only the properties, states and
relations that change.

Because a message is a `Status` and an error is an `Alert` and a realised label
cannot change between them, the echo area is two labels -- one of each role --
and the render shows the one the kind names.

## Checks

The tree is `0.31.1`.  `maak ci` is green: 44 files, 55 suites, 706 tests and
3,237 assertions, plus 106 sibling tests.  `maak budget` is green over 9
scenarios.

The native smoke test measures the minimum width of a window holding a
20,000-character URL and a 2,000-character tab title (63 px, it was tens of
thousands) and fails if GTK logs the repeated-role critical; the chrome's own
`draw_page` test asserts an empty allocation paints nothing.  =anansi-host
--version= is 0.31.1.

# v0.31.0 -- M7 in full: the page tree, the frame backend, the bound and the hardening

This is `v0.31.0`.  It closes the open ends of M7-01 and carries the rest of M7's
verification and hardening work: a page tree export and the screen-reader smoke
test in the gate (M7-03), a headless frame backend and the budget's third row
(M6-04, M7-01), the budget artifact on the run and the toolchain named (#28),
the IME wire and the M7-04 matrix (M7-04), a wall-clock bound on Veritas (#33),
and M7-05's fuzz smoke, crash drills, config sandbox and threat model.

## The page tree, and the smoke test in the gate (M7-03)

The browser's own pages are now a file a screen reader or a test can walk:
`core/anansi/page-tree.scm` owns the envelope (a version, a sha256 digest over
the written tree, a header), the atomic writer in mode 0600, and the XDG default
`($XDG_STATE_HOME/anansi/page-tree.scm`, or `$HOME/.local/state/...`).  The
session builds the datum (`session-page-tree`): one node per tab in strip order
with its parent, title, pin, lifecycle, depth, whether it is expanded, and each
pane's focus, scroll and buffer (id, URL, title, engine, load).

`M-x page-tree` writes it, says how many tabs and where, and returns the path;
six Veritas tests in `core/tests/veritas/unit/page-tree.scm` prove the envelope,
the digest, the mode, the refusals, the default path and the command.

`host/crates/chrome/tests/native.rs` now re-runs itself under `xvfb-run` when it
has no display (the tab strip check already did), so a headless runner asserts
the accessible tree on a private Xvfb; when neither a display nor `xvfb-run` is
present it prints a named skip saying the tree was not asserted.

The engine's own accessibility tree is still Section 3.6's named refusal: the
Chromium adapter exports none, so `M-x accessibility-tree` refuses by name and
that half of M7-03 stays open.

## The frame backend, and the budget's third row (M6-04, M7-01)

`host/crates/view-frame` is the third display backend (Section 3.3): a
`FrameBackend` over the shared `Attachments` with no toolkit and no display, so
a view can be attached, presented, resized, scaled and driven with the whole
input contract on a machine that has no window.

Its capability set is declared totally: damage rectangles, per-view scale and
the serialised input protocol are yes (the protocol is this backend's way in),
GPU import, overlays, video, HDR and accessibility are no, each with a sentence;
an unwritable screencast path is a named `io::Error`.

A `Screencast` surface writes one line per presentation
(`view 1 frame 2 640x360 at 0,0 640x360 1x`) to a file -- the serialised screen
CI and SSH can read.  The cross-backend harness now runs all three backends and
asserts the three IME phases: preedit, commit and cancel each reach the engine.

The backend is in the `--doctor` registry (`native`, `texture`, `frame`), in
`bakeoff`, and in `maak bench`: `config/budgets.scm` gains
`present.frame.p95_ms` (1 ms ceiling), measured at 0.00009 ms, and `maak budget`
is green over 9 scenarios; `maak budget-seed` refuses all nine.

The frame number is the presentation record, not a CDP screencast; driving a
real Chromium page **through** this backend and asserting its screenshot is
still open, the existing real-page screenshot checks are the engine's own.

## The artifact on the run, and the toolchain named (#28)

The GitHub workflow gains a third job, **Frame and input budgets**: a byggsteg
job code that runs `maak-budget` and names `reports/bench/walking-skeleton.json`
in its `artifacts` field, so the deployment packs the artifact after the job,
passed or failed, and offers the tarball on the run's page.

The workflow's header names the toolchain the gate expects, and `maak ci` now
starts with `maak toolchain`, a preflight that names every program missing on
the image it lands in (cargo, rustc, sift, veritas, timeout, pkg-config, Guile
with `(json)`, GTK 4.18) instead of stopping at `cargo: command not found'.

The Gates image itself belongs to the byggsteg deployment; #28 stays open until
that image has the toolchain or the job names the one it wants.

## The IME wire and the M7-04 matrix (M7-04)

The window-to-host wire had no input-method event at all: `PageEvent` could not
carry a composition, so preedit and commit were unimplemented rather than
untested.

`PageEvent::Ime(ImeEvent)` is a `kind: "ime"` line with the three phases
(preedit with an optional cursor, commit, cancelled), round-tripped by its own
test, forwarded by `Browser::input` to `Engine::ime`, and a committed
composition reaches an open prompt as text.

All three backends forward every phase to the engine, in order.

docs/quality.org Section 7.5 records the M7-04 matrix row by row: what is
verified (the backend contract for preedit/commit/cancel; the wire;
logical-point input placement at fractional scale) and what is a named skip or a
named bug -- the GTK window still connects no `IMContext` (so a composition has
no producer on Wayland or X11 yet), a scale other than one stretches the
engine's bitmap and blurs the page, no monitor is modelled, and bidi has no
fixture.

That is the issue's own rule: a failing case is a named skip or a bug, never an
untested claim.

## A wall-clock bound on Veritas (#33)

The Scheme suite in `maak unit` runs under coreutils' `timeout` (1200 s by
default; `ANANSI_VERITAS_TIMEOUT`<seconds>= overrides it), its output goes to
`reports/veritas.log`, and a run that exceeds the bound is a named failure that
prints the last lines the runner wrote -- the file and test it was on -- and the
"shuffled with seed" line, and says to replay with `veritas --only-failed` or
`VERITAS_SEED`.

The nine-minute hang of 2026-12-14 did not reproduce; it is recorded as a runner
flake, and a hang now fails the gate in bounded time with the place it stopped.

## Hardening: fuzz smoke, crash drills, config sandbox, threat model (M7-05)

- `host/crates/ipc/tests/fuzz.rs` is the protocol fuzz smoke: a printed fixed
  seed, 5,000 mutations of every line of every valid fixture (truncate, flip,
  splice, noise, ...), each one either decoded and re-encoded or refused with a
  named `DecodeError`, never a panic; and a line one byte over 1 MiB is
  `TooLarge`.

  The core's reader is bounded too: `read-line-bounded` in `core/anansi/ipc.scm`
  holds at most the bound plus one character, refuses the overflow with the
  existing named fault and leaves the stream on a line boundary (two new Veritas
  tests).
- `host/crates/anansi-host/tests/crash.rs` drills a killed core (the real
  launcher ends by itself, reports the signal and leaves no socket) and a dead
  window (the windowed session ends as `Ended::Window` in bounded time and the
  socket goes with it); the engine-view crash drill was already there.
- The config sandbox refuses what reaches outside the contract: process
  creation, file mutation, opening a file that is not an include, reading input
  ports, the module system, the network, the dynamic linker and process exit are
  refused by name with a sentence, and `--check-config` prints the refusal and
  exits non-zero.

  An include must be relative and inside the configuration root (absolute, `..`
  escapes and symlinks out are refused, naming both paths).

  Nine new Veritas tests prove each family and that the shipped config still
  loads; the starter file `--dump-default-config` writes now also loads (a
  pre-existing quoting bug in a list default).
- `docs/security.org` is the threat model and review: assets, boundaries, the
  findings R-1 to R-6 by severity, and no P0.

  It records where the build is narrower than the chapter: the sandbox is a
  deny-list without a time bound (R-1), no `SO_PEERCRED` (R-2), mode
  capabilities are declared and compiled but not prompted or enforced (R-3), the
  fuzz smoke is not a coverage-guided fuzzer and the client wire does not exist
  yet (R-4), core and window crashes end the session rather than restarting it
  (R-5), and URL redaction in logs is not test-asserted (R-6).

## Checks

The tree is `0.31.0`.  `maak ci` is green: 44 files, 55 suites, 706 tests and
3,237 assertions, plus 106 sibling tests.  `maak budget` is green over 9
scenarios (present.frame 0.00009 ms) and `maak budget-seed` refuses all nine.
`anansi-host --version` is 0.31.0.

Not in this slice: the engine's accessibility export (M7-03's page content
tree), the GTK input-method context and the high-DPI path (M7-04's named skips
and bug), capability prompts (R-3), and the Gates runner image (#28).  Each is
named where it lives: the task issues and docs/security.org.

# v0.30.0 -- M7-03 starts: the chrome names what it draws, and the budget gate gets the chrome seam

This is `v0.30.0`.  It starts the accessibility task and widens the M7-01 gate to
the chrome's own seam.

## The native chrome's accessible tree (M7-03)

GTK 4 exposes the native chrome as a tree a screen reader walks; until now it was
a row of anonymous labels.  The chrome now sets accessible roles, names, states
and relations as it draws:

- the tab strip is a tab list named `Tabs`; each tab is a `Tab` named with its
  title, described with its facts (`active`, `pinned`, `unloaded`, `crashed`),
  reporting `Selected` for the active tab and `Expanded` for a tab with children
  in the strip, with its position and the strip's size;
- the mode line is a `Status` region named with its spans' text;
- the echo area is a `Status` region, or an `Alert` for an error;
- the prompt is a named group holding a list named `Prompt rows`; each row is a
  `ListItem` named with its title, described with its detail and annotation,
  reporting `Selected` for the selected row and its position.

The smoke test is `host/crates/chrome/tests/native.rs`: where a display exists
it renders a two-tab strip (one under the other), a mode line, an error echo and
a two-row prompt, and asserts roles, states, properties and relations with GTK's
own test helpers; without a display it prints the named skip.

Switching and collapsing tabs stay keyboard commands (`C-x t o` / `C-x t O`
next/previous, `C-x t U` unload, `C-x t p` pin).

The **page's** tree is not reached yet: this build's Chromium adapter exports none,
so `M-x accessibility-tree` refuses by name (Section 3.6's row).  M7-03 stays
open for that and for the screen-reader run on the platforms.

## The chrome seam in the budget gate (M7-01)

`maak bench` now measures the chrome seam as well: a state with ten tabs and a
ten-row prompt built, compared with the last one and rendered through the
headless chrome -- not GTK's paint, which needs a display.  The gate has an
eighth row, `chrome_render.p95_ms`, measured at 0.001 ms against a 1 ms ceiling.

## Checks

The tree is `0.30.0`.  `maak ci` is green: 43 files, 54 suites, 685 tests and
3,140 assertions, plus 106 sibling tests; the native backend test binary now also
asserts the accessible tree where a display exists.  `maak budget` is green over
8 scenarios and `maak budget-seed` green over the seeded one.

# v0.29.0 -- M7-02: a thousand-navigation soak, with a threshold and an artifact

This is `v0.29.0`.  It adds the memory and leak soak M7-02 asks for: `maak soak`
drives two views through 1,000 navigations of real Chromium, samples the whole
host process tree's resident set and process count every 50 navigations, and
suspends and resumes the background view at 250, 500 and 750.

## The rule is a module, not a habit

`(anansi-host soak)` owns the arithmetic: the baseline is the first sample
(taken after the first fifty navigations, so Chromium's warm-up is not counted
as a leak), the growth is `last - baseline` in MiB and percent, the threshold is
**15%**, and the verdict has one sentence that names the growth either way.

The harness writes `reports/bench/soak-1000.json` (the samples, the suspend
rounds and the verdict) and exits non-zero when the growth is over the
threshold, naming it; a suspend round that releases less than the MiB M1-10 asks
for fails the same way.

A failing run writes its artifact before it fails, because the numbers are the
evidence a person compares against the last passing one.

## What the first run measured

On 2026-12-14, this machine: 1,000 navigations, 1,075.8 MiB after the warm-up
and 998.1 MiB at the end -- memory **fell** 77.7 MiB (7.2%), inside the 15%
threshold, with 9 processes at the last sample.

The suspend rounds released 186.6, 189.1 and 183.8 MiB and resumed at 894.3,
895.0 and 808.3 MiB (a resumed view has no page until the next navigation
reloads it; it climbed back on that navigation).  `ANANSI_SOAK_NAVIGATIONS`
shortens a development run and names its artifact after the count it did.

## Checks

The tree is `0.29.0`.  `maak ci` is green: 43 files, 54 suites, 685 tests and
3,140 assertions, plus 106 sibling tests.

The soak arithmetic has 7 unit tests in `ci`: a flat run passes, 10% passes, 20%
fails naming the MiB, percent, samples and threshold, a release is worded as
falling, the baseline is the first sample, a broken sample is refused, and a
suspend round reports what it released and whether that is enough.

`maak soak` is green over the real 1,000-navigation run.

Not in this slice: the nightly schedule and attaching the artifact to a run (both
are #28's runner).  The core is not attached to the soak yet, so a leak in the
core is the next slice; the artifact's `gaps` says so.

# v0.28.0 -- M7-01 starts: the budget gate, and the numbers it sits beside

This is `v0.28.0`.  It starts M7 with the local half of the budget gate:
`maak bench` writes the scenario artifact, `config/budgets.scm` holds a ceiling
per path, and `scripts/budget-gate.scm` compares every scenario separately and
fails one more than 10% over its number, naming the path, the measurement and
the factor.

`maak budget` runs both; `maak budget-seed` runs the gate over a synthetic
artifact at 1.11x the baseline and succeeds only when the gate refuses every
scenario.

## Three paths, separate rows

Startup and the IPC round trip are the input and command side, prompt ranking
and its handler are the input side, and each present backend is its own row, so
a frame regression cannot hide behind a fast command or the reverse.

The `frame` backend has no row until M6-04 lands, and the gate treats a scenario
the artifact skipped as `UNMEASURED`: a skip is not a pass.

The bench warms the core once before it measures startup, because the first
launch after a core change compiles it and that cold number is the compiler's
work, not the launcher's.

## The numbers

Recorded on 2026-12-14 (Void Linux, x86_64), from a warm `maak budget`: startup
host-listening 35.1 ms and core-connect 56.1 ms; IPC round trip p95 0.008 ms;
prompt ranking at 100k rows p95 4.77 ms and the `prompt.rank` handler p95 4.39
ms; present `native` p95 0.00008 ms and `texture` p95 0.00006 ms (the seam only,
a mock frame).

The ceilings in `config/budgets.scm` sit above those with roughly three times
the startup headroom a slower mid-range machine needs.

## Checks

The tree is `0.28.0`.  `maak ci` is green: 43 files, 54 suites, 685 tests and
3,140 assertions, plus 106 sibling tests.

The new gate test (`host/crates/anansi-host/tests/budget.rs`) runs in `ci`: an
artifact at its baseline and one 5% slower pass, one 11% slower fails and names
the scenario, a skipped scenario fails as `UNMEASURED`, and the seeded mode
catches 1.11x and refuses to invent a regression at 1.05x.  `maak budget` is
green over the real artifact and `maak budget-seed` is green over the seeded
one.

Not in this slice: attaching the artifact to a GitHub run (that is #28's runner)
and the `frame` path (M6-04).  M7-01 stays open for those two.

# v0.27.1 -- the M-x palette opens now, and a keystroke costs rows and ranking

This is `v0.27.1`, a performance patch with no new command.  `M-x` took about a
second and a half to appear, and again for every character typed into it: the
palette's row builder asked for the focused buffer's composed keymap once per
command, seventy-seven compositions of a map that had not changed.

## One keymap per refresh, not one per command

What this release does: the keymap is composed once and turned into a
command-to-keys hash.  `M-x` builds that map when the prompt opens and passes it
to the source, so the first refresh costs one composition (~20 ms) and a
keystroke costs rows and ranking.

Measured on this machine with a session built by the suite:

| path | before | after |
| --- | --- | --- |
| first refresh | 1,410 ms | 20 ms |
| one keystroke | 1,377 ms | 0.3 ms |
| fifty keystrokes | ~69 s | 15 ms |

The annotation is unchanged: a row still names the keys its command runs on
(`reload` shows `F5, g`), and `M-x tab-new example.org` is still one argument
line.

## Checks

The tree is `0.27.1`.  `maak ci` is green: 43 files, 54 suites, 685 tests and
3,140 assertions, plus 106 sibling tests.

`(veritas unit palette)` is new and gates both shapes: ten uncached refreshes
under two seconds (the old path takes about fourteen) and fifty prompt
keystrokes under 500 ms (the old path about seventy).

The budgets are an order of magnitude above the measured cost, so a loaded
runner is not a regression and a factor-of-hundred one cannot pass.

# v0.27.0 -- M6-07: a site's sitemap is offered before any page is crawled

This is `v0.27.0`.  It closes M6-07: given a site, the crawl job reads its
sitemap and offers the pages it lists without fetching one, and falls back to the
bounded M6-06 walk when the site publishes none.

## The sitemap is read by the crawl child

`anansi crawl --sitemap-first` reads robots.txt for its `Sitemap:` lines,
fetches the sitemap -- or the parts a sitemap index names, one level, at most
sixteen documents -- and writes the same digest-checked outline a crawl writes.
No page is fetched.

The outline's root says `source: sitemap`, and its children are the pages the
sitemap named.  A site with no usable sitemap falls through to the bounded walk
in the same child; that outline says `source: crawl`, so a reader can always
tell which reading found the pages.

The parser is `(anansi sitemap)`: pure, namespace-insensitive, and called only by
the child.  It never sees a browser page, and the core's event loop never blocks
on a fetch.  ADR-063 records the decision.

## M-x sitemap offers the file the job wrote

`M-x sitemap` starts that job for the focused page's site with an explicit
outline path, records the job and the path, and on a clean end reads the outline
and opens `Pages (sitemap)` or `Pages (crawl)`; choosing a row is an ordinary
navigation.

A failed job says the host's sentence and opens no prompt, and an outline with
no pages says so instead of opening an empty prompt.  The command and the source
have docstrings, and the manual's crawl chapter documents the flag and the
command.

## Checks

The tree is `0.27.0`.  `maak ci` is green: 42 files, 53 suites, 681 tests and
3,131 assertions, plus 106 sibling tests.

The acceptance is tested at the door, with the real launcher, core and araneola
against a local site: one with a sitemap is never crawled (only `/robots.txt`
and `/sitemap.xml` are fetched, and both pages are in the outline) and one
without falls back to the walk and writes the M6-06 sitemap.

The sitemap module carries 11 tests and 42 assertions.

M6-02 (the Chromium suite as a required CI gate) and M6-04 (the headless frame
backend) remain open, and #28 (the GitHub Gates runner has no `cargo`) is still
an infrastructure problem rather than a check in this tree.

# v0.26.0 -- M6-01 finishes: a header is rewritten, and three rows refuse by name

This is `v0.26.0`.  It closes M6-01's remaining checkbox: every row of Section
3.6 is implemented in this build or is a refusal a person can read, with a test
at the layer that owns it.

## A mode can rewrite a request header

An intercept rule gains a fourth action, `headers`: a host pattern and an alist
of name/value pairs.

`make-mode` refuses the shape by name (a headers rule with no headers, a block
rule that carries them, an entry that is not a string pair, an empty name), the
host's decoder reads the pairs, and the Chromium adapter sets each one in
`on_before_resource_load` with overwrite, so a header the page set is replaced
rather than sent twice.

The M6-01 real check proves both halves against local listeners: with no rule
the page's own `X-Anansi: page` arrives, and with the rule the navigation and
the page's own fetch carry exactly one `X-Anansi: on`.

## Three rows refuse by name

Permissions, DevTools and the accessibility tree have no adapter in this build.
Each now has a command that reaches the engine: `M-x devtools`,
`M-x accessibility-tree`, and the permission step of `M-x permission-decision`.

The view seam gains `Permissions` and `Devtools`; the host answers
`capability-missing` with the capability's name; and the core shows the
sentence.  `M-x permission-decision` still stores the decision when the engine
cannot apply it, so a refusal never costs the record.

The proof is at three layers: the host test drives the three commands against
the scripted double, the core's capabilities suite asserts the request shape and
the sentence, and `cef_capture` drives the same commands against real Chromium
and asserts the same reasons.

## The report tells the truth about navigation

The navigate/back/forward row is `negotiated`, because `back` and `forward` are
the session's visit tree and the engine's history list is deliberately unused
(invariant 2).  The preload row is `no` and cites the tested `document-start`
refusal (ADR-059) instead of claiming no check exists.

The report answers nine rows `yes`, one `negotiated` and four `no`, each with
the check behind it.

## Checks

The tree is `0.26.0`.  `maak ci` is green: 41 files, 49 suites, 661 tests and
3,064 assertions, plus 106 sibling tests.

`maak conformance-chromium` passed: 13 conformance checks and 1 named skip, the
M6-01 proxy, blocklist, headers, storage, download, cancel, print and screenshot
checks, the host's save-page check (which also saw the three refusals by name),
and the content-script check.

M6-01 is closed.  M6-02 (the Chromium suite as a required CI gate), M6-04 (the
headless frame backend) and M6-07 (a site's sitemap before its crawl) remain
open, and #28 (the GitHub Gates runner has no `cargo`) is still an
infrastructure problem rather than a check in this tree.

# v0.25.0 -- M6-01 capture: save a page as a PDF or a BMP, and downloads pass

This is `v0.25.0`.  M6-01's two open capability rows are closed by real Chromium
checks, and the browser gains one command for both writers.

`M-x save-page` asks for one destination path.  A path ending in `.pdf` prints
the focused page through Chromium's PDF writer; a path ending in `.bmp` saves
the next painted frame as a 24-bit bitmap.

The core chooses the writer from the suffix and never opens the file; the host
checks the same suffix and sends `view.command save-page` with the kind and the
path.

A suffix outside the two is refused before the engine is asked, and a host that
cannot save answers `capability-missing` with `save-page` as the reason.  The
protocol has a ninth `view.command` and a fixture for both formats.

The download row is `yes`: the M6-01 real check writes two downloads to distinct
files in the chosen directory, keeps the page's path separators out of their
names, and cancels a slow transfer while it runs.

The report now answers eight rows `yes` and six `no`; downloads and
print/PDF/screenshot are no longer `negotiated` or `no`.  The six named gaps are
back and forward, document-start preload, header rewrite, permissions, DevTools
and the accessibility tree.

## The two halves of the proof

The adapter's M6-01 check prints a loaded page to a PDF that starts with `%PDF-`
and writes a BMP with the view's size, 24-bit pixels and more than one colour.

The host check runs the same command through `Browser::command` with a real
Chromium engine, and checks the bytes, the empty answer and the screenshot's
format.  A mock-only test would prove the dispatch and not the file; this
release has both.

## Checks

The tree is `0.25.0`.  `maak ci` is green: 41 files, 48 suites, 648 tests and
3,007 assertions, plus 106 sibling tests.

`maak conformance-chromium` passed: 13 checks, 1 named skip, the real M6-01
proxy, blocklist, storage, download, cancel, print and screenshot checks, and
the host's save-page check, which wrote an 11,295-byte PDF and a 1280 by 800
BMP.

M6-01 stays open for the six named gaps; this release closes the two rows it
could prove in a real browser.

# v0.24.0 -- M6-01 starts: every Section 3.6 row has a test and a report

This is `v0.24.0`.  M6-01's remaining checkbox asked that every row of Section
3.6 be implemented or be a tested, named error.  This release starts that audit:
all fourteen rows now have one answer, one test, and an `anansi --capabilities`
report that a person and a script can read.

Six rows are `yes`: create/destroy a view, URL/title/load events, inject CSS,
find with a match count, zoom/viewport/scale, and cookies/clear storage/proxy.
Downloads is `negotiated`: the handler reports progress and can cancel, but the
pinned-CEF download path has no release check.

Seven rows are `no` with a sentence: the row that bundles navigation with back
and forward, the row that bundles evaluate with a document-start preload,
request blocking with header rewrite, permissions, print/PDF/screenshot,
devtools, and the accessibility tree.

A mixed row names the part that works: the adapter navigates, reloads and stops
a view; it has no engine-level back or forward; it evaluates a script, but
cannot preload one at document start; its block rules stop a real image, but no
rule rewrites a header.

## A declaration is not a running engine

The report keeps two questions apart.  `available` is the same runtime probe
`--engines` gives, so a build without `cef-runtime` says Chromium is absent.
`rows` are the adapter's declarations, each with the test, probe or missing path
behind it.

WebKit and Servo have no adapter in this tree, so they have no rows and one
sentence each: the table's columns for them are the target, not a claim.

The rows live beside the Chromium adapter, not in the CLI, and each has its own
test.  The one Chromium capability table is now a free function that both the
`Engine` implementation and the report read, so the view contract and the
Section 3.6 audit cannot drift without a test failing.

## The report

`anansi --capabilities` prints `source`, `note` and an `engines` array.  The
Chromium entry holds fourteen `rows` of `capability`, `row`, `support`, `reason`
and `evidence`.  `support` is `yes`, `negotiated` or `no`; a `yes` has no reason
to invent, and a `no` or `negotiated` cannot omit one.

The launcher forwards the flag, so `anansi --capabilities` and
`anansi-host --capabilities` are one report.

## Checks

The tree is `0.24.0`.  `maak ci` is green: 40 files, 47 suites, 643 tests and
2,990 assertions, plus 106 sibling tests.  The Rust suites carry the new tests:
sixteen in the Chromium adapter (one per row, the table-order check and the
overlap check), one in the view crate, and the CLI's end-to-end report test.

`anansi --capabilities` printed all fourteen rows and exited 0; the launcher
forwarding test ran the same report through `anansi`.

M6-01 stays open for the seven named gaps.  This release is the audit that makes
them countable, not a claim that they are gone.

# v0.23.1 -- the which-key panel stays over the page

This is `v0.23.1`, a patch for `v0.23.0`.  A real window showed two problems
with the panel: the window grew while a prefix waited and stayed taller after
the hint hid, and the pointer motion GTK sent with that resize ended the prefix
before the next chord.

The panel is now a bounded overlay at the focused pane's bottom-left.  It wraps
a long row, caps a long list at twelve rows with a footer that counts the rest,
keeps the window and the page at their sizes, and passes a click through to the
page.

The window places it with the same `Placement` that centres the core's frame, so
a window larger than the frame keeps the panel on the page.

A bare pointer motion or leave no longer ends a prefix; a button press, the
wheel, a scroll, a focus change or a prompt still does.  The host test keeps
`C-x` pending after a moved and a left event, and the chrome tests check the
row cap, the group marker and the footer.

## The Wayland check

The same sequence ran in a real GTK window on niri, on its native Wayland
backend, with the scripted double.  `C-x` showed the panel, `t` moved it to
`C-x t`, and a click on the panel hid it.  No tab command ran, and the window
stayed 1280 by 889 throughout.

The click reached the page through the panel rather than acting on a row; the
host test covers the bare-motion rule.  A second run in a fullscreen window put
the panel at the centred frame's bottom-left, and a click there hid it too, with
the window still 1805 by 1203.

## Checks

The tree is `0.23.1`.  `maak ci` is green: 40 files, 47 suites, 643 tests and
2,990 assertions, plus 106 sibling tests.  The Rust suites carry the new tests:
the row cap and its footer, the group marker, the prefix that survives a bare
pointer motion, and the panel's placement at the focused pane.

The windowed check above ran against the built window; the pixels are not in the
tree.

# v0.23.0 -- which-key shows a pending prefix's choices

This is `v0.23.0`.  A key sequence with a prefix is half a thought: `C-x` waits
for the key that says which command to run.  When a person pauses after the
prefix, anansi now shows the keys that can follow and the command each one runs.

This is the idea Emacs which-key has, it is enabled by default, and two config
rows control it.

## The pause and the panel

The default pause is 600 milliseconds.  The panel sits in the chrome bar above
the mode line and names the prefix and its choices; a choice that is another
prefix says `+ more`, and pressing it moves the panel to that prefix.

Completing the sequence, pressing a key the prefix does not know, or opening a
prompt hides the panel.  A mode or key-scheme change publishes a new keymap and
hides it, and a focus change, a click on the page or a prompt hides it too,
because the prefix belongs to a keyboard the person has left.

These are the two rows, with their defaults:

```scheme
(anansi! 'which-key #t)
(anansi! 'which-key-delay 600)
```

`which-key` is a boolean; `#f` turns the panel off.  `which-key-delay` is a
whole number of milliseconds from 0 through 5000; 0 shows the panel with the
prefix key.  Both are ordinary config rows, so `--check-config` checks them and
a reload applies them.

The reload report names `keys` when either row changes.

## The core compiles, the host draws

The core adds a sixth keymap field, `which-key`, an object with `enabled` and
`delay-ms`.  It is sent in `keymap.changed` beside `mode`, `bindings`,
`prefixes`, `passthrough` and `leader`; the schema marks it optional, and a host
that receives a snapshot without it uses on and 600 milliseconds.

The host already holds the half-typed prefix, so it starts the pause and selects
the choices from the snapshot it has.  A key never asks the core anything, which
keeps invariant 2. The decision is ADR-062.

The panel is a chrome-state value, not an overlay: it cannot cover the page and
needs no new window geometry.  A row names a command rather than its docstring;
`C-h k` still answers the longer question.  The same panel works in `emacs`,
`cua` and `vi` because all three compile into the same snapshot.

## Checks

The tree is `0.23.0`.  `maak ci` is green: 40 files, 47 suites, 643 tests and
2,990 assertions, plus 106 sibling tests.

The new tests cover both config rows, the six-field snapshot, an absent field's
default, the host's prefix choices, a refused delay, the chrome state, a group's
second panel, the host's pause timer, and teardown on a page click and a focus
change.

The native label and its placement are compiled; no display was used to view
them.

# v0.22.1 -- a cancelled crawl is a crawl that stops

This is `v0.22.1`, a patch for `v0.22.0`.  The v0.22.0 note said a cancelled
crawl still writes the pages it has.

A person's cancel did not reach the crawl: the job supervisor killed the
launcher with SIGKILL, the Guile core it started kept the sitemap open and wrote
no outline, and the job reported a page count for a file that was never written.
This patch makes the promise true.

## The signal reaches the crawl

`anansi crawl` now =exec=s the core, so the process the job starts is the crawl
itself.  A cancel sends SIGTERM and waits up to two seconds for the core's
finish path; only a child that ignores it gets SIGKILL.  A URL or time budget
uses the same path with a shorter grace.

The host test starts a crawl against a slow fixture, sends SIGTERM after the
first progress line, and requires that the child exits cleanly with an outline,
a whole sitemap and no request to a refused path.

## The small things the audit found

The core now prints one sentence when the outline cannot be written, instead of
a backtrace.  `--max-urls 0` is refused because a budget of no pages is a typo,
not a crawl.  The real HTTP test adds the pinned araneola checkout to its load
path, so the gate runs it instead of skipping it.

The report says "crawled 1 page", and a page is counted once in the visited
count.

## Checks

The tree was `0.22.1`.  `maak ci` was green: 40 files, 47 suites, 642 tests and
2,980 assertions, plus 106 sibling tests.

The host's two tests run the real launcher against a local HTTP server: one
requires the outline and sitemap and no request for the refused path, and the
other cancels a slow crawl and requires its files and its clean end.

# v0.22.0 -- M6-06: one site as an outline and a sitemap

This is `v0.22.0`, M6-06.  `anansi crawl` walks one site into an outline tree
and a sitemap.  It obeys robots.txt and the crawl delay, keeps a URL and depth
budget, lists a canonical URL once and keeps a `noindex` page out of the
sitemap.

A cancelled crawl still writes the pages it has.

## The crawl owns its frontier

The pinned araneola's queue reports a page to its writer as a URL and a
last-modified date.  An outline node also needs the title, the depth and the
page that linked it, and the queue does not report those.

So the walk is anansi's, with a queue in `core/anansi/crawl.scm`, and araneola
supplies the parts: fetch, HTML analysis, robots.txt and the sitemap writer, all
behind `(anansi internal araneola)`.  ADR-061 records the decision and the
alternatives.

## One file for one site

The outline is the generic tree the history and bookmarks use, under the kind
`anansi-outline`, in a versioned envelope with a SHA-256 digest over its text.
It is written atomically and mode `0600`; a digest that does not match is
refused by name.

The default is `$XDG_DATA_HOME/anansi/outlines/<host>.scm`, or
`$HOME/.local/share/anansi/outlines/<host>.scm`.  The sitemap is the outline's
stem with `.sitemap.xml`; `--no-sitemap` skips it.

## A job that stops cleanly

`anansi crawl` is the child of the `crawl` job.  It prints one JSON progress
line per page, so the host coalesces progress as it does for a link check, and a
SIGINT or SIGTERM sets a flag the walk polls between pages.

Both the person's cancel and the URL budget go through the same finish path: the
sitemap is closed into a whole file and the outline is returned with the pages
already fetched.

## Checks

The tree is `0.22.0`.  `maak ci` is green: 40 files, 47 suites, 642 tests and
2,980 assertions, plus 106 sibling tests.

The core's suite drives the walk offline with injected fetch, robots, analysis
and sleep procedures: the outline's parents, depths and titles; robots.txt and
scope; include and exclude; canonical and `noindex`; a URL budget; a depth
bound; a cancellation with a whole sitemap; a five-thousand page budget and
wait; and the outline file's round trip, digest and version refusal.

The host's test runs the real launcher against a local HTTP server and requires
the outline and sitemap and no request for the refused path.

# v0.21.0 -- M6-05's mouse menu, with link and selection rows

This is `v0.21.0`, the second half of M6-05's UI slice.  The context menu is now
usable with a mouse, and it uses the right-click point: a link under the point
opens in a new tab, and the page's selected text is searched.  The rows are still
core commands, and the keyboard path is unchanged.

## A context menu row is a click target

The context menu's rows are now usable with a mouse.  The window's GTK labels
hit-test the click and write one `prompt "row id"` line to the host; the host
sends the reliable `prompt.input` event with kind `row` and the row's id.

The core selects that row and runs exactly its action, whatever is marked, then
closes the prompt.  An id, not a position, is what survives a refresh that moves
a row; an id the prompt no longer offers sends nothing.

A click on the page while a prompt is open sends `ESC` and is swallowed, so the
menu closes without acting on the page behind it; a click on the page background
outside every pane, or on a chrome label outside the rows, does the same.

The keyboard path is unchanged: text narrows, the arrows choose, Return runs and
ESC closes.  ADR-060 has the amendment.

## The click point chooses the target rows

On the secondary press the host asks the page what is under the point.  One
`evaluate` runs `document.elementFromPoint` and `window.getSelection`, and the
answer is a JSON string with the nearest link's absolute address and the
selected text.

The event's two new optional fields, `link` and `selection`, carry them with the
view and point.

The probe waits at most half a second, because the menu is on the input path; a
page with no frame, a busy main thread, an engine that cannot evaluate, or an
answer that is not JSON is no target, and the ordinary menu still opens.  The
host trims and bounds both strings.

The core puts `Open link in new tab` and `Search selected text` before the
page-level rows.  The link row runs `tab-new` with the address; the selection
row runs `open-url` with `search-url` of the text, so a selection that looks
like an address is searched rather than opened.

The rows capture the target they were built for, so a refresh cannot make a link
row act on a later selection.  =M-x context-menu= has no point and therefore no
target rows.

## Checks

The tree is `0.21.0`.  `maak ci` is green: 39 files, 45 suites, 630 tests and
2,929 assertions, plus 106 sibling tests.

The host tests require a right click to send `view.context-menu` with the link
and selection, to keep both halves of the click from the engine, to trim and
bound the answer, and to keep the host's bound equal to the schema's.

The Scheme tests run both target rows: the link row opens a second tab and
leaves the original, the selection row opens the DuckDuckGo search, and a
selection that looks like an address is still searched.

The real Chromium check loads a page with a link and a paragraph at known
points, selects the paragraph, runs the same probe, and requires the link
address and the selected words.  The protocol corpus has a `view.context-menu`
line with both fields.

# v0.20.0 -- M6-05's reading modes, a content path, and a Lisp context menu

This is `v0.20.0`, the first half of M6-05, and it adds the context menu.  The
host now applies the policy bundle's `content` rules, so the dark, user CSS,
reader and small-web modes change a real page; reader and small-web ship as two
new modes.  A right click opens a menu whose rows are Lisp commands.

## The content section is applied

After a document finishes, the host turns each `css` rule into a constructable
stylesheet in `document.adoptedStyleSheets` and evaluates each `script` rule in
the page as a function body.

An adopted sheet is used instead of a `style` element because a strict
`style-src` policy blocks the element and would silently disable every mode; the
real check serves such a page and requires the sheet to apply.

A `url` rule's file is read when the rule is applied, so an edited user
stylesheet takes effect on the next page.  A new bundle removes the sheets the
old one installed before it applies the new ones, which is what makes a mode
toggle act on a page that is already open.

A file that cannot be read is reported and skipped, and an injection failure is
named on the host's log; one bad rule does not blank the page.

Chromium can evaluate only after a frame exists, so a `document-start` rule is
refused by name with `capability-missing` and `content` in the reason before any
part of the bundle is applied.  A `document-end` rule, or one with no `when`, is
the supported form.

The engine trait is unchanged: the host uses `evaluate`, gives a script rule a
function wrapper so statements are valid, and ADR-059 records why the preload
API is a later task.

The core sends the bundle again when either section changes.  Before this it
compared only the intercept rules, so enabling a content-only mode compiled a
new bundle the host never received; `session-publish-policy!` now caches both
sections.

## Reader and small web

`reader` (`C-c R`) injects a sheet and a script.  The script finds an `article`,
`main` or `role`"main"= element with at least 400 characters, then marks the
root `data-anansi-reader`"on"= or `"refused"`.

The sheet styles a quiet column only in the `on` state; the `refused` state
shows a small sentence instead of a blank page.  A mutation observer repeats the
choice when the body changes, so an article a single-page app renders after the
load is read too.

The DOM is never replaced, so disabling the mode removes the sheet and restores
the page.  `small-web` (`C-c W`) is one sheet: a 44rem measure, a serif, a quiet
background, and images no wider than the column.

## A context menu the core owns

A right click no longer reaches Chromium's own menu.  The host consumes the
press and the release, so a native menu cannot open, and sends the closed
`view.context-menu` event with the view and the click's point.

The core opens `context-menu`, a prompt titled "Context menu", and the prompt
path is the one `M-x` uses: typing narrows it, the arrows choose, and Return
runs the row.  The command is also `M-x context-menu`, so the menu does not need
a mouse.

A click in one pane of a split focuses that pane's buffer first, so the rows act
on the page that was clicked.  ADR-060 records the decision.

The rows are ordinary commands: Back, Forward, Reload, Stop, Find in page,
Bookmark this page, Open address, Reader mode, Small web, Dark mode, Open in new
tab (with the page's own address), Close tab, and `All commands…`, which opens
`M-x`.

A mode toggle is a row only when its command exists, so a session without that
mode does not offer a row that would refuse.  A new tab row is absent on an
`anansi:` page, because there is no page address to open.

The protocol's event list grows by one, `view.context-menu`; the schema, the
codec constant and the policy's forwarded-event list agree.

The rows are page-level.  The event carries the click's point, but this slice
does not yet ask the page for the link, image or selection under it, so there is
no row that claims to act on one.  The menu is also keyboard-driven: a pointer
click does not choose a row, as with every prompt.

Link and selection rows, and prompt mouse selection, are later work and are not
claimed here.

## Checks

The tree is `0.20.0`.  `maak ci` is green: 39 files, 45 suites, 626 tests and
2,908 assertions, plus 106 sibling tests.  The host test requires a right click
to send `view.context-menu` with its point, to suppress both halves from the
page, and to leave a primary click alone.

The context menu itself is a Scheme test: the same prompt opens from the
command, its rows name ordinary commands, and a mode's toggle appears only when
installed.  `context-menu-for-view` uses the event's view to focus that pane
before the rows are built.

The host test for content requires both kinds in the engine's record and a
document-start refusal by name.

The real Chromium check proves the content path under `style-src 'none'`: an
inserted `style` element is blocked, the adopted sheet changes `body`'s computed
background, a script leaves a DOM marker, and the cleanup removes the sheet.

It then loads the reader's real sheet and script from `reader.scm` with Guile:
an article page is marked `on` with a 672px measure and its header hidden, and a
page without an article is marked `refused` with the reader's sentence visible.
The reader and small-web rules also have their own `(veritas unit modes)` tests.

The content path, reader and small-web rules are in place.  The M6-05 row that
asks a mode to hook a core-delivered event is not part of this slice: the host
applies content after a load, and the reader watches the DOM itself.

The rest of M6 -- that row, request prompts, the remaining engine rows, and the
follow-ups in issues #2 and #4-#7 -- is still open.

# v0.19.0 -- M6-01 is finished: a real clear, the blocklist on the wire, a checked Tor exit

This is `v0.19.0`, the M6-01 finish.  Chromium now clears one origin's site
data and answers the four counts, the configured blocklist's decoded bundle
reaches the engine, and the Tor exit check ran against a real daemon.

## A site-data clear in Chromium

`M-x clear-storage` in Chromium removes the focused page's cookies, local
storage, Cache Storage entries and service-worker registrations.  Cookies go
through the view's request context's cookie manager; a page script counts and
clears the other three.

The `cache` row is Cache Storage, not the profile's HTTP cache: Chromium has one
HTTP cache for every site, and clearing it would reach a site the person did not
name.  The manual says this, and ADR-057 has an amendment that records the
correction.

The real test serves a page on a local origin with two cookies, two
local-storage keys, a Cache Storage entry and a service worker.

It requires the clear to answer
`2 cookies, 2 local-storage keys, 1 cache entries and 1 workers`, the page to
hold no local storage or cookie afterwards, and a second clear to be empty.

Cookies are deleted by name as well as URL: CEF's URL-only delete removes host
cookies but not domain cookies.  The conformance storage check also loads a real
origin now instead of asking a blank view to clear `https://example.org`;
Chromium passed 13 checks with 1 skipped for a named reason.

## The blocklist reaches the engine

The core sends the whole decoded bundle as the closed `policy.set` method after
the handshake, after `reload-config`, and after a mode enable or disable or a
focus move when the intercept rules changed.  A session with no intercept rules
sends nothing extra, so a focus move alone is not traffic.

The host decodes it, maps its `intercept` section to request rules, stores them,
and gives them to open, new and resumed views before their first navigation.

The core test requires the policy request before the first `view.create` and a
new rule after `blocklist-toggle`; the host test now requires the decoded rule
in the engine; and the adapter test proves a blocked subresource never reaches
its listener.

## The Tor exit is checked

`maak tor-exit` loaded `https://check.torproject.org/api/ip` through a temporary
Tor 0.4.8 daemon at `127.0.0.1:9050` and required `"IsTor":true`; the exit
answered through the proxy.

With the daemon stopped, the same task prints its named skip and exits 0, so a
green line does not mean an exit was checked when no daemon was there.  The
adapter's listener probe now runs after `bootstrap`: before CEF starts, the
sandbox makes loopback unreachable and the test could not name the real reason.

## Version and checks

The tree is `0.19.0` and `anansi --version` answers `anansi-core 0.19.0`.  =maak
ci= is green (formatting, clippy, sift, the pin check, the docs gate, the build,
the Scheme suites, the Rust suites and the siblings): 39 files, 45 suites, 621
tests and 2,886 assertions, plus 106 sibling tests.

`maak conformance-chromium` passed 13 checks with 1 skipped.  The M6-01 adapter
test passed all three checks (proxy, blocklist and storage) against the pinned
158.0.6 cache.

M6-01's three open rows are done.  The rest of M6 -- request prompts, the
remaining engine rows, and the follow-ups in issues #2 and #4-#7 -- is still
open.

# v0.18.2 -- the version survives a warm cache

This is `v0.18.2`.  It fixes a report the release itself caught: on a machine
with a warm Guile cache, `anansi --version` still printed `anansi-core 0.16.0`
for a 0.18.1 tree.

The cause is a cache rule, not a version constant.  `core.scm` called
`anansi-version` through its import, and Guile inlined the constant into
`core.scm`'s compiled file.  Bumping only `api.scm` left that compiled file
valid, so the compiled core kept the old string.

The version action and the IPC hello now resolve `(anansi api)` when they are
asked, so the next run reads the new `api.scm`.  A Scheme test would not have
caught it: the defect only appears with a warm cache, so the check is a real
`anansi --version` after a bump.

The v0.18.1 report and launcher fixes are unchanged; this release only moves the
version read to the place where it cannot be frozen.

## Version and checks

The tree is `0.18.2` and `anansi --version` answers `anansi-core 0.18.2`.  =maak
ci= is green (formatting, clippy, sift, the pin check, the docs gate, the build,
the Scheme suites, the Rust suites and the siblings), `maak conformance-chromium`
passed 13 checks (1 skipped for a named reason), and the cef-runtime doctor and
refusal checks still pass against the pinned 158.0.6 cache.

# v0.18.1 -- the report says what the loader can use

This is `v0.18.1`, a correctness release for the version report v0.18.0 added.
The report no longer calls a directory an engine: a named root that holds no
distribution, a WebKit or Servo directory with no adapter, and a standard cache
that nobody named are all absent, each with the sentence that says why.

The launcher also forwards `--doctor` and `--engines`, so the command the task
named works as written.

## What changed

- Our own `--engines` probe used to count any existing directory in
  `ANANSI_WEBKIT` or `ANANSI_SERVO` as a working engine.  Neither adapter is in
  this tree, so both rows are absent with the table's reason until one is.
- A named `ANANSI_CEF` that holds no distribution reported chromium
  `available: true` with no version.  It is now absent, with the root's own
  sentence ("holds no CEF distribution").
- A stale standard cache made the doctor print the old-engine refusal even
  though the startup gate correctly ignored the unnamed cache.

  The report now distinguishes a **named** root from a **discovered** one: the
  cache is still shown, but it is not the loaded engine.
- A cache with more than one unpacked release prefers the newest supported one;
  an old directory beside a working engine no longer turns the engine absent.
- `anansi --doctor` and `anansi --engines` run the host's reports.  The host is
  the process with the adapters; the launcher forwards the flag and the exit
  status rather than keeping a second copy of the report.
- The header parser's `CEF_VERSION_MAJOR` / `CHROME_VERSION_*` fallback is now
  tested, the dead accessors are gone, and `guix.scm` names the tree's version.

## Still open

M6-01 is still open: Chromium refuses a storage clear by name, the blocklist's
decoded bundle does not reach the engine, and no Tor exit was checked here
because no daemon listens.

A binary built with `cef-runtime` needs `libcef.so` on the loader path even for
`--doctor`, because the dynamic linker resolves it before the program starts;
the manual says so.

## Version and checks

The tree is `0.18.1` and `anansi-version` answers `0.18.1`.  `maak ci` is green
(formatting, clippy, sift, the pin check, the docs gate, the build, the Scheme
suites, the Rust suites and the siblings), and `maak conformance-chromium` ran
against the pinned distribution with the same 13 checks as v0.18.0.

The GitHub **Gates** job is red before it runs anything (=cargo: command not
found= in the byggsteg image), as it was for v0.17.1; the Chromium conformance
job passed on the same commit.  That is the runner image, not this tree, and is
tracked in issue #28.

# v0.18.0 -- the engine's version is a probed fact

This is `v0.18.0`, the second M6 slice and the answer to M6-03.  The host
reports the CEF release it pins, the oldest release it loads and the version the
discovered distribution states, and it refuses a distribution below that floor
before the library is loaded.

It does not finish M6: Chromium still refuses a storage clear by name, the
blocklist's decoded bundle still does not reach the engine, and no Tor exit was
checked here because no daemon listens.

## The pin, the floor and the distribution

`anansi-host --doctor` gains a `cef` object.  `pinned` is `158.0.6` and
`chromium` is `158.0.8127.89`, both from the `cef` crates' own pin in
`Cargo.lock`; a test reads the lock and fails if the two disagree.

`minimum` is `158.0.0`: CEF's API version is a major-only number, so a 158
distribution is the same ABI family and a patch release newer than the pin is
not refused.

The `distribution` object names the root that was probed, the version its
`include/cef_version.h` states, the Chromium release inside it, and whether it
is `supported`, with the refusal sentence when it is not.

The read is the adapter's `distribution` module, which needs no browser: it
looks three directories below the root (the layout `cef-dll-sys` writes), reads
the two versions from the header, and treats a directory without `libcef.so` or
the header as absent.

`--engines` carries the same version on the chromium row, and both reports call
one function, so they cannot disagree about what is available (a test runs both
and compares every engine).

## An old engine is a sentence, not a crash

Before `bootstrap`, a Chromium session asks the same probe and stops if a
**named** root's header states a version below the floor, printing the version
it found, the minimum and the pin.

The standard cache is not enough to refuse: the loader does not promise to use
it, and a stale cache must not block a runtime shipped beside the binary.
Loading the library first is how a struct-layout mismatch becomes a crash inside
CEF instead of something a person can act on.

A `--doctor` report on the same machine says `supported: false` with the same
sentence.

A distribution that ships only the runtime -- `libcef.so` without the C++
headers -- is **not** refused.  A missing header is not evidence of an old
engine, so the report says the version is unknown and loads the library.

The decision and its alternatives are
[ADR-058](adr/058-the-engine-version-is-probed-before-it-loads.md).

## Tests

The adapter's module proves a supported version, an old one, a missing root and
a library without a header, and the header parser's own shapes.

The host's CLI tests run the real binary against fake roots: the pinned and
discovered versions in `--doctor`, the old distribution's refusal sentence in
both `--doctor` and the gate `main` calls, the unversioned runtime, a machine
with no distribution, and the two reports agreeing on every engine.

## Version and checks

The tree is `0.18.0` and `anansi-version` answers `0.18.0`.  `maak ci` is green:
formatting, clippy, sift, the pin check, the docs gate, the build, 45 Scheme
suites with 618 tests and 2,877 assertions, the Rust suites, and the sibling
suites (106 passed).

`maak conformance-chromium` also ran against the pinned distribution: the engine
passed 13 conformance checks (1 skipped for a named reason), the real
`target`_blank= popup became a second tab through the host and the core's child
policy, the M6-01 proxy and blocklist checks passed, and the packaged `find.js`
ran in a real page.

A host built with `cef-runtime` and `ANANSI_CEF=~/.cache/anansi/cef` reported
chromium `available: true` with version `158.0.6`; the same binary, pointed at a
fake `157.0.2` distribution, exited 1 with the refusal sentence and loaded
nothing.

`maak tor-exit` still names its skip: no daemon listens at `127.0.0.1:9050`.

# v0.17.1 -- documentation and task tracking

This release changes no browser behaviour.  It cuts the repository's prose down
to the documents that are still true, and moves the action plan to GitHub where
progress is visible without reading a 1,100-line file.

## The plan is GitHub issues and milestones

M6 through the post-1.0 work now live in four milestones, each with a tracking
issue: [M6 #23](https://github.com/jjba23/anansi/issues/23), [M7
#24](https://github.com/jjba23/anansi/issues/24), [M8
#25](https://github.com/jjba23/anansi/issues/25) and [post-1.0
#26](https://github.com/jjba23/anansi/issues/26).  Every task keeps its stable
id, its scope and its "done when" in an issue.

The new [roadmap](roadmap.md) is only the map; it does not repeat the tasks.
Risks and open questions are tracked in
[#27](https://github.com/jjba23/anansi/issues/27).

## The stale documents are gone

`docs/decisions.org`, `docs/background.org` and `docs/milestones.org` were
removed.

The decision log duplicated the ADRs and was months out of date; the background
chapter carried a prior-art table and boundary prose; the boundary rules that
still bind are the ones the `guile-safe` tests enforce, and its sibling-library
rules now live in `siblings/README.org`.  The milestone file duplicated what the
issues now say.

The glossary from the background chapter survives as `docs/glossary.org`.  The
release notes keep `v0.17.0` and link to GitHub for the older releases.

The README is a front page again: status, requirements, install, quick start, a
documentation map and the gate, with the full command reference left to the
manual.

## Version and checks

The tree is `0.17.1` and `anansi-version` answers `0.17.1`.  No code changed
except one test comment that cited the deleted milestone file.  The release was
checked with `maak docs` and `maak ci` (the pinned Veritas suite, the docs
gate, clippy and fmt); no Chromium or Tor check is needed for a prose release.

# v0.17.0 -- the first M6 slice: a real page, its proxy and its rules

This is `v0.17.0`, the first M6 snapshot.  A real Chromium page runs a content
script packaged into the host, every view has its own request context and proxy,
and block, upgrade and redirect rules are applied in Chromium's resource request
handler.

It does not finish M6-01: Chromium still refuses a storage clear by name, the
blocklist's decoded bundle does not yet reach the engine, and no Tor exit was
checked here because no daemon listens.

## The find script is packaged and runs in a real page

`host/crates/anansi-host/src/find.js` is the find body, compiled into the host
with `include_str!` instead of rebuilt as a Rust string.  It is one line on
purpose: the script travels inside one IPC line.

A real Chromium test loads a page with two matches, evaluates
`find::content_script` in it, and requires `{"matches":2,"active":1}` and then
`2 of 2` on the repeat.  The test is `harness = false` because CEF owns the
bootstrapping thread, and it prints a named skip without `ANANSI_CEF`.

## A view's proxy is its own request context

The CEF adapter creates a `RequestContext` per view, with the view's cache
directory, and passes it to the browser.  `set_proxy` sets the context's `proxy`
preference, so `M-x proxy-tor` no longer answers `capability-missing`.

A real Chromium test points a view at a local SOCKS5 server that is the only
route to the page and requires the page to arrive from it.

A Tor exit is not claimed: `maak tor-exit` loads `check.torproject.org/api/ip`
through `127.0.0.1:9050` and says `skipped` by name when no daemon listens
there, as it does on this machine.

## A block rule stops a request

`Engine::set_intercept_rules` takes =RequestRule=s -- block, upgrade or redirect
by host or subdomain -- and the CEF adapter applies the first match in its
resource request handler.

The rules are process-wide, not thread-local, because CEF runs that handler on
its IO thread; a thread-local set would be invisible where it is read.  A real
test counts a page's image request without rules, installs a block rule, and
requires the count not to move.

The blocklist's `intercept` section still has no transport from the mode to the
engine, so the configured blocklist does not block in the running browser yet.

## The real popup check runs

The popup conformance test's Guile probe checked = (anansi core)= with only
`core` on the load path, so it skipped on a machine where the core loads
`config/key-specs.scm` from the repository root.

The probe now names both directories, and the check drives a real
`target`_blank= click through the host, the core's default child policy and a
second Chromium view.  A skip is honest only when the check cannot run; this one
could.

## A title outside ASCII survives a non-UTF-8 locale

The history file's writer always stored UTF-8, but its reader took the port's
default encoding.  On a machine whose default was ASCII, as Veritas's forked
worker has, a title like "— 日本語" came back as mojibake and the digest then
refused a file the browser itself wrote.

The reader now asks for UTF-8, and so does the config loader.  The
ten-thousand-node round-trip test runs with an ASCII default encoding, so the
rule is checked rather than assumed.  This is a real bug fix, not only a test
fix: the writer and reader now agree in every locale.

## What is not here

Chromium does not clear site data (M6-01): `M-x clear-storage` answers
`capability-missing` with `storage` named.

The blocklist's rules are applied by the adapter but are not carried from the
mode to the engine yet.  =maak tor-exit= names its skip without a Tor daemon, so
a green line does not mean an exit was checked.  M5-05's blocklist UI is the
mode's prompt, not an editor for the list.

## Version and checks

The tree is `0.17.0`.  The public API grows by `RequestRule` and `RequestAction`
on the engine contract, and `anansi-version` answers `0.17.0`.

Verified with the pinned tools: 39 core Veritas files (45 suites, 618 tests,
2,877 assertions), the view contract, the mock's rules support, the host's
`m2_04` script test, the protocol fixtures, clippy with warnings denied, and the
docs gate.

The Chromium conformance task ran 13 engine checks (one named skip: the driver
cannot build an engine that lacks a capability, which only the scripted double
can do on purpose), the real popup path, and the new proxy, blocklist and
packaged-script checks against the pinned CEF distribution.

`maak tor-exit` printed its named skip because no Tor daemon listens here.  No
storage clear and no end-to-end blocklist path from a mode were run.

# Previous releases

The notes for `v0.16.0` and earlier are on the
[GitHub releases page](https://github.com/jjba23/anansi/releases).  Each one
names what the snapshot added and what it still lacked; keeping a second copy
here added length without adding a fact.
