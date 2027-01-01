# anansi — hacking

*the gate, the conventions, and your first patch*

> Thank you for looking at the code.  This guide is deliberately short: what you
> need to change something, how to prove you changed it, and what the tree will
> refuse.  The design itself is [the README](../README.md) and the chapters
> beside this file; install and run instructions are in
> [the manual](manual.md).

# Set up once

```shell
git clone https://github.com/jjba23/anansi
cd anansi
guix time-machine --channels=channels.scm -- shell -m manifest.scm
maak ci
```

`maak ci` on a clean checkout must be green.  If it is not, stop and report it —
a red gate on a fresh clone is a bug in the gate, not in you.

One requirement is easy to miss on a fresh machine: the gate builds the whole
workspace, which includes the GTK chrome crate, so GTK 4.18's development files
have to be installed even if you never open a window — =pkg-config --modversion
gtk4= has to answer 4.18 or higher (package names are in the manual's
troubleshooting, "The system library gtk4 … was not found").

`maak demo` needs none of it, and no display is needed to **build** the window.

For the real engine, also:

```shell
maak cef-fetch    # once: the pinned CEF distribution, ~3.5 GB, needs the network
maak cef
```

`maak cef-fetch` starts no browser, so it is the cheapest way to find out that the
cache is fine; the CEF tasks read `ANANSI_CEF`, then `CEF_PATH`, then the
standard cache it fills, so nothing has to be exported.

# The gate, step by step

`maak ci` runs these things in order, cheapest claim first.  Each is also a task
of its own, so you can run one while iterating.

| Step | Task | What it refuses |
| --- | --- | --- |
| 0 | `maak toolchain` | a tool the gate runs that is not on this machine: cargo, rustc, sift, veritas, timeout, pkg-config, Guile with `(json)`, GTK 4.18 -- with one sentence per missing program (#28) |
| 1 | `maak fmt-check` | files that are not formatted (`cargo fmt`, `sift format`) |
| 2 | `maak lint` | clippy warnings, sift warnings/errors, an OS conditional outside `platform/`, `view/` or an engine adapter |
| 3 | `maak siblings` | a pinned sibling whose three toolchain files disagree |
| 4 | `maak engines-check` | CEF's release, Chromium version, commit, SHA-1 and both SHA-256 spellings, the `cef`/`cef-dll-sys` lock and requirement and the adapter's constants; Servo's exact pin, `SERVO_VERSION` and lock; and `webkit6`/`gtk4` against the lock disagree between their copies (ADR-112) |
| 5 | `maak docs` | a command without a docstring, a command not reachable by name, a public export without one, a command the manual never names, a stale `docs/api.md`; checkdoc rules on the **live** registry (`maak api-docs` rewrites the reference) |
| 6 | `maak docs-consistency` | a document that disagrees with the tree: a broken link or image, an ADR with no record, a path, `maak` task, `ANANSI_*` variable or `anansi` CLI flag the tree does not have, a layout entry missing from `docs/repository.md`, a settings or key table row that disagrees with `config/key-specs.scm` or `core/anansi/keys.scm`, a capability-matrix cell that disagrees with the adapter's audit, or an ADR missing its standard header or its index row |
| 7 | `maak build` | a lockfile that does not match the manifests (`--locked`) |
| 8 | `maak tiers` | a host that stops compiling against another tier's platform crate (`--no-default-features --features platform-macos` / `platform-windows`, `--lib --bins`) |
| 9 | `maak install-smoke` | the install layout `scripts/install.scm` and the package recipes share: a missing file, or an installed launcher that does not answer its version, the host's version and `--doctor` (ADR-097) |
| 10 | `maak unit` | the Rust suite and the Veritas suite |
| 11 | `maak siblings-test` | the pinned siblings' own suites |

The Veritas run in `maak unit` is bounded (issue #33): it runs under coreutils'
`timeout` (1200 s by default; `ANANSI_VERITAS_TIMEOUT`<seconds>= overrides it),
its output lands in `reports/veritas.log`, and a run that exceeds the bound is a
named failure that prints the last lines the runner wrote -- the file and test
it was on -- and the seed line.

`veritas --only-failed` replays what a red run recorded; `VERITAS_SEED`<n>=
replays its order.

`maak fmt` writes the formatting the gate wants; `ci` never rewrites what it
judges.  `maak bench` is a measurement, not a gate, and `maak cef` /
`maak browse` are the real-engine tasks; none of them is part of `ci`, so the
gate runs on a machine with no browser, no display and no network.

The GitHub workflow runs a third job, **Frame and input budgets**, whose
`maak-budget` task writes `reports/bench/walking-skeleton.json` and whose job's
`artifacts` field has byggsteg pack it after the job whether it passed or
failed.

M9-09 adds a second budget job on the other engine: `maak bench-webkit` measures
the real WebKitGTK adapter into `reports/bench/webkit.json` and compares every
`webkit.<path>` row against `config/budgets.scm`'s `webkit-scenarios`; a runner
without `webkitgtk-6.0.pc`, or with no display and no `xvfb-run`, prints a named
skip and compares no budget (ADR-072).

`maak budget-seed` seeds both suites at 1.11x, and
`host/crates/anansi-host/tests/budget.rs` proves the seeded and `UNMEASURED`
behaviour of both on every `maak ci`, with no WebKit on the machine.

The engine conformance suite has two halves and two tasks: `maak conformance`
drives the scripted double (engine-free, and already part of `maak unit`), and
`maak conformance-chromium` drives real Chromium through the adapter, printing
the named sentence as a skip when no pinned distribution is available (a direct
run of its binary does the same).

Its crash check is the M1-07 end-to-end test: after the scenario checks it loads
a page, kills the renderer processes left under the test's own `/proc` subtree,
waits for `view.crashed` and reloads the same view; on a platform without that
kill it prints a named skip.

The same job also runs `host/crates/anansi-host/tests/cef_popup.rs`: a real page
clicks a `target`_blank= link, CEF's `on_before_popup` request crosses the host
and the core, and the core's default `child` policy creates and activates the
second tab.

It is a separate process tree, not a conformance scenario, because the host and
core are what the popup has to cross.

CI runs `maak ci` and `maak conformance-chromium` as two jobs, because the first
must pass anywhere and the second runs the engine where one is installed and
names its skip where none is.

`maak conformance-webkit` runs three checks in one task: the same suite against
real WebKitGTK, a real page driven through the `frame` backend (M6-04), and the
windowed native session (`host/crates/chrome/tests/native_engine.rs`, ADR-080),
which opens `anansi-window --engine webkit` on a private Xvfb, loads a page into
its pane, reads the pixels back, and loads a second page in a split to require
each view's accessibility export to carry its own heading (skipping by name when
the session has no accessibility bus; `dbus-run-session` is enough).

The GTK tab strip has its own display-backed check in
`host/crates/chrome/tests/tabs.rs`.  It packs the real bar around a page, asks
GTK for the widgets' bounds, and fails unless the strip is entirely above the
page and the core's active row is mapped, classed, and has a non-empty
allocation inside the strip.

It re-runs itself under `xvfb-run` when no display is named or the named display
cannot be initialised, so a headless runner still checks it; when neither a
display nor `xvfb-run` exists it prints a named skip.

The `M-x` palette has a display-backed check with the whole process tree in
`host/crates/anansi-host/tests/palette.rs`.  It starts a private `Xvfb` and
the real launcher, host, core and window with the scripted double, then types
with XTest: `Alt+x` must reach the core as `command execute-extended-command`
and reach the host as `prompt "Execute command" with 10 rows`, and the pixels of
the band below the page must change, so the window is proved to have drawn the
palette rather than only received it; typing `reload` and `Return` must narrow
the palette to one row and produce `view.command v1 reload` from the core; and
`C-x C-c` must end the session through `command quit`, the host's quit path and
status 0.  It skips by name when `Xvfb`, the X client library, XTest, a free
display number, the window program or a Guile that can load the core is missing,
and fails when a private display starts but never answers or the session misses
one of those lines.

# Conventions the gate enforces, and why

- **Every user-visible behaviour is a command**, with a docstring, reachable by
  name.  The docs gate fails otherwise.

  This is why `define-command` refuses a command without documentation at
  definition time: the error arrives where the author is looking.
- **A docstring a user can read in one line.**  First line capitalised, one
  complete sentence, at most 79 columns — Emacs's checkdoc rules, applied to the
  live registry and to every export of `anansi/api`.
- **No OS conditionals outside `platform/`, `view/` and engine adapters.**  The
  lint reads **conditionals**, not OS APIs, and fails the gate.

  If you need an OS fact somewhere else, it belongs behind a trait in one of
  those crates.
- **No HTML or CSS parsing in browser code.**  The engine renders; the only
  exception is a test double replaying scripted events.
- **No Lisp in the frame loop.**  A view backend never calls the core to draw,
  route a normal keystroke or scroll.

  If a feature needs Scheme per frame, it is redesigned.
- **One writer per state.**  The core owns browser state, the host owns platform
  state, and neither writes the other's.
- **Every test at the right layer.**  Scheme unit tests for the core with
  Veritas; Rust tests for geometry, routing, codec, storage; conformance tests
  against the engine contract, never against page pixels.

The full list of fourteen invariants is in
[architecture and invariants](architecture.md).  Read it before a design
change; a patch that violates one is a conversation, not a bug.

# Add a command (the common case)

1. Write it in the core, with its arguments, its docstring and its
   implementation in one form:

   ```scheme
   (define-command registry 'refresh-from-disk '()
     "Reload the current buffer from disk."
     (lambda () (buffer-reload (current-buffer))))
   ```

2. Bind it, if it has a key, with `define-key` in the keymap that owns it.
3. Test it in `core/tests/veritas/unit/`: a fake host, a scripted event, an
   assertion on what the core did.  No engine, no display, no network.
4. Run `maak ci`.  The docs gate will already have an opinion about the
   docstring; the Veritas suite will have one about the behaviour.

If the command needs something from the host (a new engine call, a new query),
that is an IPC change: read [the host chapter](host.md), then add the
method to `protocol/schema.json`'s closed tables, its Rust and Guile mirrors, and
a fixture to `protocol/fixtures/` in the same commit.

# Upgrade an engine

CEF, WebKit and Servo each pin a version in several copies, and
`scripts/engine-pins.scm` is the only place that checks or moves them
(ADR-112).  Do not edit a version by hand:

```shell
maak engines-update     # latest cef/servo/webkit6 crates, latest CEF, cargo update
maak engines-check      # offline: every engine pin agrees across its copies
maak cef-fetch          # put the new distribution in the local cache
maak ci
```

`engines-update` asks crates.io for the latest `cef`, `servo` and `webkit6`,
takes the CEF distribution the newest `cef` crate pins from the CEF index,
hashes the 340 MB archive (or uses the file named by `ANANSI_CEF_ARCHIVE` when
it is already downloaded), rewrites `cef.scm`, `cef.nix`, the adapter constants,
the crate requirements and `SERVO_VERSION`, and runs `cargo update` so the rest
of the Rust graph is current.  `engines-check` runs in `maak ci` and refuses a
drift before anything compiles.  WebKitGTK itself is the system's library and is
upgraded by the system package manager; `anansi --doctor` reports the version
the linked library answers, and `webkit6`/`gtk4` are what the updater moves.

# Add an engine adapter

1. A crate under `host/crates/` implementing `anansi_view::Engine`; nothing
   above the view layer may know which engine it is.
2. A capability table that answers `yes`, `negotiated` or `no` **with a reason**
   for every capability.  A capability you have not probed is not a yes.
3. The conformance suite, driven by a `Driver` for your engine, as a
   `harness = false` binary if the engine owns its thread.

   `engine-chromium-cef` does exactly that in `tests/conformance.rs`, and
   `maak conformance-chromium` runs it; an adapter adds a driver, not a case.
4. The distribution or library it needs, pinned and checksum-verified, with an
   ADR if the answer is not obvious.  [ADR-041](adr/041-cef-distribution.md)
   and [ADR-042](adr/042-cef-thread-owns-the-main-loop.md) are the two
   worked examples.

# Take a task

The [GitHub issues](https://github.com/jjba23/anansi/issues) are the queue.
Every task has an id (`M6-01`), an issue with its scope and a "done when" that
is a test or an exit criterion.  [the roadmap](roadmap.md) maps the
milestones.

- One task, one branch, named after the id: `m6-01-capability-gaps`.
- The pull request says which id it closes and how it was verified.
- If a task turns out to be blocked, ambiguous, or bigger than a week: stop and
  write the question down — an ADR if it is a decision, an issue if it is not —
  rather than guessing.  Two ADRs in this tree began exactly that way.
- Some changes need an ADR **before** code: the renderer interface, the
  tab/frame hierarchy, a breaking IPC schema change, the public Scheme API after
  M3, a new engine or platform, a performance budget.

# Re-record the film when a viewer would see your change

The demo film and the manual's clips are generated artifacts that live in the
tree: `resources/anansi-demo.mp4` (the long film the README links),
`resources/anansi-demo.gif` (the short film the README shows) and
`resources/docs/<feature>.gif` (the clips `docs/manual.md` embeds), each with
its manifest and SHA-256 (ADR-089, ADR-090).

They are not part of `maak ci` — a film needs a display, a browser and the
network — so nothing in the gate will tell you they are stale.

Re-shoot them whenever a change is something a person **watching** the browser
would notice: a new command or key, a chrome or face change, a new engine
behaviour, a new overlay or panel, a new menu row, a default that changes what
the window shows.

Add or update the scene in `scripts/demo-gif.scm`'s `%scene-table` when the
change deserves a moment of its own, and re-shoot with:

```shell
maak reshot        # the README's film and the manual's clips, twice over
maak ci            # the gate still has to be green
maak release       # the tag and the notes, from docs/release-notes.md
maak release-publish
```

`maak reshot` is two film sessions: the long cut and the short cut into
`resources/`, then one GIF per feature into `resources/docs/`.

It needs a private `Xvfb` (or `--allow-shared-display`), `ffmpeg` with `x11grab`
and `libx264`, `xdotool`, a CEF distribution and the network — the film visits
live sites, and the script refuses by name when one does not answer.

A clip for one feature alone is `ANANSI_FILM_FEATURE`<name> maak gif= (or
`--feature <name>` in the script), and `guile scripts/demo-gif.scm --list`
prints every scene, feature and cut.

The release notes say what the film now shows; the manifests beside each output
record the commit, the sites and the tools that made it.  An agent that ships a
visible feature is expected to do this before it cuts the release — the gate
proves the code, the film is what a person sees first.

# Commit messages

Explain **why**, not **what** — the diff says what.  Name the task id when there is
one, and say what was verified.  If a commit leaves something deliberately
undone, say so in it; a half-finished thing that is labelled is useful, and one
that is not is a trap.

# Tests are the specification, too

A green suite proves only what it asserts.  When you add behaviour, add the
assertion that would fail without it, at the layer that owns the behaviour:
Veritas for the core, `cargo test` for Rust, the conformance suite for an
engine, the golden files for chrome state, the fixture site for a crawl.

When a test cannot run on a runner, it skips with a named reason, never
silently.

# Asking

No question is too small.  If something in these documents made you stop and
scroll twice, that is a documentation bug and reporting it is a contribution.
