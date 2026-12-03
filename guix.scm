;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A Guix package definition a person can install with `guix package -f
;;; guix.scm', and the two packages a distribution would ship: the host,
;;; which is Rust, and the browser, which is Scheme and depends on it.
;;; They are two packages rather than one because the host is a build
;;; dependency of the Scheme side only in the sense that it is started, and
;;; a distribution that had to build Rust to draw a file would be a
;;; distribution whose browser needed a toolchain to read a README.

(use-modules (gnu packages)
             (gnu packages glib)
             (gnu packages gnome)
             (gnu packages gtk)
             (gnu packages guile)
             (gnu packages pkg-config)
             (guix build-system cargo)
             (guix build-system copy)
             (guix gexp)
             (guix git-download)
             (guix packages)
             ((guix licenses) #:prefix license:)
             (guix utils)
             (ice-9 regex)
             (ice-9 textual-ports))

(define %source-dir (dirname (current-filename)))

(define navigisto-version
  "0.2.0")

(define-public navigisto-host
  (package
    (name "navigisto-host")
    (version navigisto-version)
    (source (local-file %source-dir "navigisto-host-checkout"
                        #:recursive? #t))
    (build-system cargo-build-system)
    (arguments
     (list #:install-source? #f
           ;; The host's crates come from the registry, or from a vendor
           ;; directory a distribution fills with `cargo vendor' and passes
           ;; as #:cargo-vendor-dir: the window is a toolkit's, and a toolkit
           ;; is the one dependency this tree accepts.
           #:cargo-inputs '()
           #:phases
           ;; The workspace root carries the Cargo.toml, and the host's
           ;; own crate is in rust/: moving into rust/ is all a build
           ;; needs, and a phase that deleted a file it did not have was a
           ;; package that could never build.
           #~(modify-phases %standard-phases
               (add-after 'unpack 'chdir-rust
                 (lambda _
                   (chdir "rust"))))))
    ;; GTK is what a window is made of, and the host is what makes it: a
    ;; recipe that built the host without it would build a host with no
    ;; window, which is a browser that could only print pages.
    (inputs (list gtk pango cairo harfbuzz zlib))
    (native-inputs (list pkg-config))
    (synopsis "Socket, process, WebSocket and window host for navigisto")
    (description
     "A small host that spawns programs, speaks sockets and WebSockets and
paints the display list the browser hands it on a GTK 4 surface, spoken to
by the browser in JSON lines.  It knows nothing about pages and names no
engine: what a link is, where a line wraps and what a mode line says are
the browser's, in Scheme.")
    (home-page "https://github.com/jjba23/navigisto")
    (license license:expat)))

(define-public navigisto
  (package
    (name "navigisto")
    (version navigisto-version)
    (source (local-file %source-dir "navigisto-checkout"
                        #:recursive? #t))
    (build-system copy-build-system)
    (arguments
     (list #:install-plan
           #~'(("bin/navigisto" "bin/navigisto")
               ("scheme" "share/navigisto/scheme")
               ("doc/navigisto.1" "share/man/man1/navigisto.1")
               ("navigisto.desktop" "share/applications/navigisto.desktop")
               ("navigisto.metainfo.xml"
                "share/metainfo/navigisto.metainfo.xml"))
           #:phases
           ;; The script finds its prefix from the $0 it was started as,
           ;; so nothing is substituted here: a substitute that wrote a
           ;; temp file beside an installed script was a package that
           ;; could not build.
           #~(modify-phases %standard-phases
               (add-after 'install 'install-host
                 (lambda* (#:key outputs inputs #:allow-other-keys)
                   (let* ((out #$output)
                          (host (assoc-ref inputs "navigisto-host"))
                          (bin (string-append host "/bin/navigisto-host")))
                     (install-file bin
                                   (string-append out "/libexec/navigisto"))))))))
    ;; Guile is not a build input: the browser is the script that starts
    ;; it, so an installation that did not carry it would be a browser
    ;; that needed a program it had not installed.
    (propagated-inputs (list guile-3.0))
    (inputs (list navigisto-host))
    (synopsis "Emacs-like browser whose engine is a choice, not a fact")
    (description
     "A browser in GNU Guile, drawn in a GTK 4 window, that is Emacs-like in
its buffers, windows, keymaps, modes and minibuffer, and backend agnostic in
its engines: Chrome, Gecko, Ladybird and WebKit are drivers of one
page-reading browser rather than four browsers, because the browser reads
the page and draws it itself.")
    (home-page "https://github.com/jjba23/navigisto")
    (license license:expat)))

navigisto
