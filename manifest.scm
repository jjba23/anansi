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
       "rust:rustfmt"
       "rust:clippy"
       "git"
       ;; The formatter, linter and task runner the tree is written to
       ;; pass, pinned by the same channel the rest of this list is:
       ;; `maak fmt' and `maak lint' have to agree with the gate on which
       ;; sift they are, and `maak ci' is what the pipeline runs.
       "sift"
       "maak"))
