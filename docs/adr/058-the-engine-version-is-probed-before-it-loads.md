# ADR-058 — The engine's version is read before its library is loaded

- Status: accepted
- Date: 2026-12-13
- Milestone: M6-03 (the engine version report)
- Related: ADR-041

## Context

M6-03 asks for three facts in one report: what CEF release this build pins,
which releases it will load, and what version each discovered distribution
states.  It also asks that an older engine be refused with a sentence rather
than tried.

The three facts are one policy because CEF is not ABI-stable across releases.
The bindings are generated for one API version (`15800` for CEF 158), and a
runtime with a different API version lays its structs out differently.

Loading it first and asking `cef_version_info` afterwards is therefore too late:
the crash happens inside the library, and the person sees an engine failure
where the truth was a stale cache directory.

A distribution can also arrive without its C++ headers.  A packaged runtime may
ship `libcef.so` and its resources and nothing else, and a missing
`include/cef_version.h` is not evidence about the library's age.  A rule that
refused every headerless distribution would refuse a working browser.

The environment contract already names the root in three ways: `ANANSI_CEF`
(this tree's name), `CEF_PATH` (the bindings' build script), and the standard
cache at `~/.cache/anansi/cef` that `maak cef-fetch` fills (ADR-041).

The version reader has to use the same order, or `--doctor` would probe a
different directory from the one the build used.

## Decision

**Read `include/cef_version.h`, below the same root the build uses, and decide
before loading anything.**

The adapter's `distribution` module searches at most three directories below the
root -- the `<root>/<version>/<os>_<arch>` layout `cef-dll-sys` writes -- and
reads two versions from the header: CEF's `CEF_VERSION` (the first three
numbers) and Chromium's version (after `+chromium-`, or from the
`CHROME_VERSION_*` parts).

It needs no browser, no display and no network, so `--doctor` and a startup
refusal ask the same function.

**The pin is a constant with a test, not a copy.**  `PINNED_VERSION` is
`158.0.6` and `PINNED_CHROMIUM_VERSION` is `158.0.8127.89`; a unit test reads
`Cargo.lock` and fails when the `cef` crate's version no longer carries that
pin.

A dependency bump therefore cannot leave the doctor naming a release the browser
does not run.

**The floor is the API family, not the pin.**  `MINIMUM_VERSION` is `158.0.0`.
CEF's API version is major-only, so every 158 release is the same struct family
and a patch release newer than the pin is allowed; a 157 distribution is a
different family and is refused.

Refusing anything but the exact pin would turn a working security patch into a
broken install.

**An old version is a sentence before a load; a missing header is not.**  A
distribution whose header states a version below the floor is refused by
`--doctor` (`supported: false`, with the versions and the floor) and by the host
before `bootstrap`, which exits non-zero with the same sentence.

Only a root the environment *names* (`ANANSI_CEF` or `CEF_PATH`) can trigger the
startup refusal: the standard cache is something a report may discover, not
proof that the library being loaded comes from it, and a stale cache must not
block a runtime shipped beside the binary.

A distribution with `libcef.so` but no header is reported as present with an
unknown version and is loaded.  A root with neither is absent, and its reason
names what would have to be there.

**One report, two commands.**  `--doctor` grows a `cef` object with `pinned`,
`chromium`, `minimum`, the probed `root`, and the `distribution` (path, version,
Chromium version, support, reason).

`--engines` carries the same version on the chromium row, and both build their
answer from `engines_with`, so the two cannot disagree about availability; a
test compares every row of both reports.

## Alternatives considered

- **Load the library, then read `cef_version_info`.**  It answers exactly, but
  only after the load that a mismatched version can crash.

  It also needs the display and the sandbox path to be correct before the
  question is answered.
- **Refuse every version but the pin.**  Simple and wrong: a CEF patch release
  keeps the API version and is the normal way a security fix arrives.
- **Trust `ANANSI_CEF` as proof of a distribution.**  A directory that exists is
  not an engine; the old `--engines` asked only that.

  Looking for the header or the library is what separates a configuration from a
  discovery.
- **Guess a version from the cache directory's name.**  A directory can be
  renamed, copied or shared; the header is the distribution's own statement.
- **Refuse a distribution without headers.**  It is a legitimate packaging
  shape, and the library is the engine.

  The report says the version is unknown instead of inventing one.
- **Put the floor in the packaging recipes only.**  A source checkout can point
  at any directory, so the check belongs where the root is read.

## Consequences

- A version mismatch is reported with `--doctor` and refused with a sentence
  before CEF is initialised; no sandbox escape hatch is involved.
- A distribution without `cef_version.h` is usable and honest about not knowing
  its version.  M8's packaging should ship the header when it can, so the report
  can name the runtime.
- The pin is one constant plus the lock-file test.  A `cef`/`cef-dll-sys` bump
  that forgets it fails the gate.
- The floor is a policy, not a measurement: it is the API version the bindings
  were generated for.  A future port that generates bindings against another
  release changes the constant and the ADR together.
- `--doctor` reads a header from the filesystem even when the adapter is compiled
  out, so a bug report from a browserless build can still name the cache it has.

## Amendment: what "available" means (v0.18.1)

The v0.18.0 report answered "is a distribution there?", which is not the
question a person asks.  The decision above is unchanged; the reading is
tighter, so the same words do not mean two different things:

- The report carries `named`, so "the environment named this root" is a field
  and not a second environment read.  `anansi-host` recomputes nothing.
- A *named* root that holds no distribution makes Chromium absent with the
  root's own sentence.  A directory is a configuration, not an engine.
- The named root is the only root that can drive a refusal.  A standard cache
  may be reported as a discovery, but the loader does not promise to open it,
  so it cannot make a bundled runtime absent.
- A root holding more than one unpacked release reports the newest *supported*
  one; an old directory beside a working engine is not a reason to refuse.
- WebKit and Servo are absent until their adapters exist, whatever their
  variables name.  This is invariant 6 applied to the table, not only to
  Chromium.
- `anansi --doctor` and `anansi --engines` forward to the host's flags.  The
  report stays in one process; the launcher owns the path to it.

v0.18.0 remains the tag that introduced the probe; this is a patch release.
