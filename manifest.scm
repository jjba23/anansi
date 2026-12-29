;; anansi
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The environment the tasks in maak.scm run in.
;;
;;   guix time-machine --channels=channels.scm -- shell -m manifest.scm
;;
;; It holds what the gate needs and what the tasks beside it need, and nothing
;; that would make the environment impossible to build on a machine that has no
;; display: GTK is here because the window compiles against it, and compiling it
;; needs the headers, not a display.  The CEF runtime is not here and never will
;; be -- it is fetched into a cache root instead (ADR-041), so the shell stays a
;; few hundred megabytes rather than a browser.  Each milestone that adds a
;; dependency adds it here, beside the task that first uses it, so this file
;; stays a description of what the tree actually builds against.
;;
;; Two of the entries come from the jointhefreeworld channel that channels.scm
;; pins rather than from (gnu): `sift' and `maak' are that channel's, and so is
;; `guile-veritas' -- the Guix copy of Veritas in (gnu packages guile-xyz) trails
;; the framework the suite is written against, and a test framework older than
;; the suite is a gate that cannot run it.
;;
;; `Cargo.lock' pins the Rust dependency graph; the toolchain is pinned here.
;; anansi is edition-2024 Rust, so the manifest names the plain `rust'
;; package and asks for the `cargo', `tools' and `rust-src' outputs the gate
;; calls (`cargo', `rustfmt' and `clippy').

(use-modules (guix packages)
             (gnu packages)
             (gnu)
             (gnu packages commencement)
             (gnu packages compression)
             (gnu packages cups)
             (gnu packages glib)
             (gnu packages gnome)
             (gnu packages gtk)
             (gnu packages guile)
             (gnu packages linux)
             (gnu packages networking)
             (gnu packages nss)
             (gnu packages pkg-config)
             (gnu packages rust)
             (gnu packages webkit)
             (gnu packages xorg)
             (gnu packages version-control)
             ((jointhefreeworld packages applications)
              #:select (maak sift))
             ((jointhefreeworld packages guile)
              #:select (guile-veritas)))

;; The pinned siblings (README.md, the roadmap, task M4-01; the sibling rules).
;; `lenkesamler' and `araneola' are checkout pins, not manifest inputs: the core
;; loads them from `siblings/checkouts/' at the tag named here, and `maak
;; siblings' is the check that this file, `guix.scm' and `flake.nix' agree with
;; `siblings/pins.scm'.  Keeping the datum here means a reader of the environment
;; sees which release the core is tested against without opening another file.
(define %sibling-pins
  '(("lenkesamler" . "v0.2.7")
    ("araneola" . "v0.2.20")))

(packages->manifest
 (list ;; The Rust toolchain the host crates are built with.  `cargo' is its own
       ;; output, so it is named rather than assumed.
       (list rust "out")
       (list rust "cargo")
       (list rust "tools")
       (list rust "rust-src")
       gcc-toolchain
       pkg-config

       ;; GTK 4, and this entry is why the pin matters: the window's crate is
       ;; `gtk4-rs` with its `v4_18` feature, so the tree needs GTK 4.18 or newer
       ;; -- development files included, since the build reads `gtk4.pc`.  The
       ;; pinned channel carries 4.22; a distribution's 4.16 is too old, and a
       ;; runtime library on its own is never enough.  `maak demo` builds the
       ;; window's binary too, so this is a requirement of the shell and not only
       ;; of `maak window` (README.md, the architecture).
       gtk

       ;; `gdk-pixbuf-2.0.pc' reaches `liblzma' through libtiff, and a shell
       ;; carries a package's `.pc' files only when the package is in it: `xz'
       ;; is what provides `liblzma.pc'.  The GTK stack does not propagate every
       ;; `.pc' its own `.pc' files require, so a missing one reaches the build as
       ;; a `-sys' crate refusing to compile rather than as a missing GTK.
       xz

       ;; `libcef.so' names NSS, NSPR, CUPS, udev, ATK, AT-SPI, D-Bus and ALSA
       ;; among its DT_NEEDED entries, and GNU ld has to resolve those symbols
       ;; while linking the Chromium adapter.  These are not the CEF runtime
       ;; (which stays in the cache root, ADR-041): they are the system libraries
       ;; libcef itself links, and their `.pc' files let `maak build-chromium'
       ;; and `maak cef' pass every directory through `-rpath-link',
       ;; LIBRARY_PATH and LD_LIBRARY_PATH (issue #52).  Without them the
       ;; documented Guix shell links libcef.so only by accident.
       nspr
       nss
       cups-minimal
       eudev
       at-spi2-core
       dbus
       alsa-lib

       ;; WebKitGTK 6.0, the second engine (M9, ADR-064).  Optional in the
       ;; strongest sense this file has: the adapter's `webkit-runtime' feature
       ;; is off by default, so nothing the gate runs needs either of these --
       ;; only `maak webkit', `maak webkit-probe' and `maak conformance-webkit'
       ;; do, and `maak conformance-webkit' prints a named skip on a machine
       ;; whose pkg-config finds no `webkitgtk-6.0.pc'.  Unlike CEF, which is a
       ;; pinned 340 MB runtime fetched into a cache of its own (ADR-041), these
       ;; are a distribution's library: there is a package name to write down.
       ;;
       ;; `libsoup' is here beside `webkitgtk' for the reason `xz' is here beside
       ;; `gtk': `webkitgtk-6.0.pc' requires `libsoup-3.0.pc', a shell carries a
       ;; package's `.pc' files only when the package is in it, and this pin's
       ;; `libsoup' is 3.x.
       webkitgtk
       libsoup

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

       ;; The windowed test starts a private Xvfb, so the gate can draw a real
       ;; window on a machine with no desktop.  Without this entry the test
       ;; names its skip; with it the which-key regression test runs in the
       ;; pinned gate.
       xorg-server

       ;; `libXtst' is what the windowed test loads at run time to inject key,
       ;; pointer and wheel events into the real window (M7-04's X11 IME check
       ;; uses a dead key through it too).  The library is not in the shell's
       ;; profile through Xvfb alone, and a test that cannot load it names its
       ;; skip; with it the X11 input and composition checks run in the gate.
       libxtst

       ;; What the tasks shell out to.
       coreutils
       git
       grep
       findutils))
