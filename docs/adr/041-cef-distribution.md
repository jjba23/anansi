# ADR-041 — the CEF distribution is a pinned artefact, not a build-time download

- Status: accepted
- Date: 2026-12-04
- Milestone: M0 (blocks M0-06 and M0-11)

## Context

M0-06 is "CEF adapter: pin CEF, build the shim, create a browser, navigate,
load/title/URL events, input, scroll, video, sandbox on", and its "done when" is
a real page in Chromium.  M0-11 is the `native` vs `texture` bake-off, which
needs the same runtime to measure.

README.md, the engine portfolio already settles the policy ("Chromium ships with
us"; a pinned CEF distribution and its helper binaries are a release
dependency), and Chromium settles the embedding (CEF on Linux, macOS and
Windows; a native child view by default, OSR where the host composites).

What the policy does not settle is where the pinned distribution *comes from*
during development and CI, and that is the question this record asks.

The environment this work is being done in has no CEF at all:
`pkg-config --exists libcef` fails, no CEF distribution is installed, and
nothing is vendored under `cef/`.

WebKit is absent for the same reason (`webkit2gtk-4.1` is not installed), so M9
is in the same position for a different reason.

## Options

1. **Vendor the pinned distribution into the repository** (`cef/`, as the
   repository layout's layout already names).

   Reproducible and offline-friendly, but a CEF release is hundreds of
   megabytes, which is a hostile thing to put in Git; a Git LFS or release-asset
   download keeps it out of history but adds a fetch step anyway.
2. **Fetch the pinned distribution at build time** using a checksum-pinned URL
   in `manifest.scm`/`guix.scm` and a build step.

   Reproducible by hash, and the normal way a CEF dependency is packaged; it
   makes the first build require the network, which the testing and CI chapter's
   "no network" test rule does not forbid but a hermetic CI does.
3. **Require `ANANSI_CEF` and refuse to build the adapter without it.**  The
   `--engines` report already does this honestly: it names the variable and says
   the adapter is missing.

   It makes the adapter optional in a developer's tree and mandatory in a
   release, which is exactly the split the tree wants, but it means M0-06 cannot
   be finished on a machine that never fetches it.

## Decision

**Option 2 for releases, option 3 for a source checkout, and never a
build-time download from an unpinned URL.**

- A release build gets CEF from a checksum-pinned source named in the packaging
  recipes (M8-01), so "Chromium ships with us" is true of the artefact a user
  installs.
- A source checkout builds the adapter only when `ANANSI_CEF` names a
  distribution; otherwise `anansi-host --engines` reports chromium absent with
  that sentence (which is what it does today) and nothing else in the tree
  changes.

  This is the platform model and tiers' "a missing service is a runtime error
  with a reason, never emulated".
- The sandbox is never disabled to make an adapter work; a distribution whose
  sandbox cannot run is reported unavailable, not papered over.

## Consequences

- **M0-06 and M0-11 cannot be completed in an environment without CEF.**  That
  is a property of the environment, not of the design, and this record is the
  honest place to say so.

  What M0-06 needs before it can start is one of: a pinned CEF URL and checksum
  added to the packaging recipes, or a `ANANSI_CEF` pointing at a distribution
  on the machine.

  The adapter crate (`engine-chromium-cef`) and the shim (`host/cef/`) are
  unimplemented rather than half-implemented, because a stub that pretends to
  render is worse than a named absence.
- Everything M0-06 depends on is now in place and tested without it: the
  `ViewBackend` contract with two backends and their capability sets (M0-05), the
  IPC and its supervision (M0-02), the chrome (M0-08), the CLI's `--engines`
  (M0-09) and the benchmark harness that will produce M0-11's numbers the moment
  an engine exists (M0-10).
- Revisit when packaging (M8-01) picks the exact CEF version, which is also when
  ADR-009 (CEF process model) and ADR-030 (CEF vs WebView2) get their evidence.

## Update 2026-12-04: the spike, run — what CEF actually needs on Linux

The paragraph above was written from an environment with no CEF. It was then
measured, and the measurement changes what the next session has to do, so it is
recorded here rather than left to be rediscovered.

**The distribution is fetchable and complete.**

The pinned artefact
`cef_binary_158.0.7+g8900448+chromium-158.0.8127.108_linux64_minimal.tar.bz2`
(339.8 MB, SHA-1 `8254a68ce46a6eff19c76ad964dcab5f5d50b02d`) downloads from the
index CEF publishes, unpacks to a cache root, and every shared library
`libcef.so` names is present on this machine.

The `cef` / `cef-dll-sys` 158.0.0 crates build against the version they pin
(`cef_binary_158.0.6+g23f1736+chromium-158.0.8127.89`, SHA-1
`ec558d6b418d5e31c8ee630f53c3983128d1cbe0`), which `cef-dll-sys` fetches and
verifies itself into `$CEF_PATH/<version>/<os>_<arch>`.

**Two traps, both real, both cheap once known:**

1. *CEF refuses every app struct until the client declares its API version.*

   `cef_execute_process` aborts with
   `CefApp_0_CToCpp called with invalid version -1` — not only for the
   application passed in, but for CEF's own default app when `None` is passed,
   which is what makes the message look like a broken distribution.

   It is not: CEF 158 configures its API version from the *first* call to
   `cef_api_hash(version, 0)`, and `cef_api_version()` answers `-1` until one
   has been made (`include/cef_api_hash.h`). One call with
   `CEF_API_VERSION_LAST` (`15800` for this distribution) before
   `cef_execute_process` is the whole fix, and the adapter must make it before
   anything else it does.
2. *`cef-dll-sys` does not link the C++ wrapper on Linux.*  Its `build.rs`
   builds `libcef_dll_wrapper` for Windows and macOS and links it, and on Linux
   only emits `cargo::rustc-link-lib=dylib=cef`.

   The wrapper is not needed for the conversion (libcef carries its own), but a
   consumer that wants the C++ wrapper's helpers has to build and link it
   itself; an upstream patch is worth a PR.

**What the spike then proved, with the sandbox on** (`no_sandbox` left at 0, no
`--no-sandbox` and no `WEBKIT_DISABLE_SANDBOX`-style escape): CEF initialises; a
windowless (OSR) browser is created and loads a `data:` URL; `on_title_change`,
`on_address_change` and `on_loading_state_change` report the page's title, URL
and `finished`; `execute_java_script` plus `on_console_message` answers with the
page's own value; and `on_paint` delivers an 800×600 frame after `was_resized()`
and `invalidate(VIEW)`, which is the sequence an OSR view backend has to perform
before it may expect a frame.

This runs on the machine's real X11/Wayland session, from a process that called
the CEF API on its main thread, with an external message pump
(`do_message_loop_work()`).

**What this does and does not settle.**  M0-06 is startable: the recipe above is
the adapter's first twenty lines.  It is still not finished, and this record
does not claim it is.

What remains is the adapter crate itself (`engine-chromium-cef`), the host's
threading decision (CEF must own the thread that initialised it, which the
host's async serve loop does not currently give it), keyboard and IME delivery
to the page, video playback under OSR with this distribution's codecs, and the
end-to-end path that turns the events above into `view.load-changed` /
`view.title-changed` / `view.url-changed` messages.

The `--engines` placeholder that reports chromium available from an existing
`ANANSI_CEF` directory (`host/crates/anansi-host/tests/cli.rs`) stays as it is
until the adapter it is standing in for exists, because changing it without the
adapter would replace one guess with another.

## Update 2026-12-04 (second): the adapter exists, and what it cost to get right

`host/crates/engine-chromium-cef` now implements `anansi_view::Engine` against
CEF 158 behind a `cef-runtime` feature, and `maak cef` runs `cef-probe`, which
attaches a windowless view to a real browser and checks what the contract
promises: the load reports started and finished, the page's title and URL arrive
as the `view.*` events, a script answer comes back, a frame of the view's size
is painted, and pointer, key, text and IME input reach the page — the last one
verified by reading the field the text was typed into.

The CEF sandbox is on, and `maak ci` neither downloads a browser nor needs one.

Four things had to be got right, and each looked like something else:

1. *The view's rectangle exists before the view does.*

   CEF asks for it synchronously inside `browser_host_create_browser_sync`; a
   handler that looked the view up in state answered nothing, CEF got a
   zero-sized surface, and the zygote died with
   `Zygote could not fork: process_type renderer … child_pid -1`.

   Each handler now carries its own view identity and its own geometry cells.
2. *The client and the command line must outlive the browser.*  CEF holds pointers
   into both; a client dropped at the end of `attach` and an `Args` dropped at the
   end of a bootstrap function are use-after-free.
3. *Nothing happens unless the loop is pumped.*  The adapter uses CEF's external
   message pump, so `drain_events` and `take_frame` each turn the loop: a host
   that polls for events is a host that keeps the browser alive.

   Without it the browser process looked healthy while its network service was
   killed for never answering.
4. *The profile is the browser's.*  `ANANSI_CACHE_DIR` decides where the
   Chromium profile lives; CEF's default `$HOME/.config/cef_user_data` is neither
   this browser's data directory nor its to fill (the persistence).

The host drives it now: `maak cef` starts the real launcher, host and core with
`ANANSI_ENGINE=chromium`, and the core prints the mode line from
`view.load-changed`, `view.url-changed` and `view.title-changed` that a real
page reported.

`--engines` also stopped believing a directory: a build compiled without the
adapter says so even when `ANANSI_CEF` names one (invariant 6).

M0-06's four clauses now pass, on this machine and with the sandbox on: a real
page loads (through the launcher, host, IPC and core), typed input reaches it
(`cef-probe` types and reads the field back), video plays (a generated 1 s VP8
WebM reaches `readyState` 4 and advances past 0.2 s), and the page's title
arrives as `view.title-changed`, which the core renders in its mode line.

`cef-probe` also serves a page whose body it never finishes, stops that load and
requires a terminal load event.

The stop-only entry point is `cef-stop-probe`, plain `std` around
`cef-probe --stop-only`, so it checks `ANANSI_CEF` before CEF's libraries load
and an unset variable prints a named skip instead of failing in the loader.

`maak cef-stop` is that entry point with its build; `maak cef` runs the adapter
probe and the pipeline, or prints the same named skip when the variable is
unset.  `maak ci` needs neither a browser nor a distribution.

What M0-06 did not settle, and what M0 still needs: the conformance suite had no
`ChromiumDriver` (it cannot run inside libtest for the thread reason above), and
there is no `view.command` that forwards input end to end.  The serve loop's
event tick and `stop` arrived with M1-04, below.

The view-backend bake-off that was the other open item is decided in ADR-034:
OSR (`texture`) is the Linux default, measured, and a windowed body is the
follow-up that has to beat it with numbers.

## Update 2026-12-06: the serve loop ticks

The event tick above now exists: `serve::run` and `serve::run_windowed` pump the
browser on the window's 16 ms clock, and the events it drains travel to the core
on the serving loop's channel.

A navigate or reload is therefore accepted at once instead of waiting for its
load, which is what lets M1-04's `stop` cancel a load while it is running.  The
answer no longer carries the load's events; the clock does, and the protocol
always permitted that shape.

## Update 2026-12-06: the conformance suite has a Chromium driver

The open item above is closed.  `engine-chromium-cef/tests/conformance.rs` is
the `harness = false` binary the thread reason asks for: it hands
`anansi-conformance` a `ChromiumDriver`, and `maak conformance-chromium` runs
it.

The suite crate stays engine-neutral -- an adapter adds a driver, not a case --
and the engine-free half already runs in `maak ci`.

A runner without a distribution has no Chromium half, so that task failed with a
sentence naming what is missing rather than skipping: a CI job must not be green
without the engine.  A direct run of the test binary still prints the named skip
described above.  The 2026-12-12 update below changes the task's answer.

The adapter's own failures found while adding the driver (a failed load ending
in a misleading `finished`, a page's exception read as a timeout, a subframe's
error read as the page's) are fixed in the adapter, not in this decision.

## Update 2026-12-09: the standard cache is a root, and `maak cef-fetch` fills it

The decision above splits releases from a source checkout: a release gets CEF
from a checksum-pinned source, and a checkout builds the adapter when
`ANANSI_CEF` names a distribution.

In practice that second half was uneven: the tasks resolved the root in four
slightly different ways, and only `conformance-chromium` and `bench-memory`
accepted the standard cache (`~/.cache/anansi/cef`) that the manual, the CI
notes and this record all name as the place a distribution is kept.

`maak cef`, `maak cef-stop`, `maak browse` and `maak window` insisted on
`ANANSI_CEF`, so a machine with a perfectly good cache printed the named skip.

Two changes, both in `maak.scm`:

- **One answer to "where is the distribution".**  `cef-root` returns
  `ANANSI_CEF`, else `CEF_PATH`, else the standard cache *when it exists*, and
  every CEF task asks it.

  A *named* root is still honoured when it does not exist yet, because naming an
  empty directory is how a fetch lands there; the standard cache is only
  accepted when it is really present, so an unset variable never turns a task
  into a surprise 340 MB download.

  The two variables are not redundant: `ANANSI_CEF` is the tree's name for the
  root and travels to the probes that check it, while `CEF_PATH` is the one
  `cef-dll-sys` reads, which is what decides where a fetch goes.
- **`maak cef-fetch`.**  The download was reachable only as a side effect of a
  build, so a first checkout had to start a browser to find out whether the
  distribution could be fetched at all.

  The new task resolves the same root, creates it when neither variable names
  one, runs the smallest build that reaches the build script
  (`--features cef-runtime --lib -p anansi-engine-chromium-cef`), and fails with
  a sentence when the build comes back without a `libcef.so` under the root.

  It needs no display and no core; on a complete cache it downloads nothing.

What this does not change: `maak ci` still needs neither a browser nor network,
the sandbox is still never disabled, and nothing is vendored.

What it does mean is that the "standard cache" this record and the manual
already pointed at is now the thing the code does, and that fetching it is a
task with a name instead of a side effect.

## Update 2026-12-12: a browserless runner skips, and says so

`maak conformance-chromium` failed when neither `ANANSI_CEF` nor the standard
cache named a distribution, so a CI daemon without CEF went red on every push.

It now prints the same sentence as a skip and succeeds: the job log names the
missing distribution, and a green run without that line is the one that means
the engine ran.

The engine-free half (`maak conformance`) is still part of `maak ci`, so the
contract's shape is gated on every change; only the real-engine proof is allowed
to be absent.  A named root still runs rather than skipping, even an empty one:
naming a root is a claim that there is a distribution to fetch or use.

An existing standard cache directory gets the same treatment, so the skip means
no root at all.

## Update 2026-12-18: the packaged path (M8-06, ADR-088)

The decision above left the *installed* program out of the pinned path: a
package built by `guix.scm` or `default.nix` had the `cef-runtime` feature off,
so an installed anansi answered WebKit and no Chromium, and the only way to have
one was `maak cef-fetch` into a developer's cache.

ADR-088 settles that half: the pinned archive is now a package of its own,
`anansi-cef` in `cef.scm` and `cef.nix`, an `origin`/`fetchurl` fixed by the
same SHA-256 the archive has
(`01yvcdlvpwsv08dy0yiyi05mlgy8qrl9grfm82cy85dwy0ncgfn0`, 339,902,305 bytes),
unpacked and arranged into `<root>/158.0.6/cef_linux_x86_64/` exactly as
`cef-dll-sys` expects -- `Release/` and `Resources/` beside each other, the
headers and the CMake project beside them, and the `archive.json` its build
script reads.

Both recipes take it as an input, compile `anansi-host/cef-runtime` in, set
`CEF_PATH` for the build (so nothing is fetched from the CDN) and export
`ANANSI_CEF` from the launcher's wrapper (so `anansi --engines` and `--doctor`
read the store path, with no cache in the picture).

What that leaves unchanged is the record's own rule: no unpinned download, the
sandbox never disabled, and `maak ci` still browserless -- `cef-runtime` stays
off by default in the workspace, so a checkout without a package manager and
without `~/.cache/anansi/cef` still builds everything the gate runs.

`maak cef-fetch` stays for checkouts, and the release SBOM keeps recording the
pin, which is now the same hash the recipes name.  What is still outside this
record's scope is the other platforms' archives (M10, M11) and a
distribution-repository recipe (M8-07).
