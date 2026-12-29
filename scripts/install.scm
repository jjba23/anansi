;; anansi -- install a built checkout into a prefix, without a package manager
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>
;;
;; `guix.scm' and `default.nix' install the same tree into a store; this script
;; is the same layout for a machine with neither, from a checkout whose binaries
;; are already built (`maak install' builds them first).  It is what makes an
;; install reproducible on any Linux with Rust, Guile and GTK without a package
;; manager, and `maak install-smoke' installs through it into a temporary prefix
;; and runs the installed launcher so the layout cannot rot unseen.
;;
;; The layout is the recipes' layout:
;;
;;   bin/anansi                     the wrapped launcher (`anansi.real' beside it)
;;   bin/anansi-host bin/anansi-window
;;   share/guile/site/3.0/anansi/   the core, as `(anansi ...)' modules
;;   share/guile/site/3.0/config/   the configuration vocabulary the core imports
;;   share/guile/site/3.0/siblings/ the pinned siblings record
;;   lib/guile/3.0/site-ccache/     the core compiled ahead of time
;;   share/applications/anansi.desktop
;;   share/icons/hicolor/256x256/apps/anansi.png
;;   share/metainfo/anansi.metainfo.xml
;;   share/doc/anansi/README.md, LICENSE, manual.md
;;   bin/<CEF resource names>       links into the CEF distribution, when one is found
;;
;; Usage:
;;   scripts/install.scm [--prefix DIR] [--build-dir DIR] [--guile PATH]
;;                       [--cef-root DIR | --no-cef] [--no-compile]
;;
;;   --prefix DIR     where to install (default $HOME/.local; must be absolute)
;;   --destdir DIR    stage the install under DIR as the package managers do:
;;                    files land under DIR + prefix while the wrappers name
;;                    prefix, as a Debian or Void package build needs
;;   --build-dir DIR  where the built binaries are (default target/release)
;;   --guile PATH     the Guile 3 interpreter that can load `(json)'
;;                    (default $ANANSI_GUILE, else `guile' on PATH)
;;   --guild PATH     the guild compiler for the core's ahead-of-time cache
;;                    (default the `guild' beside --guile; Debian's is
;;                    `guild-3.0')
;;   --cef-root DIR   the CEF distribution root (default $ANANSI_CEF, else
;;                    $CEF_PATH, else ~/.cache/anansi/cef when it holds one)
;;   --no-cef         install no CEF resources and name no CEF root
;;   --no-compile     skip compiling the core into lib/guile/3.0/site-ccache
;;   --help           this text
;;
;; Exit status: 0 when installed, 1 when it refused with a sentence, 2 for an
;; unusable command line.

(use-modules (ice-9 format)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 regex)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-11)
             (srfi srfi-13))

;; ====== Refusing with a sentence ======

(define (refuse message . arguments)
  (format (current-error-port) "install: ~a~%" (apply format #f message arguments))
  (exit 1))

(define (usage-error message . arguments)
  (format (current-error-port) "install: ~a~%" (apply format #f message arguments))
  (format (current-error-port)
          (string-append
           "usage: scripts/install.scm [--prefix DIR] [--destdir DIR]\n"
           "                             [--build-dir DIR] [--guile PATH]\n"
           "                             [--guild PATH] [--cef-root DIR | --no-cef]\n"
           "                             [--no-compile]\n"))
  (exit 2))

;; ====== Where the tree is ======

(define %repo
  (canonicalize-path (string-append (dirname (current-filename)) "/..")))

(define (repo-path . parts)
  (apply path-join %repo parts))

(define (trim-trailing-slashes path)
  (let loop ((path path))
    (if (and (> (string-length path) 1) (string-suffix? "/" path))
      (loop (substring path 0 (- (string-length path) 1)))
      path)))

(define (path-join . parts)
  "Join PARTS with `/`, skipping empty parts and collapsing a trailing slash."
  (let loop ((parts (filter (lambda (part) (not (string-null? part))) parts))
             (acc #f))
    (cond
      [(null? parts) (or acc "")]
      [else
        (let ((part (car parts)))
          (loop (cdr parts)
                (if acc
                  (string-append (trim-trailing-slashes acc) "/" part)
                  part)))])))

;; ====== Filesystem helpers ======

(define (read-text path)
  "Return PATH's whole text, or #f when there is no such file."
  (and (file-exists? path)
    (call-with-input-file path get-string-all)))

(define (write-text! path text mode)
  "Write TEXT to PATH, mode MODE, atomically through a sibling .tmp file."
  (let ((temporary (string-append path ".tmp")))
    (call-with-output-file temporary
                           (lambda (port)
                             (set-port-encoding! port "UTF-8")
                             (display text port)))
    (chmod temporary mode)
    (rename-file temporary path)))

(define (mkdir-p path)
  (unless (file-exists? path)
    (let ((parent (dirname path)))
      (unless (string=? parent path)
        (mkdir-p parent)))
    (catch 'system-error
           (lambda () (mkdir path))
           (lambda args
             (unless (file-exists? path)
               (refuse "~a cannot be created: ~a" path
                       (if (>= (length args) 2)
                         (cadr args)
                         "the operating system refused it")))))))

(define (parent-directory path)
  "Return PATH without its last component."
  (let ((slash (string-index-right path #\/)))
    (if slash (substring path 0 slash) ".")))

(define (basename path)
  "Return PATH's last component."
  (let ((slash (string-index-right path #\/)))
    (if slash (substring path (+ slash 1)) path)))

;; ====== Running programs ======

(define (capture program . arguments)
  "Run PROGRAM with ARGUMENTS; return the exit status and its standard output.

The standard error goes to the terminal unchanged, so a failure's own sentence is
in front of the reader and not swallowed into a string."
  (let* ((port (apply open-pipe* OPEN_READ program arguments))
         (text (get-string-all port))
         (status (close-pipe port)))
    (values (status:exit-val status) text)))

(define (trimmed text)
  (string-trim-both (or text "")))

(define (run! program . arguments)
  "Run PROGRAM with ARGUMENTS and refuse with a sentence when it exits non-zero."
  (let ((status (apply system* program arguments)))
    (unless (eqv? status 0)
      (refuse "~a exited with status ~a" program status))
    status))

(define (shell-quote text)
  "Return TEXT quoted for a POSIX shell, with single quotes around it."
  (string-append "'" (string-join (string-split text #\') "'\\''") "'"))

(define (resolve-program program what)
  "Return PROGRAM as an absolute path, or refuse with a sentence naming WHAT."
  (cond
    [(string-contains program "/")
     (unless (file-exists? program)
       (refuse "~a (~a) does not exist" what program))
     program]
    [else
      (let-values (((status text)
                    (capture "sh" "-c" "command -v \"$1\" 2>/dev/null" "sh" program)))
        (let ((found (trimmed text)))
          (if (and (zero? status) (not (string-null? found)))
            found
            (refuse "~a ~a is not on PATH: name it with --guile or set ANANSI_GUILE"
                    what program))))]))

;; ====== The Guile the launcher will run ======

;; The chosen interpreter has to be one that can load `(json)': the core imports
;; it, and an installed launcher whose interpreter cannot load the core is a
;; launcher that fails on its first `--version'.  The check is the manual's own
;; question (`guile -c '(use-modules (json))''), asked once here.
(define (require-guile! guile)
  (let-values (((status _text)
                (capture guile "-c" "(use-modules (json))")))
    (unless (zero? status)
      (refuse (string-append
               "the Guile at ~a cannot load (json), which the core imports; "
               "install guile-json or name another interpreter with --guile or ANANSI_GUILE")
              guile))))

;; Where `(json)' lives, as the two paths a wrapper has to add: the source site
;; for GUILE_LOAD_PATH and the compiled cache for GUILE_LOAD_COMPILED_PATH.  A
;; build that carries guile-json in its own default load path answers with empty
;; strings for either, which is not an error: the wrapper simply adds nothing.
(define %json-sites-expression
  (string-append
   "(use-modules (ice-9 format) (srfi srfi-1))"
   " (let ((find-it (lambda (paths name)"
   " (find (lambda (dir) (file-exists? (string-append dir \"/\" name))) paths))))"
   " (format #t \"~a|~a\""
   " (or (find-it %load-path \"json.scm\") \"\")"
   " (or (find-it %load-compiled-path \"json.go\") \"\")))"))

(define (json-sites guile)
  (let-values (((status text)
                (capture guile "-c" %json-sites-expression)))
    (if (zero? status)
      (let ((parts (string-split (trimmed text) #\|)))
        (list (if (pair? parts) (car parts) "")
              (if (pair? (cdr parts)) (cadr parts) "")))
      (list "" ""))))

;; ====== The CEF distribution, when there is one ======

(define (default-cef-root)
  "The named CEF root, else the standard cache when it exists, else #f."
  (let ((named (or (getenv "ANANSI_CEF") (getenv "CEF_PATH")))
        (home (getenv "HOME")))
    (cond
      [(and named (not (string-null? named))) (trim-trailing-slashes named)]
      [(and home (file-exists? (path-join home ".cache/anansi/cef")))
       (path-join home ".cache/anansi/cef")]
      [else #f])))

(define (find-cef-platform root)
  "Return the directory holding ROOT's libcef.so, or #f when there is none."
  (if (and root (file-exists? root))
    (let-values (((status text)
                  (capture "sh" "-c"
                           "find \"$1\" -maxdepth 3 -name libcef.so -print -quit 2>/dev/null"
                           "sh" root)))
      (let ((found (trimmed text)))
        (if (and (zero? status) (not (string-null? found)))
          (parent-directory found)
          #f)))
    #f))

;; ====== The command line ======

(define (parse-arguments arguments)
  "Return an alist of the options, or exit 2 on a bad command line."
  (let loop ((rest arguments)
             (prefix #f)
             (destdir "")
             (build-dir "target/release")
             (guile (or (getenv "ANANSI_GUILE") "guile"))
             (guild #f)
             (cef-root 'default)
             (no-cef? #f)
             (no-compile? #f))
    (cond
      [(null? rest)
       (list (cons 'prefix (or prefix (default-prefix)))
             (cons 'destdir destdir)
             (cons 'build-dir build-dir)
             (cons 'guile guile)
             (cons 'guild guild)
             (cons 'cef-root (if no-cef? #f cef-root))
             (cons 'no-compile? no-compile?))]
      [else
        (let ((argument (car rest)))
          (cond
            [(or (string=? argument "--help") (string=? argument "-h"))
             (display-help)
             (exit 0)]
            [(string=? argument "--no-cef")
             (loop (cdr rest) prefix destdir build-dir guile guild cef-root #t no-compile?)]
            [(string=? argument "--no-compile")
             (loop (cdr rest) prefix destdir build-dir guile guild cef-root no-cef? #t)]
            [(string=? argument "--prefix")
             (when (null? (cdr rest)) (usage-error "--prefix needs a directory"))
             (loop (cddr rest) (cadr rest) destdir build-dir
                   guile guild cef-root no-cef? no-compile?)]
            [(string=? argument "--destdir")
             (when (null? (cdr rest)) (usage-error "--destdir needs a directory"))
             (loop (cddr rest) prefix (cadr rest) build-dir
                   guile guild cef-root no-cef? no-compile?)]
            [(string=? argument "--build-dir")
             (when (null? (cdr rest)) (usage-error "--build-dir needs a directory"))
             (loop (cddr rest) prefix destdir (cadr rest)
                   guile guild cef-root no-cef? no-compile?)]
            [(string=? argument "--guile")
             (when (null? (cdr rest)) (usage-error "--guile needs a program"))
             (loop (cddr rest) prefix destdir build-dir (cadr rest)
                   guild cef-root no-cef? no-compile?)]
            [(string=? argument "--guild")
             (when (null? (cdr rest)) (usage-error "--guild needs a program"))
             (loop (cddr rest) prefix destdir build-dir guile (cadr rest)
                   cef-root no-cef? no-compile?)]
            [(string=? argument "--cef-root")
             (when (null? (cdr rest)) (usage-error "--cef-root needs a directory"))
             (loop (cddr rest) prefix destdir build-dir guile guild
                   (cadr rest) no-cef? no-compile?)]
            [(string-prefix? "--prefix=" argument)
             (loop (cdr rest) (substring argument 9) destdir build-dir
                   guile guild cef-root no-cef? no-compile?)]
            [(string-prefix? "--destdir=" argument)
             (loop (cdr rest) prefix (substring argument 10) build-dir
                   guile guild cef-root no-cef? no-compile?)]
            [(string-prefix? "--build-dir=" argument)
             (loop (cdr rest) prefix destdir (substring argument 12)
                   guile guild cef-root no-cef? no-compile?)]
            [(string-prefix? "--guile=" argument)
             (loop (cdr rest) prefix destdir build-dir (substring argument 8)
                   guild cef-root no-cef? no-compile?)]
            [(string-prefix? "--guild=" argument)
             (loop (cdr rest) prefix destdir build-dir guile (substring argument 8)
                   cef-root no-cef? no-compile?)]
            [(string-prefix? "--cef-root=" argument)
             (loop (cdr rest) prefix destdir build-dir guile guild (substring argument 11)
                   no-cef? no-compile?)]
            [else (usage-error "unknown option ~s" argument)]))])))

(define (default-prefix)
  "The prefix an install without --prefix names: $HOME/.local."
  (let ((home (getenv "HOME")))
    (if (and home (not (string-null? home)))
      (path-join home ".local")
      (refuse "no --prefix was given and HOME is not set, so there is no default prefix"))))

(define (display-help)
  (display "usage: scripts/install.scm [--prefix DIR] [--destdir DIR]\n")
  (display "                            [--build-dir DIR] [--guile PATH] [--guild PATH]\n")
  (display "                            [--cef-root DIR | --no-cef] [--no-compile]\n\n")
  (display "  --prefix DIR     where to install (default $HOME/.local; must be absolute)\n")
  (display "  --destdir DIR    stage the install under DIR; files land under DIR+prefix\n")
  (display "                   while the wrappers name prefix, as package builds need\n")
  (display "  --build-dir DIR  where the built binaries are (default target/release)\n")
  (display "  --guile PATH     the Guile 3 interpreter that can load (json)\n")
  (display "                   (default ANANSI_GUILE, else guile on PATH)\n")
  (display "  --guild PATH     the guild compiler for the core's compiled cache\n")
  (display "                   (default the guild beside --guile)\n")
  (display "  --cef-root DIR   the CEF distribution root (default ANANSI_CEF, else\n")
  (display "                   CEF_PATH, else ~/.cache/anansi/cef when it holds one)\n")
  (display "  --no-cef         install no CEF resources and name no CEF root\n")
  (display "  --no-compile     skip compiling the core into lib/guile/3.0/site-ccache\n"))

;; ====== Installing ======

(define %cef-resources
  '("locales" "chrome_100_percent.pak" "chrome_200_percent.pak"
    "resources.pak" "icudtl.dat" "v8_context_snapshot.bin"
    "chrome-sandbox" "vk_swiftshader_icd.json" "libcef.so"))

(define (require-binary build-dir name)
  "Return the path of NAME under BUILD-DIR, refusing when it was not built."
  (let ((path (path-join build-dir name)))
    (unless (file-exists? path)
      (refuse (string-append
               "~a is not built: run `maak install' (which builds it), or "
               "`cargo build --release --workspace', and check --build-dir")
              path))
    path))

(define (child-wrapper-text prefix name cef-platform)
  "Return the wrapper `bin/NAME' for one of the launcher's sibling programs.

`anansi-host' and `anansi-window' are the real binaries renamed with a `.real'
suffix, because a binary built without a store RUNPATH needs the CEF directory
on `LD_LIBRARY_PATH' (the recipes' store builds patch a RUNPATH instead).  The
wrapper execs the real binary, so the process id the launcher supervises is
unchanged."
  (string-append
   "#!/bin/sh\n"
   "# anansi -- generated by scripts/install.scm\n"
   (if cef-platform
     (string-append "export LD_LIBRARY_PATH=" (shell-quote cef-platform)
                    "${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}\n")
     "")
   "exec " (shell-quote (path-join prefix "bin" (string-append name ".real")))
   " \"$@\"\n"))

(define (launcher-text prefix site ccache guile guile-site guile-ccache
                       json-load json-compiled cef-root cef-platform)
  "Return the wrapper script `bin/anansi' for an install under PREFIX."
  (let ((core-dir (path-join site "anansi"))
        (real (path-join prefix "bin/anansi.real")))
    (string-append
     "#!/bin/sh\n"
     "# anansi -- generated by scripts/install.scm; the same wrapper guix.scm and\n"
     "# default.nix write, with this prefix's paths in place of the store's.\n"
     "export ANANSI_CORE_DIR=" (shell-quote core-dir) "\n"
     "export ANANSI_GUILE=" (shell-quote guile) "\n"
     (if cef-root
       (string-append "export ANANSI_CEF=" (shell-quote cef-root) "\n")
       "")
     "export GUILE_LOAD_PATH="
     (shell-quote (string-join (remove string-null?
                                       (list site guile-site json-load)) ":"))
     "${GUILE_LOAD_PATH:+:$GUILE_LOAD_PATH}\n"
     "export GUILE_LOAD_COMPILED_PATH="
     (shell-quote (string-join (remove string-null?
                                       (list ccache guile-ccache json-compiled)) ":"))
     "${GUILE_LOAD_COMPILED_PATH:+:$GUILE_LOAD_COMPILED_PATH}\n"
     (if cef-platform
       (string-append
        "export LD_LIBRARY_PATH=" (shell-quote cef-platform)
        "${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}\n")
       "")
     "exec " (shell-quote real) " \"$@\"\n")))

(define (install options)
  (let* ((prefix (trim-trailing-slashes (assoc-ref options 'prefix)))
         (destdir (let ((given (trim-trailing-slashes
                                (or (assoc-ref options 'destdir) ""))))
                    (if (and (not (string-null? given))
                          (not (string-prefix? "/" given)))
                      (path-join (getcwd) given)
                      given)))
         (root (if (string-null? destdir) prefix (string-append destdir prefix)))
         (build-dir (assoc-ref options 'build-dir))
         (guile-program (assoc-ref options 'guile))
         (guild-program (assoc-ref options 'guild))
         (cef-option (assoc-ref options 'cef-root))
         (no-compile? (assoc-ref options 'no-compile?))
         (bin (path-join root "bin"))
         ;; The wrappers name the logical prefix, while the files land under
         ;; root: a package build stages into debian/<pkg> or a DESTDIR.
         (site (path-join prefix "share/guile/site/3.0"))
         (ccache (path-join prefix "lib/guile/3.0/site-ccache"))
         (site-root (path-join root "share/guile/site/3.0"))
         (ccache-root (path-join root "lib/guile/3.0/site-ccache")))
    (unless (string-prefix? "/" prefix)
      (refuse "the prefix ~a is not an absolute path" prefix))
    (unless (string-prefix? "/" build-dir)
      (set! build-dir (path-join (getcwd) build-dir)))
    ;; The three binaries travel together (ADR-043): a launcher without the
    ;; host and the window beside it refuses the session with a sentence.
    (let ((anansi (require-binary build-dir "anansi"))
          (host (require-binary build-dir "anansi-host"))
          (window (require-binary build-dir "anansi-window")))
      (let* ((guile (resolve-program guile-program "the Guile interpreter"))
             (json-sites (begin (require-guile! guile) (json-sites guile)))
             (json-load (car json-sites))
             (json-compiled (cadr json-sites))
             (bin-dir (parent-directory guile))
             (guile-site-candidate (path-join bin-dir "../share/guile/site/3.0"))
             (guile-ccache-candidate (path-join bin-dir "../lib/guile/3.0/site-ccache"))
             (guile-site (if (file-exists? guile-site-candidate) guile-site-candidate ""))
             (guile-ccache (if (file-exists? guile-ccache-candidate) guile-ccache-candidate ""))
             (cef-root (cond
                         [(eq? cef-option 'default) (default-cef-root)]
                         [else cef-option]))
             (cef-platform (and cef-root (find-cef-platform cef-root)))
             ;; The layout: the same directories the two package recipes create.
             (directories
              (list bin
                    (path-join site-root "anansi")
                    (path-join site-root "config")
                    (path-join site-root "siblings")
                    ccache-root
                    (path-join root "share/applications")
                    (path-join root "share/icons/hicolor/256x256/apps")
                    (path-join root "share/metainfo")
                    (path-join root "share/doc/anansi"))))
        (when (and cef-root (not cef-platform))
          (format (current-error-port)
                  "install: ~a holds no libcef.so, so no CEF resources are installed~%"
                  cef-root))
        (for-each mkdir-p directories)
        ;; The core tree is replaced rather than overlaid so a removed module
        ;; does not linger in an old install.
        (for-each (lambda (stale)
                    (when (file-exists? stale)
                      (run! "rm" "-rf" stale)))
                  (list (path-join site-root "anansi")
                        (path-join site-root "config")
                        (path-join site-root "siblings")))
        (unless no-compile?
          (when (file-exists? ccache-root)
            (run! "rm" "-rf" ccache-root))
          (mkdir-p ccache-root))
        (for-each mkdir-p
                  (list (path-join site-root "anansi") (path-join site-root "config")
                        (path-join site-root "siblings")))
        (run! "cp" "-R" (repo-path "core/anansi/.") (path-join site-root "anansi"))
        (run! "install" "-m644" (repo-path "config/key-specs.scm")
              (path-join site-root "config/key-specs.scm"))
        (run! "install" "-m644" (repo-path "config/budgets.scm")
              (path-join site-root "config/budgets.scm"))
        (run! "install" "-m644" (repo-path "siblings/pins.scm")
              (path-join site-root "siblings/pins.scm"))
        ;; The three binaries, renamed so each wrapper can take the name the
        ;; launcher looks for; the host and the window stay beside it.
        (run! "install" "-m755" anansi (path-join bin "anansi.real"))
        (run! "install" "-m755" host (path-join bin "anansi-host.real"))
        (run! "install" "-m755" window (path-join bin "anansi-window.real"))
        ;; Desktop entry, icon, AppStream metadata and the documents.
        (run! "install" "-m644" (repo-path "resources/anansi.desktop")
              (path-join root "share/applications/anansi.desktop"))
        (run! "install" "-m644" (repo-path "resources/anansi.png")
              (path-join root "share/icons/hicolor/256x256/apps/anansi.png"))
        (run! "install" "-m644" (repo-path "resources/anansi.metainfo.xml")
              (path-join root "share/metainfo/anansi.metainfo.xml"))
        (for-each
         (lambda (name)
           (let ((source (repo-path name)))
             (when (file-exists? source)
               (run! "install" "-m644" source
                     (path-join root "share/doc/anansi" (basename name))))))
         '("README.md" "LICENSE" "docs/manual.md"))
        ;; CEF's resources, beside the binaries: CEF resolves its .pak files,
        ;; icudtl.dat and the locales from the executable's own directory.  They
        ;; are links into the distribution (as the recipes link into the store),
        ;; never copies: libcef.so alone is over a gigabyte here.
        (when cef-platform
          (for-each
           (lambda (name)
             (let ((target (path-join cef-platform name))
                   (link (path-join bin name)))
               (when (file-exists? target)
                 (false-if-exception (delete-file link))
                 (symlink target link))))
           %cef-resources))
        ;; The core ahead of time, through the rule the recipes share.
        (unless no-compile?
          (let ((guild (or guild-program
                         (path-join (parent-directory guile) "guild"))))
            (if (file-exists? guild)
              (if (string-null? json-load)
                (run! "bash" (repo-path "scripts/compile-core.sh")
                      site-root ccache-root guild)
                (run! "bash" (repo-path "scripts/compile-core.sh")
                      site-root ccache-root guild json-load))
              (format (current-error-port)
                      "install: no guild beside ~a, so the core is installed uncompiled~%"
                      guile))))
        ;; The wrappers last: an interrupted install leaves no launcher pointing
        ;; at a tree that is not there yet.
        (write-text! (path-join bin "anansi")
                     (launcher-text prefix site ccache guile guile-site
                                    guile-ccache json-load json-compiled
                                    cef-root cef-platform)
                     #o755)
        (for-each
         (lambda (name)
           (write-text! (path-join bin name)
                        (child-wrapper-text prefix name cef-platform)
                        #o755))
         '("anansi-host" "anansi-window"))
        (format #t "anansi: installed into ~a~%" root)
        (format #t "  launcher: ~a~%" (path-join bin "anansi"))
        (format #t "  core:     ~a~%" (path-join site-root "anansi"))
        (format #t "  engines:  ~a~%"
                (cond
                  [cef-platform "chromium resources linked (plus what the build compiled in)"]
                  [cef-root "no CEF resources found under the named root"]
                  [else "no CEF distribution (set ANANSI_CEF or run `maak cef-fetch')"]))
        (unless (string=? prefix "/usr")
          (format #t "anansi: add ~a to PATH to run `anansi'~%" bin))))))

(define (main arguments)
  (when (and (pair? arguments)
          (or (string=? (car arguments) "--help")
            (string=? (car arguments) "-h")))
    (display-help)
    (exit 0))
  (install (parse-arguments arguments))
  (exit 0))

(main (cdr (command-line)))
