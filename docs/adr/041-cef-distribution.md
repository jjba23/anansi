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
