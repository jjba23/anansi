# ADR-096 — the macOS platform starts with the Library layout and the POSIX capabilities

- Status: accepted
- Date: 2026-12-28
- Milestone: M10-01 (macOS platform services)
- Related: ADR-021 (the core is OS-neutral), ADR-026 (the release ritual),
  ADR-041 (the CEF distribution), ADR-079 (the socket names its peer),
  ADR-088 (the pinned CEF runtime is a package)

## Context

The macOS crate has been a compile-checked stub since M8-02: it answers the
`Platform` trait with tier 2 and twelve reasons, and every capability the host
calls refuses.  M10 is the port that fills it in, and M10-01 is the platform
services half.

The first thing a macOS session needs is not a framework: it is the four
directories the host resolves at start-up, the private modes the socket
directory and socket carry, the two process calls the launcher makes (`exec` and
`stop_request`), and the local socket the REPL client and the host speak over.
All of those are POSIX calls macOS has, and the crate's `#![forbid(unsafe_code)]`
does not stop any of them.  What the crate *cannot* reach without FFI and
`unsafe` is the twelve services of the platform model: `NSPasteboard`,
`UserNotifications`, `CFBundleURLTypes`, `NSTextInputClient`, `NSMenu`,
`NSOpenPanel`, `CoreText`, `NSApp.effectiveAppearance`, `NSWorkspace`, the
packaging signing hook and `LOCAL_PEERCRED`.

The open question was what macOS's path rules should be.  Linux's are XDG; Apple
documents a different layout (`~/Library/Application Support`,
`~/Library/Caches`), and anansi is a macOS program on macOS.

## Decision

**macOS resolves its four directories in Apple's Library layout, and the first
platform slice implements only the POSIX capabilities; every macOS framework
service stays a named refusal.**

The path rules, in order:

| Directory | Override (used as given) | macOS rule |
| --- | --- | --- |
| config | `ANANSI_CONFIG_DIR` | `$HOME/Library/Application Support/anansi/config` |
| data | `ANANSI_DATA_DIR` | `$HOME/Library/Application Support/anansi/data` |
| cache | `ANANSI_CACHE_DIR` | `$HOME/Library/Caches/anansi` |
| runtime | `ANANSI_RUNTIME_DIR` | `std::env::temp_dir()/anansi-<pid>` (per run, owned) |

- The two Application Support directories are distinct siblings under
  `anansi/`, keeping the config/data split the Linux tier has rather than
  folding both into one directory.
- macOS has no `XDG_RUNTIME_DIR`, so the runtime directory has two rules instead
  of Linux's three; the per-process fallback is the run's own to remove, exactly
  as on Linux.
- A relative or empty override is `PathError::NotAbsolute` naming the variable,
  and a process with no `HOME` is `PathError::Missing` naming `HOME`; the
  refusals are the Linux tier's shape because they are the contract's.
- The POSIX capabilities answer: `make_private_directory`, `make_private_socket`,
  `is_socket`, `exec`, `stop_request`, `connect_local`, `bind_local` and
  `connect_local_stream`.
- `LOCAL_PEERCRED` is a `getsockopt` call through `libc` with `unsafe`, so the
  accepted stream carries no credentials and the listener claims no owner; the
  `peer-credentials` service row stays unavailable and `anansi-ipc` only refuses
  a mismatched peer when both sides report one (ADR-079).
- The crate keeps `#![forbid(unsafe_code)]` and carries no OS conditional, so
  `maak tiers` and `maak unit` compile and test it on the gate's Linux machine.

## Options rejected

- **XDG directories on macOS.**  It would make the macOS tier a guest in a
  layout the platform does not use; the four macOS rules are what the tier table
  promises.
- **Folding config and data into one Application Support directory.**  macOS
  apps commonly keep both in one folder, but anansi's `Paths` has four distinct
  kinds and the data directory holds files the config directory does not; two
  paths that are secretly one directory would make `create_paths`'s modes
  ambiguous.
- **FFI for the twelve framework services now.**  It needs `unsafe` and an ObjC
  boundary with no macOS runner to verify it; M10-01's first slice is the part
  that a Linux machine can compile and test honestly.
- **Shelling out to `pbcopy`, `osascript`, `open` and friends.**  The platform
  model forbids substituting a different service with different semantics, and a
  headless session would still have nothing to talk to.
- **Reading peer credentials through `libc`.**  It is one `getsockopt` away from
  working, but it is `unsafe` in a crate that forbids it; `LOCAL_PEERCRED` waits
  for M10 with the rest of the framework work.

## Consequences

`--doctor` on a macOS build now prints resolved directories (in the Library
layout) and the twelve unavailable services with their reasons; the host's path,
private-filesystem, process and transport calls no longer refuse on the macOS
crate.  The launcher's own runtime-directory rule still prefers
`ANANSI_RUNTIME_DIR` and `XDG_RUNTIME_DIR` before the temporary directory and
works unchanged on macOS.  What remains of M10 is M10-02's engines and window,
M10-03's chrome default and M10-04's bundle, signing and runner.
