;; navigisto
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The environment the tasks in maak.scm run in.
;;
;;   guix time-machine --channels=channels.scm -- shell -m manifest.scm
;;
;; It holds what M0-01's gate needs and what the next tasks of M0 will need, and
;; nothing that would make the environment impossible to build on a machine that
;; has no display: the walking skeleton's host crate has no GTK, no CEF and no
;; engine dependency yet.  Each milestone that adds one adds it here, beside the
;; task that first uses it, so this file stays a description of what the tree
;; actually builds against.
;;
;; Two of the entries come from the jointhefreeworld channel that channels.scm
;; pins rather than from (gnu): `sift' and `maak' are that channel's, and so is
;; `guile-veritas' -- the Guix copy of Veritas in (gnu packages guile-xyz) trails
;; the framework the suite is written against, and a test framework older than
;; the suite is a gate that cannot run it.
;;
;; `Cargo.lock' pins the Rust dependency graph; the toolchain is pinned here.
;; navigisto is edition-2024 Rust, so the manifest names the plain `rust'
;; package and asks for the `cargo', `tools' and `rust-src' outputs the gate
;; calls (`cargo', `rustfmt' and `clippy').

(use-modules (guix packages)
             (gnu packages)
             (gnu)
             (gnu packages commencement)
             (gnu packages guile)
             (gnu packages networking)
             (gnu packages pkg-config)
             (gnu packages rust)
             (gnu packages version-control)
             ((jointhefreeworld packages applications)
              #:select (maak sift))
             ((jointhefreeworld packages guile)
              #:select (guile-veritas)))

(packages->manifest
 (list ;; The Rust toolchain the host crates are built with.  `cargo' is its own
       ;; output, so it is named rather than assumed.
       (list rust "out")
       (list rust "cargo")
       (list rust "tools")
       (list rust "rust-src")
       gcc-toolchain
       pkg-config

       ;; The Guile side: the interpreter, and the test framework with the two
       ;; libraries it loads with already propagated.  Those two are named here
       ;; by nobody on purpose: a manifest that pinned their package variables by
       ;; name would break when Guix renames one, and the framework already says
       ;; which versions it needs.
       guile-3.0
       guile-veritas

       ;; The gate's own tools, from the pinned channel beside this manifest.
       maak
       sift

       ;; `socat' is not a build dependency: it is what M0-02's done-when asks
       ;; for, a transcript of a real conversation over the IPC socket, written
       ;; by a test that runs `socat' against the host.  A machine without it
       ;; skips that one test with a named reason, so this entry is what makes
       ;; the pinned environment able to produce the transcript.
       socat

       ;; What the tasks shell out to.
       coreutils
       git
       grep
       findutils))
