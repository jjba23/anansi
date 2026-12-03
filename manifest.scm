;;; navigisto -- the environment the browser's tasks run in
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; What a checkout needs: Guile for the browser, veritas for its tests,
;;; and Rust for the host.  guile-json is deliberately absent, because the
;;; browser reads and writes its own JSON rather than depending on a
;;; package an installation would have to get right before a page could be
;;; drawn.

(specifications->manifest
 (list "guile"
       "guile-veritas"
       "rust"
       "rust:cargo"
       ;; rustfmt and clippy are the `tools' output of the Rust
       ;; package, not outputs of their own: a `rust:rustfmt' output is
       ;; one the package has never had, and a manifest naming it is a
       ;; shell that does not load.
       "rust:tools"
       ;; The host's window is GTK 4, so a checkout builds against it:
       ;; gtk4 brings the headers, pango and cairo are what a page's text is
       ;; shaped with, and pkg-config is how the crates find all three.
       "gtk4"
       "pango"
       "cairo"
       "pkg-config"
       "git"
       ;; The formatter, linter and task runner the tree is written to
       ;; pass, pinned by the same channel the rest of this list is:
       ;; `maak fmt' and `maak lint' have to agree with the gate on which
       ;; sift they are, and `maak ci' is what the pipeline runs.
       "sift"
       "maak"))
