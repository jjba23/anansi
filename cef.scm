;; anansi-cef -- the pinned CEF runtime, as a package (M8-06, issue #43)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Chromium ships with anansi (README.md, the engine portfolio), and the runtime it
;; ships is a pinned CEF distribution (ADR-041): one archive, one checksum, the
;; helper binaries and their resources.  Until v1.1.13 the only way to have it
;; was `maak cef-fetch', which filled a developer cache under ~/.cache/anansi/cef
;; and fetched over the network; this file is the package that carries it
;; instead, so an installed anansi finds its engine in the store and fetches
;; nothing at run time (ADR-088).
;;
;;   guix time-machine --channels=channels.scm -- build -f cef.scm
;;   nix build -f cef.nix            # the same package for Nix
;;
;; `guix.scm' and `default.nix' take this package as an input, compile the
;; Chromium adapter into the binaries (`anansi-host/cef-runtime') and export
;; `ANANSI_CEF' from the launcher's wrapper, so `anansi --engines' answers
;; chromium available from the installed tree -- `maak guix-package' and
;; `maak nix-package' ask it.
;;
;; # What the package holds, and why the layout is not the archive's
;;
;; The archive unpacks to one directory of CEF's *source* distribution: a
;; `Release/' directory with the shared library and its helper binaries, a
;; `Resources/' directory with the .pak files, the locales and icudtl.dat, and
;; the headers and CMake project the bindings compile against.  `cef-dll-sys'
;; 158.0.0 expects all of that gathered under
;;
;;   <root>/<cef-version>/cef_<os>_<arch>/
;;
;; which is what its own downloader writes (`download-cef' 3.0.1,
;; `extract_target_archive'), together with an `archive.json' that names the
;; archive's version and sha1 -- the file the build script reads to refuse a
;; distribution older than the bindings.  So this package does exactly those
;; moves and writes that file: a store path is a distribution `cef-dll-sys'
;; accepts without a network, and `anansi-host' discovers its version from
;; `include/cef_version.h' two directories below the root it is pointed at.
;;
;; The distribution's own `LICENSE.txt' (CEF is BSD-3-Clause) and `CREDITS.html'
;; travel under share/doc/anansi-cef: the licence is not ours to summarise.
;;
;; Two things this package deliberately does not do.  It does not disable the
;; sandbox to make anything load -- the sandbox stays CEF's own default, as
;; README.md's invariant 7 asks, and the smoke test in `maak guix-package'
;; drives a real page with it on.  And it ships Linux x86-64 only: the archive
;; is `linux64_minimal', and a macOS or Windows distribution is a different
;; archive this tree has no machine to smoke on (M10, M11).

(use-modules (guix packages)
             (guix gexp)
             (guix download)
             (guix build-system trivial)
             ((guix licenses)
              #:prefix license:)
             (gnu packages base)
             (gnu packages compression)
             (gnu packages cups)
             (gnu packages elf)
             (gnu packages gcc)
             (gnu packages gl)
             (gnu packages glib)
             (gnu packages gtk)
             (gnu packages linux)
             (gnu packages nss)
             (gnu packages xdisorg)
             (gnu packages xml)
             (gnu packages xorg))

;; The CEF release the `cef' and `cef-dll-sys' crates pin (ADR-041): the version
;; after the `+' in the crates' own version, which is the distribution their
;; build script fetches.  `anansi-engine-chromium-cef' states the same number as
;; `PINNED_VERSION' and `scripts/engine-pins.scm' checks every copy, so a bump of
;; the bindings disagrees with this file where a person sees it.
(define %cef-version "158.0.7")

;; The Chromium inside that CEF release, as its own `CEF_VERSION' spells it.
(define %cef-chromium "158.0.8127.108")

;; The commit the distribution was built from, which its file name carries.
(define %cef-commit "g8900448")

(define %cef-archive
  (string-append "cef_binary_" %cef-version "+" %cef-commit "+chromium-"
                 %cef-chromium "_linux64_minimal.tar.bz2"))

;; What the tarball unpacks to: the archive's name without `.tar.bz2'.
(define %cef-top
  (string-append "cef_binary_" %cef-version "+" %cef-commit "+chromium-"
                 %cef-chromium "_linux64_minimal"))

;; Where CEF publishes its releases.  Pinned by content hash below, so a
;; different file at the same URL is a failed build and not a new browser.
(define %cef-url
  (string-append "https://cef-builds.spotifycdn.com/" %cef-archive))

;; SHA-256 of that archive, in Guix's base32: the archive `maak cef-fetch' fills
;; its cache with.  `cef.nix' carries the same digest as a SRI hash, and
;; `scripts/engine-pins.scm' decodes both to check they are the same bytes.
(define %cef-sha256
  "118h71ig9zfi6bg2k888q9ls07hs44f8m407hv63w22x80f0s063")

;; SHA-1 of the same archive, which is the value CEF's own index publishes and
;; the one `cef-dll-sys' writes into `archive.json'.
(define %cef-sha1
  "8254a68ce46a6eff19c76ad964dcab5f5d50b02d")

;; The platform directory `cef-dll-sys' looks for under `<root>/<version>/': it
;; is `OsAndArch' of the target, `cef_' + os + '_' + arch.
(define %cef-platform "cef_linux_x86_64")

;; What `libcef.so' itself links: the browser's own stack, which the anansi
;; package does not link through any `-sys' crate.  `readelf -d libcef.so' names
;; these as DT_NEEDED (libasound, libatk-1.0, libatk-bridge-2.0, libatspi,
;; libcairo, libcups, libdbus-1, libexpat, libgbm, libgio/glib/gobject,
;; libnspr4, libnss3/nssutil3/smime3, libpango, libudev, libX11, libxcb,
;; libXcomposite, libXdamage, libXext, libXfixes, libxkbcommon, libXrandr).
;; `glib', `gio' and `gobject' arrive through at-spi2-core; everything else is
;; listed below, because the browser package's own link line names only what its
;; `-sys' crates ask for.
;;
;; `nss' keeps its libraries one directory deeper than everything else
;; (`lib/nss'), which is why the RUNPATH below names that directory explicitly:
;; a plain `lib' search path never finds `libnss3.so'.
;;
;; They are propagated, not merely inputs, because a consumer that links
;; `libcef.so' needs them twice over: at link time, where `ld' resolves the
;; symbols the vendor library names (Guix's linker sees only the libraries its
;; inputs name), and at run time, where the loader resolves the same DT_NEEDED
;; entries -- which is what the RUNPATH set on `libcef.so' below is for, since a
;; vendor binary carries none and an executable's RUNPATH does not apply to
;; another library's dependencies.
(define %cef-dependencies
  (list alsa-lib
        at-spi2-core
        cairo
        cups-minimal
        dbus
        eudev
        expat
        ;; `libcef.so' names `libgcc_s.so.1' and `ld-linux-x86-64.so.2' among its
        ;; NEEDED entries, so the GCC runtime's library output and glibc are here
        ;; too: without them the loader refuses the library, and Guix's
        ;; `validate-runpath' says so before it is ever loaded.
        (list gcc "lib")
        glibc
        libx11
        libxcb
        libxcomposite
        libxdamage
        libxext
        libxfixes
        libxkbcommon
        libxrandr
        mesa
        nspr
        nss
        pango))

(define-public anansi-cef
  (package
    (name "anansi-cef")
    (version %cef-version)
    (source
     (origin
       (method url-fetch)
       (uri %cef-url)
       (sha256 (base32 %cef-sha256))))
    (build-system trivial-build-system)
    (arguments
     (list #:modules '((guix build utils) (ice-9 ftw) (ice-9 format) (srfi srfi-1))
           #:builder
           #~(begin
               (use-modules (guix build utils)
                            (ice-9 format)
                            (ice-9 ftw)
                            (srfi srfi-1))
               (let* ((out #$output)
                      (source (assoc-ref %build-inputs "source"))
                      (tar (assoc-ref %build-inputs "tar"))
                      (bzip2 (assoc-ref %build-inputs "bzip2"))
                      ;; The archive unpacks *inside* the output, and every
                      ;; move below stays on that one filesystem: Guix builds in
                      ;; a temporary directory that is a different mount from
                      ;; /gnu/store, where a rename across the two is
                      ;; "Invalid cross-device link" -- and copying libcef.so is
                      ;; 1.4 GB of work for nothing.
                      (work (string-append out "/unpack"))
                      (top (string-append work "/" #$%cef-top))
                      (dist (string-append out "/" #$%cef-version
                                           "/" #$%cef-platform))
                      (doc (string-append out "/share/doc/anansi-cef")))
                 (mkdir-p work)
                 ;; A trivial build has no PATH of its own, so tar and bzip2 are
                 ;; called by their store paths rather than looked up.
                 (invoke (string-append tar "/bin/tar")
                         (string-append "--use-compress-program="
                                        bzip2 "/bin/bzip2")
                         "-xf" source "-C" work)
                 (mkdir-p dist)
                 ;; The runtime's own files and its resources move beside each
                 ;; other: `cef-dll-sys' copies the files in the directory into
                 ;; the target directory at build time (so a page's locales and
                 ;; .pak files sit beside the binary that runs it) and the
                 ;; bindings' CMake project reads the headers from it.  Moved,
                 ;; not copied: libcef.so is 1.4 GB.
                 (for-each
                  (lambda (directory)
                    (for-each
                     (lambda (entry)
                       (rename-file (string-append top "/" directory "/" entry)
                                    (string-append dist "/" entry)))
                     (scandir (string-append top "/" directory)
                              (lambda (name)
                                (not (member name '("." "..")))))))
                  '("Release" "Resources"))
                 (for-each
                  (lambda (entry)
                    (rename-file (string-append top "/" entry)
                                 (string-append dist "/" entry)))
                  '("CMakeLists.txt" "cmake" "include" "libcef_dll"
                    "CREDITS.html"))
                 ;; The file the bindings' build script refuses an old engine
                 ;; with: its `name' is the archive, and a version older than the
                 ;; crate's pin is a version mismatch rather than a build.
                 (call-with-output-file (string-append dist "/archive.json")
                   (lambda (port)
                     (format port "{\n  \"type\": \"minimal\",\n  \"name\": \"~a\",\n  \"sha1\": \"~a\"\n}\n"
                             #$%cef-archive #$%cef-sha1)))
                 ;; The licence and the credits, unsummarised.
                 (mkdir-p doc)
                 (install-file (string-append top "/LICENSE.txt") doc)
                 (install-file (string-append dist "/CREDITS.html") doc)
                 ;; `libcef.so' is a vendor binary with no RUNPATH, and Guix's
                 ;; `ld' uses DT_RUNPATH: an executable's RUNPATH does not apply
                 ;; to the dependencies of a library it loads, so the library
                 ;; has to name its own.  Every input's `lib' plus `$ORIGIN'
                 ;; (for libvulkan.so.1 and libvk_swiftshader.so, which sit
                 ;; beside it) is what the loader needs to resolve the DT_NEEDED
                 ;; entries above without an LD_LIBRARY_PATH.
                 (let* ((patchelf (assoc-ref %build-inputs "patchelf"))
                        (libraries
                         (append
                          (filter-map (lambda (entry)
                                        (let ((directory
                                               (string-append (cdr entry) "/lib")))
                                          (and (directory-exists? directory)
                                               directory)))
                                      %build-inputs)
                          ;; `nss' keeps `libnss3.so' in `lib/nss', one directory
                          ;; below every other library's `lib'.
                          (let ((nss (string-append
                                      (assoc-ref %build-inputs "nss") "/lib/nss")))
                            (if (directory-exists? nss) (list nss) '()))))
                        (rpath (format #f "~{~a~^:~}:$ORIGIN" libraries)))
                   (invoke (string-append patchelf "/bin/patchelf")
                           "--set-rpath" rpath
                           (string-append dist "/libcef.so")))
                 ;; What is left of the source archive (the Bazel files and the
                 ;; now-empty Release/ and Resources/) is not part of the
                 ;; distribution: the store path holds the runtime and nothing
                 ;; else.
                 (delete-file-recursively work)
                 #t))))
    (native-inputs (list tar bzip2 patchelf))
    (propagated-inputs %cef-dependencies)
    (home-page "https://bitbucket.org/chromiumembedded/cef")
    (synopsis "The pinned Chromium Embedded Framework runtime anansi ships")
    (description
     (string-append
      "The CEF distribution anansi's Chromium adapter is built against: the
libcef runtime, its helper binaries and resources, the locales, and the headers
and CMake project the bindings compile against, laid out under @file{<out>/"
      %cef-version
      "/cef_linux_x86_64} exactly as @code{cef-dll-sys} expects a
distribution to be.  It is a fixed-output package: the archive is named by URL and
pinned by SHA-256, so it is fetched once by the package manager and never by the
browser at run time (ADR-088)."))
    (license license:bsd-3)))

anansi-cef
