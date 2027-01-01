# ADR-112 — the engine pins are checked and upgraded by one script

- Status: accepted
- Date: 2027-01-01
- Milestone: the engine portfolio maintenance (after ADR-041, ADR-058, ADR-064 and ADR-082)
- Related: ADR-041 (the CEF distribution is pinned), ADR-058 (the engine version
  is probed before it loads), ADR-064 (the WebKit adapter), ADR-082 (the
  experimental Servo adapter), ADR-088 (the pinned CEF runtime is a package)

## Context

The three engines each name a version in several places, and the copies are in
different languages: CEF's release is in `cef.scm` (Guix), `cef.nix` (Nix,
including the SHA-256 in two spellings), the `cef`/`cef-dll-sys` crates in
`Cargo.lock` and the adapter's `PINNED_VERSION`/`PINNED_CHROMIUM_VERSION`/
`MINIMUM_VERSION` in Rust; Servo is an exact workspace pin, `SERVO_VERSION` in
the adapter and the lock; WebKit is the `webkit6` binding crate and its GTK 4
sibling.

Only CEF had a test (`the_pin_matches_the_library_the_bindings_hold`), and it
only read the lock against one constant.  A maintainer upgrading an engine had
to edit four files by hand, download and hash a 340 MB archive, convert the
digest into Guix's base32 and Nix's SRI base64, and hope the copies agreed after
the release.  That is exactly the kind of maintenance this tree's release ritual
exists to make mechanical.

## Decision

**One script checks every copy and one command upgrades them.**

`scripts/engine-pins.scm` owns both halves:

- `check` is offline and is a step of `maak ci` (`maak engines-check`).  It
  compares CEF's version, Chromium version, commit, SHA-1 and both SHA-256
  spellings (decoding the base32 and base64 itself), the `cef` crate
  requirement, the lock and the adapter's three constants; Servo's exact
  workspace pin, `SERVO_VERSION` and the lock; and `webkit6`/`gtk4` against the
  lock.
- `update` (`maak engines-update`) asks crates.io for the latest `cef`, `servo`
  and `webkit6`, takes the CEF release the newest `cef` crate pins from the CEF
  index, downloads the linux64 minimal archive (or uses the file
  `ANANSI_CEF_ARCHIVE` names) to compute its SHA-256, writes every copy
  (`cef.scm`, `cef.nix`, the adapter constants, the crate requirements and
  `SERVO_VERSION`), and runs `cargo update` so the rest of the Rust dependency
  graph moves to its latest compatible releases too.  A maintainer never edits
  an engine version by hand.

**The recipes derive what they can.**  `cef.scm`'s description and `cef.nix`'s
long description interpolate the version instead of repeating it, and the
adapter's tests use the constants instead of their own literal copy, so the
number lives in the pins and not in prose or test fixtures.

**This release's pins.**  CEF moves to `158.0.7` (Chromium `158.0.8127.108`,
commit `g8900448`), the `cef` and `cef-dll-sys` crates to `158.1.1+158.0.7`;
`libservo` stays on the latest published `0.9.0`; `webkit6` stays on the latest
`0.6.1` and `gtk4` on the `0.11` train, with the workspace's `Cargo.lock` moved
to the latest Rust 1.92-compatible releases.  WebKitGTK itself is a
distribution library and is still probed at run time (`--doctor` names the
version the library reports), so upgrading it means upgrading the system
package, not editing a pin.

## Alternatives

- **One generated data file read by Guile, Nix and Rust.**  The three recipes
  run in three languages with different build phases; generating them from one
  file still needs a generator and a check, and a Nix evaluation cannot read a
  Scheme datum without a converter.  Editing the copies from one script and
  checking them is smaller and keeps each recipe idiomatic.
- **A `cargo update` and a manual recipe edit.**  Rejected: the hand edit is
  exactly where the SHA-256 conversion and the four copies go wrong.
- **Checking only Cargo.lock.**  Rejected: a recipe that pins another
  distribution is a packaged browser that installs one engine and reports
  another, which is what ADR-088 exists to prevent.

## Consequences

`maak engines-update` is the one command for an engine bump, followed by
`maak cef-fetch` for a local cache and `maak ci` for the gate.  `maak ci` now
refuses a tree whose engine copies disagree before compiling anything, and the
checker is offline so it runs on every machine.

Adding an engine means adding its copies to the script and to `check`; the
updater is deliberately limited to the three shipped engines' version
locations, not a general file-rewriting tool.
