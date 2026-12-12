;; anansi -- a browser you operate, not one you point at
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The checkout as a package, for the one thing a developer does with it:
;;
;;   guix time-machine --channels=channels.scm -- shell -D -f guix.scm
;;
;; `-D' is "development inputs only", and that is the use this file is here for:
;; the shell gets `pkg-config', GTK 4 and the Guile the core runs on, so `cargo'
;; and `maak' find what they need without a second copy of manifest.scm's list.
;; The `build' half is written to be honest rather than finished -- installing
;; the three binaries and the core is not a planned layout yet, and M8-01 owns
;; the release package -- so treat `guix build -f guix.scm' as the beginning of
;; that work and not as a supported install today.
;;
;; Two things this file must not do: fetch CEF (it is a pinned 340 MB runtime the
;; crate downloads into a cache of its own, ADR-041, and `#:features' never turns
;; it on here), and disable the sandbox to make anything build.
;;
;; The `gtk' input is the reason the pin in channels.scm matters: the window's
;; crate is `gtk4-rs' with its `v4_18' feature, so it needs GTK 4.18 or newer with
;; development files, and the pinned Guix carries 4.22.  A distribution whose GTK
;; is older cannot build this package whatever else is installed.

(use-modules (guix packages)
             (guix gexp)
             (guix git-download)
             (guix import crate)
             (guix build-system cargo)
             ((guix licenses)
              #:prefix license:)
             (gnu packages gtk)
             (gnu packages guile)
             (gnu packages pkg-config))

;; The pinned siblings (README.org, Section 11, task M4-01; Section 18).
;; `lenkesamler' and `araneola' are consumed from a checkout at these tags, not
;; vendored; `siblings/pins.scm' is the truth, `maak siblings' compares the two,
;; and this define is what makes the pins visible here rather than only in a
;; comment.  They are not inputs of the package: the core loads them from the
;; checkout a developer pinned, and M8-01 decides how a release ships them.
(define %sibling-pins
  '(("lenkesamler" . "v0.2.7")
    ("araneola" . "v0.2.20")))

(define %source-dir
  (dirname (current-filename)))

(define-public anansi
  (package
    (name "anansi")
    (version "0.10.0")
    (source
     (local-file %source-dir
                 #:recursive? #t
                 #:select? (git-predicate %source-dir)))
    (build-system cargo-build-system)
    (arguments
     '(#:cargo-package-crates '()
       #:install-source? #f
       ;; The suite is not the package's test: `cargo test --workspace' starts
       ;; real processes, wants a display for the window's checks (they skip
       ;; without one, but slowly), and needs a Guile with guile-json on a load
       ;; path the build sandbox does not set up.  `maak ci' is the gate that
       ;; runs it, and it runs it where those things exist.
       #:tests? #f
       #:phases
       (modify-phases %standard-phases
         (replace 'install
           (lambda* (#:key outputs #:allow-other-keys)
             (let ((out (assoc-ref outputs "out")))
               ;; The launcher starts the host and the window as siblings, so
               ;; the three travel together: a launcher without them refuses the
               ;; session with a sentence (ADR-043).
               (for-each (lambda (binary)
                           (install-file (string-append "target/release/" binary)
                                         (string-append out "/bin")))
                         '("anansi" "anansi-host" "anansi-window"))
               (copy-recursively "core/anansi"
                                 (string-append out "/share/guile/site/3.0/anansi"))
               (install-file "README.org" (string-append out "/share/doc/anansi"))
               (install-file "LICENSE" (string-append out "/share/doc/anansi"))))))))
    (native-inputs (list pkg-config))
    (inputs
     (append
      (cargo-inputs-from-lockfile "Cargo.lock")
      ;; gtk is the window and the chrome crate; guile-3.0 and guile-json are
      ;; what the core is: the launcher runs `guile' and the core loads `(json)'.
      (list gtk guile-3.0 guile-json-4)))
    (home-page "https://github.com/jjba23/anansi")
    (synopsis "A keyboard-driven, hackable browser that lets a real engine render")
    (description
     "anansi puts a real rendering engine behind an Emacs-shaped command loop:
Chromium renders the page, and Guile Scheme owns everything a user can change --
buffers, windows, tabs, commands, keys, history, bookmarks and the session
itself.  The core is Guile, the host and the engine adapters are Rust, and the
two speak a JSON protocol over a unix socket; a missing engine is a runtime error
with a reason, never emulated.")
    (license license:expat)))

anansi
