# ADR-041 — the CEF distribution is a pinned artefact, not a build-time download

- Status: proposed
- Date: 2026-12-04
- Milestone: M0 (blocks M0-06 and M0-11)

## Context

M0-06 is "CEF adapter: pin CEF, build the shim, create a browser, navigate,
load/title/URL events, input, scroll, video, sandbox on", and its "done when" is a
real page in Chromium. M0-11 is the `native` vs `texture` bake-off, which needs
the same runtime to measure. README.org, Section 1.1 already settles the policy
("Chromium ships with us"; a pinned CEF distribution and its helper binaries are a
release dependency), and Section 6.2 settles the embedding (CEF on Linux, macOS
and Windows; a native child view by default, OSR where the host composites).

What the policy does not settle is where the pinned distribution *comes from*
during development and CI, and that is the question this record asks.

The environment this work is being done in has no CEF at all: `pkg-config
--exists libcef` fails, no CEF distribution is installed, and nothing is vendored
under `cef/`. WebKit is absent for the same reason (`webkit2gtk-4.1` is not
installed), so M9 is in the same position for a different reason.

## Options

1. **Vendor the pinned distribution into the repository** (`cef/`, as Section 10's
   layout already names). Reproducible and offline-friendly, but a CEF release is
   hundreds of megabytes, which is a hostile thing to put in Git; a Git LFS or
   release-asset download keeps it out of history but adds a fetch step anyway.
2. **Fetch the pinned distribution at build time** using a checksum-pinned URL in
   `manifest.scm`/`guix.scm` and a build step. Reproducible by hash, and the
   normal way a CEF dependency is packaged; it makes the first build require the
   network, which Section 9's "no network" test rule does not forbid but a hermetic
   CI does.
3. **Require `NAVIGISTO_CEF` and refuse to build the adapter without it.** The
   `--engines` report already does this honestly: it names the variable and says
   the adapter is missing. It makes the adapter optional in a developer's tree and
   mandatory in a release, which is exactly the split the tree wants, but it means
   M0-06 cannot be finished on a machine that never fetches it.

## Decision

**Option 2 for releases, option 3 for a source checkout, and never a
build-time download from an unpinned URL.**

- A release build gets CEF from a checksum-pinned source named in the packaging
  recipes (M8-01), so "Chromium ships with us" is true of the artefact a user
  installs.
- A source checkout builds the adapter only when `NAVIGISTO_CEF` names a
  distribution; otherwise `navigisto-host --engines` reports chromium absent with
  that sentence (which is what it does today) and nothing else in the tree
  changes. This is Section 3.5's "a missing service is a runtime error with a
  reason, never emulated".
- The sandbox is never disabled to make an adapter work; a distribution whose
  sandbox cannot run is reported unavailable, not papered over.

## Consequences

- **M0-06 and M0-11 cannot be completed in an environment without CEF.** That is
  a property of the environment, not of the design, and this record is the honest
  place to say so. What M0-06 needs before it can start is one of: a pinned CEF
  URL and checksum added to the packaging recipes, or a `NAVIGISTO_CEF` pointing at
  a distribution on the machine. The adapter crate (`engine-chromium-cef`) and the
  shim (`host/cef/`) are unimplemented rather than half-implemented, because a
  stub that pretends to render is worse than a named absence.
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

**The distribution is fetchable and complete.** The pinned artefact
`cef_binary_158.0.7+g8900448+chromium-158.0.8127.108_linux64_minimal.tar.bz2`
(339.8 MB, SHA-1 `8254a68ce46a6eff19c76ad964dcab5f5d50b02d`) downloads from the
index CEF publishes, unpacks to a cache root, and every shared library `libcef.so`
names is present on this machine. The `cef` / `cef-dll-sys` 158.0.0 crates build
against the version they pin (`cef_binary_158.0.6+g23f1736+chromium-158.0.8127.89`,
SHA-1 `ec558d6b418d5e31c8ee630f53c3983128d1cbe0`), which `cef-dll-sys` fetches and
verifies itself into `$CEF_PATH/<version>/<os>_<arch>`.

**Two traps, both real, both cheap once known:**

1. *CEF refuses every app struct until the client declares its API version.*
   `cef_execute_process` aborts with `CefApp_0_CToCpp called with invalid version
   -1` — not only for the application passed in, but for CEF's own default app when
   `None` is passed, which is what makes the message look like a broken
   distribution. It is not: CEF 158 configures its API version from the *first*
   call to `cef_api_hash(version, 0)`, and `cef_api_version()` answers `-1` until
   one has been made (`include/cef_api_hash.h`). One call with
   `CEF_API_VERSION_LAST` (`15800` for this distribution) before
   `cef_execute_process` is the whole fix, and the adapter must make it before
   anything else it does.
2. *`cef-dll-sys` does not link the C++ wrapper on Linux.* Its `build.rs` builds
   `libcef_dll_wrapper` for Windows and macOS and links it, and on Linux only
   emits `cargo::rustc-link-lib=dylib=cef`. The wrapper is not needed for the
   conversion (libcef carries its own), but a consumer that wants the C++ wrapper's
   helpers has to build and link it itself; an upstream patch is worth a PR.

**What the spike then proved, with the sandbox on** (`no_sandbox` left at 0, no
`--no-sandbox` and no `WEBKIT_DISABLE_SANDBOX`-style escape): CEF initialises; a
windowless (OSR) browser is created and loads a `data:` URL; `on_title_change`,
`on_address_change` and `on_loading_state_change` report the page's title, URL and
`finished`; `execute_java_script` plus `on_console_message` answers with the page's
own value; and `on_paint` delivers an 800×600 frame after `was_resized()` and
`invalidate(VIEW)`, which is the sequence an OSR view backend has to perform before
it may expect a frame. This runs on the machine's real X11/Wayland session, from a
process that called the CEF API on its main thread, with an external message pump
(`do_message_loop_work()`).

**What this does and does not settle.** M0-06 is startable: the recipe above is
the adapter's first twenty lines. It is still not finished, and this record does
not claim it is. What remains is the adapter crate itself
(`engine-chromium-cef`), the host's threading decision (CEF must own the thread
that initialised it, which the host's async serve loop does not currently give it),
keyboard and IME delivery to the page, video playback under OSR with this
distribution's codecs, and the end-to-end path that turns the events above into
`view.load-changed` / `view.title-changed` / `view.url-changed` messages. The
`--engines` placeholder that reports chromium available from an existing
`NAVIGISTO_CEF` directory (`host/crates/navigisto-host/tests/cli.rs`) stays as it
is until the adapter it is standing in for exists, because changing it without the
adapter would replace one guess with another.
