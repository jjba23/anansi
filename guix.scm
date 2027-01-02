;; anansi -- a browser you operate, not one you point at
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The checkout as a package (M8-01).  Two things a person does with this file:
;;
;;   guix time-machine --channels=channels.scm -- shell -D -f guix.scm
;;   guix build -f guix.scm            # the package; `maak guix-package' smokes it
;;
;; `-D' is "development inputs only": that shell has `pkg-config', GTK 4 and the
;; Guile the core runs on, so `cargo' and `maak' find what they need without a
;; second copy of manifest.scm's list.  `build' is the release package, and
;; `maak guix-package' builds it and then runs the installed launcher -- see
;; "Installing the package" below for what a store path holds.
;;
;; The Chromium adapter is compiled in too (M8-06, issue #43, ADR-088): the
;; pinned CEF distribution is a package of its own -- `cef.scm' -- so this file
;; takes it as an input rather than fetching anything, sets `CEF_PATH' to it for
;; the build, installs its resources beside the binaries and names it in the
;; wrapper as `ANANSI_CEF'.  An installed `anansi --engines' therefore answers
;; chromium available out of the store, with no cache and no network.
;;
;; Two things this file must not do: fetch CEF over the network outside that
;; pinned package (ADR-041), and disable the sandbox to make anything build.
;;
;; WebKitGTK 6.0 is the other engine (M9, ADR-064) and it is not CEF: it is a
;; distribution's library, so it is an input of this package -- `webkitgtk',
;; with `libsoup' beside it because `webkitgtk-6.0.pc' requires
;; `libsoup-3.0.pc' -- and the adapter that drives it is compiled in by
;; `#:cargo-build-flags' below.  Nothing about it is downloaded, and it stays
;; optional in the tree's own sense: the feature is off by default, so `maak ci'
;; needs neither input and `maak conformance-webkit' prints a named skip where
;; pkg-config finds no `webkitgtk-6.0.pc'.
;;
;; The `gtk' input is the reason the pin in channels.scm matters: the window's
;; crate is `gtk4-rs' with its `v4_18' feature, so it needs GTK 4.18 or newer with
;; development files, and the pinned Guix carries 4.22.  A distribution whose GTK
;; is older cannot build this package whatever else is installed.
;;
;; # Installing the package
;;
;; Three binaries, one Guile tree, one desktop entry:
;;
;;   bin/anansi  bin/anansi-host  bin/anansi-window
;;   share/guile/site/3.0/anansi/   the core, as `(anansi ...)' modules
;;   share/guile/site/3.0/config/   the configuration vocabulary the core imports
;;   lib/guile/3.0/site-ccache/     the same modules compiled ahead of time (M8-01)
;;   share/applications/anansi.desktop, share/icons/hicolor/256x256/apps/anansi.png
;;   share/metainfo/anansi.metainfo.xml   AppStream metadata for catalogs
;;   share/doc/anansi/README.md, LICENSE, manual.md
;;
;; The launcher is *wrapped*: `ANANSI_CORE_DIR' names the store's core,
;; `ANANSI_GUILE' the store's interpreter, and `GUILE_LOAD_PATH' carries the site
;; directory (so `(config key-specs)' resolves beside `(anansi ...)') plus the
;; four's own `(json)'.  Without those three, an installed `anansi' would look
;; for `core' in the current directory -- which is exactly what the checkout
;; expects and an install must not.

(use-modules (guix packages)
             (guix gexp)
             (guix git-download)
             (guix import crate)
             (guix build-system cargo)
             ((guix licenses)
              #:prefix license:)
             (gnu packages bash)
             (gnu packages gnome)
             (gnu packages gtk)
             (gnu packages guile)
             (gnu packages pkg-config)
             (gnu packages sqlite)
             (gnu packages webkit))

;; The pinned siblings (README.md, the roadmap, task M4-01; the sibling rules).
;; `lenkesamler' and `araneola' are consumed from a checkout at these tags, not
;; vendored; `siblings/pins.scm' is the truth, `maak siblings' compares the two,
;; and this define is what makes the pins visible here rather than only in a
;; comment.  They are not inputs of the package: the core carries the two
;; wrappers it needs under `(anansi internal ...)' and loads the siblings only
;; where a checkout has them.
(define %sibling-pins
  '(("lenkesamler" . "v0.2.7")
    ("araneola" . "v0.2.20")))

(define %source-dir
  (dirname (current-filename)))

;; The pinned CEF runtime (M8-06, issue #43, ADR-088): `cef.scm' beside this
;; file is its recipe, so the distribution can be built on its own
;; (`guix build -f cef.scm') without building a browser, and this file takes the
;; package it defines as an input.  Loading it here rather than importing a
;; module is what keeps a package file a package file; `%cef-version' and
;; `%cef-platform' are its, and the install phase below reads them so the layout
;; is described in one place.
(load (string-append %source-dir "/cef.scm"))

(define-public anansi
  (package
    (name "anansi")
    (version "1.1.47")
    (source
     (local-file %source-dir
                 #:recursive? #t
                 #:select? (git-predicate %source-dir)))
    (build-system cargo-build-system)
    (arguments
     (list
       ;; `cargo-package-crates' is left at its default (no crate of the
       ;; workspace is packaged as a store item of its own): `install-source?'
       ;; is #f below, and a value written out here has to be the *quoted* empty
       ;; list -- `'()` as a value is the empty list, which the builder receives
       ;; as `()' and refuses to read as an expression.
       #:install-source? #f
       ;; The WebKit adapter (M9, ADR-064) is compiled in by a feature rather
       ;; than by a default, exactly as it is in `default.nix': `maak ci' and
       ;; every build without the flag need no WebKitGTK, and the packaged
       ;; launcher is the program a person installs, so the package turns its
       ;; engine on.  `cargo-build-system' hands these flags to `cargo build',
       ;; whose own default is `--release' alone.
       ;;
       ;; The Chromium adapter is compiled in the same way (M8-06, ADR-088):
       ;; `cef-runtime' is off by default in the workspace, so `maak ci' needs
       ;; no runtime, and on in the package, whose `anansi-cef' input is the
       ;; pinned distribution the feature links.  Both engines, one flags line.
       ;;
       ;; `--locked' is deliberately not among them, although every cargo call
       ;; this tree makes elsewhere passes it: the build system's configure
       ;; phase deletes `Cargo.lock' and lets cargo write one from the vendored
       ;; crates the `cargo-inputs' pin, so `--locked' here would fail the build
       ;; with "cannot create the lock file ... because --locked was passed".
       ;; The flags are passed to `sexp->gexp' by the build system, so they are
       ;; a *quoted* list: a plain one would be read as a procedure call with
       ;; "--release" as its operator.
       #:cargo-build-flags ''("--release"
                              "--features"
                              "anansi-host/webkit-runtime,anansi-host/cef-runtime")
       ;; The suite is not the package's test: `cargo test --workspace' starts
       ;; real processes, wants a display for the window's checks (they skip
       ;; without one, but slowly), and needs a Guile with guile-json on a load
       ;; path the build sandbox does not set up.  `maak ci' is the gate that
       ;; runs it, and it runs it where those things exist.
       #:tests? #f
       #:phases
       #~(modify-phases %standard-phases
         ;; `cef-dll-sys' resolves `<CEF_PATH>/<cef-version>/cef_linux_x86_64' and
         ;; reads its `archive.json' before it links anything; pointed at the
         ;; store's `anansi-cef' that is a hit, and the build fetches nothing
         ;; (ADR-088).  It is set for the build only: the installed program finds
         ;; the same path through the wrapper's ANANSI_CEF.
         (add-before 'build 'name-the-cef-distribution
           (lambda _
             (setenv "CEF_PATH" #$(this-package-input "anansi-cef"))
             #t))
         (replace 'install
           (lambda* (#:key inputs outputs #:allow-other-keys)
             (let* ((out (assoc-ref outputs "out"))
                    ;; Guile's site directory: the install phase puts the core
                    ;; and the configuration vocabulary under it and the wrapper
                    ;; points ANANSI_CORE_DIR and GUILE_LOAD_PATH there.
                    (site (string-append out "/share/guile/site/3.0"))
                    (bin (string-append out "/bin"))
                    (launcher (string-append bin "/anansi"))
                    ;; The `anansi-cef' input: the pinned CEF distribution
                    ;; (ADR-088), the root the wrapper names and the platform
                    ;; directory whose resources CEF reads beside the binary.
                    (cef (assoc-ref inputs "anansi-cef"))
                    (cef-platform (string-append cef "/" #$%cef-version "/"
                                                 #$%cef-platform)))
               ;; The launcher starts the host and the window as siblings, so
               ;; the three travel together: a launcher without them refuses the
               ;; session with a sentence (ADR-043).
               (for-each (lambda (binary)
                           (install-file (string-append "target/release/" binary)
                                         bin))
                         '("anansi" "anansi-host" "anansi-window"))
               ;; The core (`(anansi ...)'), the configuration vocabulary it
               ;; imports (`(config key-specs)'), and the pages it renders: all
               ;; of it is Scheme read from a load path, so it is one tree.
               (copy-recursively "core/anansi" (string-append site "/anansi"))
               (mkdir-p (string-append site "/config"))
               (for-each (lambda (module)
                           (install-file module (string-append site "/config")))
                         '("config/key-specs.scm" "config/budgets.scm"))
               ;; The sibling pins are a file the core reads at run time, for
               ;; `anansi --version' (M4-01, M8-01): a packaged run has no
               ;; checkout, so the site directory carries it too.
               (mkdir-p (string-append site "/siblings"))
               (install-file "siblings/pins.scm" (string-append site "/siblings"))
               (install-file "resources/anansi.desktop"
                             (string-append out "/share/applications"))
               ;; The icon is a PNG in the hicolor theme: `Icon=anansi' in the
               ;; desktop entry is resolved by icon lookups that expect png or
               ;; svg, and the README's JPEG is not a theme icon.
               (install-file "resources/anansi.png"
                             (string-append out
                                            "/share/icons/hicolor/256x256/apps"))
               ;; AppStream metadata (M8-01): a software catalog describes the
               ;; browser from `share/metainfo' without reading this recipe.
               (install-file "resources/anansi.metainfo.xml"
                             (string-append out "/share/metainfo"))
               (install-file "README.md" (string-append out "/share/doc/anansi"))
               (install-file "LICENSE" (string-append out "/share/doc/anansi"))
               (install-file "docs/manual.md" (string-append out "/share/doc/anansi"))
               ;; Chromium's resources, beside the three binaries: CEF resolves
               ;; its .pak files, icudtl.dat and the locales from the
               ;; executable's own directory (the adapter leaves CEF's
               ;; resources_dir_path empty), and `cef-dll-sys' copied them into
               ;; target/release before this phase ran.
               ;;
               ;; They are links into the `anansi-cef' store path rather than
               ;; copies: libcef.so is 1.4 GB, the binaries' RUNPATH already
               ;; names that directory (so the loader reads the library from
               ;; there and not from here), and a second copy in this store path
               ;; would be 340 MB of resources duplicated for nothing.
               ;;
               ;; The distribution's own `libvulkan.so.1' and
               ;; `libvk_swiftshader.so' are deliberately *not* linked here: they
               ;; are the one part of the runtime whose dependencies (`libgcc_s',
               ;; the loader) are not in the store path's RUNPATH, so `ld' would
               ;; refuse them in `validate-runpath' -- and nothing this tree does
               ;; loads them: the browser runs without Vulkan or SwiftShader, as
               ;; the conformance suite has proved since M6-01.
               (for-each
                (lambda (name)
                  (symlink (string-append cef-platform "/" name)
                           (string-append bin "/" name)))
                '("locales" "chrome_100_percent.pak" "chrome_200_percent.pak"
                  "resources.pak" "icudtl.dat" "v8_context_snapshot.bin"
                  "chrome-sandbox" "vk_swiftshader_icd.json" "libcef.so"))
               ;; The wrapper: where the core is, which interpreter runs it, and
               ;; what that interpreter has to have on its load path.  `guile'
               ;; and `guile-json' are inputs, so a store path is complete on its
               ;; own -- a wrapper that read them from a profile would depend on
               ;; a profile this package does not own.
               ;;
               ;; Written out rather than `wrap-program': that helper prefixes and
               ;; suffixes a variable's value, and ANANSI_CORE_DIR and
               ;; ANANSI_GUILE are *set* -- a launcher that appended the store's
               ;; core to a user's ANANSI_CORE_DIR would run the wrong one.
               (let ((guile (assoc-ref inputs "guile"))
                     (json (assoc-ref inputs "guile-json"))
                     (bash (assoc-ref inputs "bash-minimal"))
                     (real (string-append bin "/anansi.real")))
                 (rename-file launcher real)
                 (call-with-output-file launcher
                   (lambda (port)
                     (format port "#!~a/bin/bash~%" bash)
                     (format port "export ANANSI_CORE_DIR='~a/anansi'~%" site)
                     (format port "export ANANSI_GUILE='~a/bin/guile'~%" guile)
                     ;; The pinned CEF distribution, named for the host the
                     ;; launcher starts: `anansi --engines' and `--doctor' read
                     ;; ANANSI_CEF, so an installed anansi answers Chromium
                     ;; available from the store it came from, with no
                     ;; ~/.cache/anansi/cef and no network (ADR-088).  Set
                     ;; rather than prefixed, for the reason ANANSI_CORE_DIR is:
                     ;; the package is complete on its own.
                     (format port "export ANANSI_CEF='~a'~%" cef)
                     (format port
                             "export GUILE_LOAD_PATH='~a:~a/share/guile/site/3.0:~a/share/guile/site/3.0'${GUILE_LOAD_PATH:+:$GUILE_LOAD_PATH}~%"
                             site guile json)
                     (format port
                             "export GUILE_LOAD_COMPILED_PATH='~a/lib/guile/3.0/site-ccache:~a/lib/guile/3.0/site-ccache:~a/lib/guile/3.0/site-ccache'${GUILE_LOAD_COMPILED_PATH:+:$GUILE_LOAD_COMPILED_PATH}~%"
                             out guile json)
                     (format port "exec '~a' \"$@\"~%" real)))
                 (chmod launcher #o755)))))
         ;; Compile the core ahead of time into `$out/lib/guile/3.0/site-ccache`
         ;; (M8-01): the wrapper already names that directory in
         ;; GUILE_LOAD_COMPILED_PATH, so an installed anansi loads compiled
         ;; modules instead of reading and expanding the Scheme sources on every
         ;; start.  `scripts/compile-core.sh' holds the rule both package recipes
         ;; share: a file that opens a `define-module' form is compiled, and a
         ;; data file like `config/budgets.scm' is not.
         (add-after 'install 'compile-core
           (lambda* (#:key inputs outputs #:allow-other-keys)
             (let* ((out (assoc-ref outputs "out"))
                    (site (string-append out "/share/guile/site/3.0"))
                    (ccache (string-append out "/lib/guile/3.0/site-ccache"))
                    (guile (assoc-ref inputs "guile"))
                    (json (assoc-ref inputs "guile-json"))
                    (bash (assoc-ref inputs "bash-minimal")))
               (invoke (string-append bash "/bin/bash")
                       "scripts/compile-core.sh"
                       site
                       ccache
                       (string-append guile "/bin/guild")
                       (string-append json "/share/guile/site/3.0"))))))))
    (native-inputs (list pkg-config))
    (inputs
     (append
      (cargo-inputs-from-lockfile "Cargo.lock")
      ;; gtk is the window and the chrome crate; guile-3.0 and guile-json are
      ;; what the core is: the launcher runs `guile' and the core loads `(json)'.
      ;; bash-minimal is what the wrapper script's shebang names.
      ;;
      ;; sqlite is the derived index (M4-03): `rusqlite' is built by Guix's
      ;; crate package against the system library rather than its bundled copy,
      ;; so the link step of the host's two binaries needs `-lsqlite3' and the
      ;; build fails with "cannot find -lsqlite3" without it.
      ;;
      ;; webkitgtk is the WebKitGTK 6.0 adapter (M9, ADR-064): the feature
      ;; `#:cargo-build-flags' names compiles the adapter in, and its build
      ;; script reads `webkitgtk-6.0.pc', so the development files are what the
      ;; host links.  libsoup is beside it because `webkitgtk-6.0.pc' requires
      ;; `libsoup-3.0.pc' and a build only sees the `.pc' files of the packages
      ;; that are inputs; this pin's `libsoup' is 3.x.  Neither is a download and
      ;; neither is the gate's: `cef-runtime' stays off here, as it always was.
      ;;
      ;; anansi-cef is the pinned CEF distribution (M8-06, ADR-088): the
      ;; `cef-runtime' feature `#:cargo-build-flags' names links the adapter,
      ;; and the package is fetched once by hash instead of into a checkout's
      ;; cache.  It is not a library this package links against at run time
      ;; through a search path: the wrapper names it as ANANSI_CEF and its
      ;; platform directory is in the binaries' RUNPATH.
      (list gtk guile-3.0 guile-json-4 bash-minimal sqlite webkitgtk libsoup
            anansi-cef)))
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
