;; anansi
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The one task file: the gate, and the pieces the gate is made of.
;;
;;   maak ci        the gate: formatted, linted, documented, built, and green
;;   maak fmt       write the formatting the gate checks for
;;   maak fmt-check the gate's first step on its own
;;   maak lint      the gate's second step on its own
;;   maak docs      the gate's third step on its own
;;   maak site      render the website into website/dist, docs and records included
;;   maak site-deploy  render it and publish it to jointhefreeworld.org/anansi
;;   maak site-serve  serve website/dist on localhost, for reading it
;;   maak build     the gate's fourth step on its own
;;   maak tiers     the host compiled against each tier's platform crate (M8-02)
;;   maak unit      the gate's fifth step on its own
;;   maak guix-package  build guix.scm and smoke the installed launcher (M8-01)
;;   maak nix-package   build default.nix through the flake and smoke it (M8-01)
;;   maak debian-package  build packaging/debian/anansi and smoke the .deb (M8-07)
;;   maak void-package    build packaging/void/anansi through xbps-src and check it (M8-07)
;;   maak flatpak-package build packaging/flatpak, smoke it and write its .flatpak bundle (M8-08)
;;   maak install       build a release and install it into a prefix, no Guix/Nix
;;   maak install-smoke install target/debug into a temporary prefix and smoke it
;;   maak demo      the pipeline, run once end to end with the scripted double
;;   maak window    the browser window: a page in Chromium, its mode line, its frame
;;   maak gif       film the window, the live sites and the config as the short GIF
;;   maak video     the same film as the long, high-quality video
;;   maak film      both cuts from one session
;;   maak doc-gifs  one short GIF per feature into resources/docs, for the manual
;;   maak reshot    re-record every published film (the README's and the manual's)
;;   maak bakeoff   measure both display backends and write M0-11's artifact
;;   maak cef       the real browser: adapter checks (including stop) and the pipeline
;;   maak cef-fetch fetch the pinned CEF distribution into the cache root, no browser
;;   maak cef-stop  the stop-only probe, or a named skip when CEF is absent
;;   maak tor-exit  the Chromium Tor exit check, or a named skip when Tor is absent
;;   maak conformance  the engine conformance suite with no engine at all
;;   maak conformance-chromium  the same suite against real Chromium, or a named reason
;;   maak packaged-conformance  that suite against the CEF distribution the recipes build (#43)
;;   maak webkit    the real engine through WebKitGTK, with no CEF and no window
;;   maak webkit-probe the WebKit adapter's own probe, or a refusal naming what is missing
;;   maak conformance-webkit  the same suite against real WebKitGTK, or a named skip
;;   maak bench-webkit  the WebKit adapter's paths measured and gated, or a named skip
;;   maak bench-webkit-native  the windowed WebKit session's latency, measured and gated (#48)
;;
;; `ci' is the gate and it is the only thing a change has to pass: it is what
;; README.md, the gates and the testing and CI chapter name, and what the task's "done when"
;; asks for.  Its steps run in a fixed order -- formatting, linting, documenting,
;; building, testing -- because each is a weaker claim than the next, and a
;; failure should be reported by the cheapest step that can see it.  Documenting
;; comes before building because it needs the core and not the host: a docstring
;; that cannot be read from a Scheme source is a failure a Rust build would take a
;; minute to reach.
;;
;; Two careful decisions live here, and both are about what a gate is.
;;
;; First, `ci' checks formatting instead of writing it.  A task that rewrote the
;; tree it was judging would pass on a checkout that was not formatted a moment
;; ago, and the change would land as a second diff nobody asked for.  `fmt'
;; writes; `fmt-check' refuses; `ci' refuses.
;;
;; Second, the Scheme steps read the directories that hold first-party Scheme
;; rather than the whole checkout.  The test runner writes
;; `reports/last-failed.scm' beside the project, and that file is generated, is
;; ignored by git, and is not ours to format or lint: a gate that judged it
;; would fail for a reason the author cannot fix.  `%scheme-roots' is the list of
;; directories that are ours; `config/' joins it when M3-04 creates it.
;;
;; The Guile core is not built here, because it is not built at all: it is a
;; Guile 3 package read from source, and M0-01's own deliverable is that the host
;; workspace builds and both suites pass.  Compiling the core ahead of time
;; (`guild compile') is a packaging concern (M8-01), not a gate.

(define-module (maak)
  #:declarative? #t
  #:export (api-docs bakeoff bench bench-memory bench-webkit bench-webkit-native browse budget budget-seed build
           build-all-engines build-chromium build-servo build-webkit cef
           cef-fetch cef-stop ci conformance conformance-chromium conformance-webkit debian-package demo docs
           docs-consistency emacs engines-check engines-update
           doc-gifs film flatpak-package fmt fmt-check gif guix-package install install-smoke lint
           nix-package packaged-conformance reshot
           release release-check
           release-dry-run release-publish servo servo-probe site site-deploy
           site-serve soak tiers
           toolchain tor-exit siblings siblings-fetch siblings-test unit video
           void-package webkit webkit-probe window)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-13)
  #:use-module (maak maak))

;; ====== What the tree is made of ======

;; The directories that hold anansi's own Scheme: `core/anansi' is the
;; user-facing and internal modules, `core/tests' the Veritas specs, `config/'
;; the configuration inventory and starter vocabulary, and `scripts/' the tree's
;; own tooling -- of which the portability lint and the docs gate are the first
;; two.  Naming the roots leaves the generated `reports/' directory out.
(define %scheme-roots
  '("core" "config" "scripts" "website" "siblings/pins.scm"))

;; sift is a Scheme reader, and this tree's Scheme is not all ASCII: the core's
;; error-page spec holds a CJK character literal (`#\中'), and a Guile with no
;; UTF-8 locale in its environment decodes those bytes as single characters --
;; after which sift reports the literal as mis-formatted and offers a "fix" that
;; would replace it with two question marks.  A gate that rewrites a test into
;; nonsense and calls the tree unformatted is a gate nobody can trust, so the
;; locale is set for the readers that need it -- sift and the docs consistency
;; gate -- and nowhere else: Guile's POSIX regexps also read multibyte
;; documents wrongly without a UTF-8 locale.
(define %sift-env
  (list "LC_ALL=C.UTF-8"))

;; The portability lint: the program that fails the gate when an OS conditional
;; appears outside the crates whose job is to be one platform's answer
;; (README.md, invariant 12).  Its own commentary lists what it accepts and why.
(define %portability-lint
  "scripts/portability-lint.scm")

;; The docs gate: the program that fails the gate when a command cannot be
;; discovered or an export of the stable surface cannot be described (README.md,
;; The hackability contract, items 4 and 10).  It reads the *live* core -- the registry the
;; session owns and the docstrings the running image holds -- rather than the
;; source text, which is why it is a step of the gate and not a linter.
(define %docs-gate
  "scripts/docs-gate.scm")

;; The docs consistency gate: the program that reads the documents against the
;; tree they describe (issue #46) -- links, ADR and Section numbers, paths,
;; tasks, variables, the manual's tables, the engine capability matrix and the ADR
;; headers.
(define %docs-consistency
  "scripts/docs-consistency.scm")

;; How a Veritas suite in this tree is found.  The runner walks
;; `SCAN_DIR/TEST_TOP_DIR/TEST_MODULE/TEST_TYPE' and loads each file it finds as
;; the module `(veritas TEST_TYPE <path>)', so the specs at
;; `core/tests/veritas/unit/api.scm' are the module `(veritas unit api)'.
;; `GUILE_LOAD_PATH' is what puts `(anansi ...)' beside them: the runner
;; derives the test tree's load path from the scan directory, but the core's own
;; sources are ours to name.
(define %scheme-test-scan-dir
  "core")
(define %scheme-test-top-dir
  "tests")
(define %scheme-test-module
  "veritas")
(define %scheme-test-type
  "unit")

;; ====== The interpreter that runs the core ======

;; The core's wire protocol is JSON, so the Guile that runs it has to be able to
;; load `(json)'.  Which Guile that is depends on the machine: a distribution's
;; interpreter and a Guix profile's interpreter see different module trees, and
;; the first one on PATH is not always the one with guile-json.  So the
;; interpreter is chosen by asking it rather than by assuming it, and the choice
;; travels to the test suites in `ANANSI_GUILE' -- the same variable the
;; launcher reads when it starts the core (README.md, the processes).
(define %interpreter-candidates
  '("guile" "/usr/bin/guile"))

(define (interpreter-can-load-json? program)
  "Return #t when PROGRAM can load the @code{(json)} library the core needs.

The question is asked with the load path the tasks hand an interpreter
(@code{GUILE_LOAD_PATH=./core:.}), not only with whatever the caller's
environment carries.  An interpreter that can find @code{(json)} only through a
profile's load path would fail the moment a task replaced it -- which is what
happens inside the pinned Guix shell, whose profile Guile finds @code{(json)}
through @env{GUILE_LOAD_PATH} and would then lose it when a task set the
checkout's own path.  Testing under the same path the tasks use picks the
interpreter that works in both places.

The interpreter's output goes to @code{/dev/null} through a real file port and
not a void port: with Guile 3.0.9 (the pinned Guix shell's interpreter) a
@code{system*} whose current output port is a void port exits 127 once the
process has forked before, so after the first task step every candidate would
look broken.  A file port to @code{/dev/null} has a descriptor of its own and is
the same silence without that failure."
  (let ((previous (getenv "GUILE_LOAD_PATH"))
        (null (open-file "/dev/null" "w")))
    (dynamic-wind
      (lambda () (setenv "GUILE_LOAD_PATH" "./core:."))
      (lambda ()
        (catch #t
               (lambda ()
                 (let* ((status
                         (parameterize ((current-output-port null)
                                        (current-error-port null))
                           (system* program "-c" "(use-modules (json))")))
                        (code (status:exit-val status)))
                   (and code (zero? code))))
               (lambda arguments #f)))
      (lambda ()
        (close-port null)
        (if previous
          (setenv "GUILE_LOAD_PATH" previous)
          (unsetenv "GUILE_LOAD_PATH"))))))

(define (core-interpreter)
  "Return the interpreter the core and its tests are run with.

@code{ANANSI_GUILE} wins when it is set, so a machine can name its own
interpreter; otherwise the candidates are tried in order and the first one that
can load guile-json with the load path the tasks give it
(@code{GUILE_LOAD_PATH=./core:.}) is the answer.  A checkout where none of them
can is a checkout whose core cannot speak the protocol, and saying so here is
better than letting every suite fail with the same missing-module backtrace."
  (let loop ((candidates
              (if (getenv "ANANSI_GUILE")
                (cons (getenv "ANANSI_GUILE") %interpreter-candidates)
                %interpreter-candidates)))
    (cond
      [(null? candidates)
       (task-error "no Guile on this machine can load (json)"
                   #:hint "Install guile-json, or name the interpreter with ANANSI_GUILE.")]
      [(interpreter-can-load-json? (car candidates)) (car candidates)]
      [else (loop (cdr candidates))])))

;; The URL `maak demo' opens.  It is a constant rather than an argument because
;; maak's tasks take none, and because the point of the demo is that it runs with
;; nothing to configure: change this line to open another page.
(define %demo-url
  "https://example.org/")

;; The page `maak cef` opens through the whole pipeline.  A `data:` URL because the
;; point of the run is the browser, the IPC and the core, not the network, and a
;; machine in CI has none.
(define %cef-demo-url
  "data:text/html,<title>anansi cef</title><h1>hello</h1>")

;; The page `maak browse` opens by default: the one a browser has to survive.
;; `ANANSI_URL` overrides it, so the task is "visit a page" and not "visit this
;; page".
(define %browse-url
  "https://news.ycombinator.com/")

;; Where the demo's session keeps its socket: under `reports/', which git ignores, so
;; a demo leaves nothing behind in the tree.  It is absolutised because the endpoint
;; refuses a relative path -- two processes with one relative path would mean two
;; files -- and the launcher creates the directory mode 0700 and removes the socket on
;; the way out.
;; Where `maak browse` keeps the session's socket: beside the demo's, under the
;; ignored `reports/' tree, so a browse leaves nothing behind in the checkout.
(define (browse-runtime-dir)
  (string-append (getcwd) "/reports/browse/runtime"))

(define (demo-runtime-dir)
  (string-append (getcwd) "/reports/demo/runtime"))

;; Where `maak window` keeps its socket and its profile: its own ignored directory, so a
;; windowed run and a headless one never share a runtime or a cache.
(define (window-runtime-dir)
  (string-append (getcwd) "/reports/window/runtime"))

;; Where `maak webkit` keeps its session's socket: under its own ignored directory,
;; so a WebKit run never shares a socket or a cache with a Chromium one -- the two
;; engines are two sessions, and a launcher that found the other engine's socket
;; would attach to a browser it did not start.
(define (webkit-runtime-dir)
  (string-append (getcwd) "/reports/webkit/runtime"))

;; Where `maak servo` keeps its session's socket (M12, ADR-082), beside the other
;; engines' and never shared with them.
(define (servo-runtime-dir)
  (string-append (getcwd) "/reports/servo/runtime"))

;; Where the IPC suite leaves the `socat' transcript it produced.  M0-02 asks for
;; that transcript in the test's output, and a passing test's own output is
;; swallowed by the harness, so the gate prints the file the suite wrote.
(define %socat-transcript
  "reports/ipc-socat-transcript.txt")

(define (show-socat-transcript)
  "Print the transcript the IPC suite wrote, when it wrote one.

The file is removed before the suites run, so what is printed is what *this* run
recorded: a transcript left over from an earlier run would say the gate had
proved something it had not.  A suite without `socat' on PATH skips that test
with a named reason and writes nothing, which is why a missing file is not a
failure here."
  (when (file-exists? %socat-transcript)
    (log-info "~a~%~a" %socat-transcript (read-file %socat-transcript))))

;; ====== The steps ======

(define (fmt)
  "Format the tree: rustfmt for the crates, sift for the Scheme.

This is the writing half of `fmt-check', and the reason it is a task of its own
is that a gate must not rewrite what it judges: `maak ci' refuses, `maak fmt'
fixes.  A Scheme file is rewritten only where the formatter and the linter are
allowed to disagree about whitespace -- sift rewrites nothing it would not lint
afterwards -- so running this is always safe to commit."
  (run (list "cargo" "fmt" "--all") #:verbose? #t)
  (run (append (list "sift" "format" "--write") %scheme-roots)
       #:env %sift-env
       #:verbose? #t))

(define (fmt-check)
  "Fail when the tree is not formatted, without touching a file.

rustfmt is asked with `--check' and sift with `--check', and neither rewrites
anything: what a gate reports has to be the tree as it was handed to it."
  (run (list "cargo" "fmt" "--all" "--check") #:verbose? #t)
  (run (append (list "sift" "format" "--check") %scheme-roots)
       #:env %sift-env
       #:verbose? #t))

(define (lint)
  "Read the tree with clippy, sift and the portability lint, warnings fatal.

Clippy is the Rust linter and runs over every target, tests included, with
`-D warnings': a warning that a gate tolerates is a warning nobody reads.  sift
is the Scheme linter, and it is asked for warnings and errors rather than for
every informational note -- sift's `info' level includes stylistic advice this
tree deliberately does not follow (a `;;' header rather than `;;;', a name that
is a single letter in a small test), and a gate that failed on taste would be
turned off within a week.  Warnings and errors are the two levels that name
something wrong.

The third reader is `scripts/portability-lint.scm`, which is not a style linter
at all: it fails the gate when an OS conditional appears outside the crates whose
job is to be one platform's answer, which is what makes invariant 12 structural
rather than aspirational (README.md, the invariants)."
  (run (list "cargo" "clippy" "--workspace" "--all-targets" "--locked" "--"
             "-D" "warnings")
       #:verbose? #t)
  (run (append (list "sift" "lint" "--severity" "warning") %scheme-roots)
       #:env %sift-env
       #:verbose? #t)
  ;; The portability lint is the third reader and the only one that knows what
  ;; the tree is made of: it is what makes invariant 12 a gate rather than a
  ;; promise.  It runs on every interpreter the tree already needs, because it
  ;; uses nothing but the standard library.
  (run (list "guile" %portability-lint) #:verbose? #t))

(define (api-docs)
  "Write `docs/api.md' from the live `(anansi api)' module.

The writing half of the docs gate's reference check: the gate refuses a stale
`docs/api.md', and this task regenerates it from the running module (the names
and the docstrings the image holds, sorted), so the reference a reader opens is
the docstrings themselves and cannot drift from them."
  (run (list (core-interpreter) %docs-gate "--write-api")
       #:env (list "GUILE_LOAD_PATH=./core:.")
       #:verbose? #t))

(define (docs)
  "Fail when a command cannot be discovered or a public export cannot be described.

README.md the hackability contract asks for two promises with tests: every command is in
`M-x`, and a command without a docstring fails the docs gate (item 4); docstrings
generate the manual and the API reference (item 10).  `scripts/docs-gate.scm` is
what turns both into a status: it loads the *live* core, takes the registry out of
a session built the way `main' builds one, and asks the running image the two
questions -- is every command documented and reachable, and does every name
`(anansi api)' exports say what it does.

The step is separate from `lint' because it is not a linter: it reads no source
text, judges no style, and would pass a tree whose files were formatted
differently.  It is separate from `unit' because a spec proves what it asserts,
and this asserts a property of *every* command and *every* export -- including the
ones a later task adds without reading this file.  The interpreter is the one the
suites use, for the same reason: the core's protocol needs `(json)', and the first
`guile' on PATH is not always the one that has it."
  (run (list (core-interpreter) %docs-gate)
       #:env (list "GUILE_LOAD_PATH=./core:.")
       #:verbose? #t))

(define (docs-consistency)
  "Fail when a document disagrees with the tree it describes (issue #46).

`scripts/docs-consistency.scm` reads README.md, the chapters under `docs/`
and the ADR records, and compares them with the live modules and the files:
it refuses a broken `[[file:...]]` link; an `ADR-NNN` with no record or no
documented gap; a `Section N.M` with no numbered heading; a tree path,
`maak` task, `ANANSI_*` variable or `anansi` CLI flag the tree does not have;
a top-level entry the repository layout omits; a manual settings or key table
row missing or disagreeing with `config/key-specs.scm` or
`core/anansi/keys.scm`; a capability-matrix cell that disagrees with the
adapter's own capability audit; and an ADR missing its standard heading,
Status/Date/Milestone header or index row.  `docs/release-notes.md` is
history and is not scanned for current-tree claims.

The locale is named for the same reason it is named for sift: this tree's
records carry multibyte characters, and Guile's POSIX regexps read them
wrongly without a UTF-8 locale."
  (run (list (core-interpreter) %docs-consistency)
       #:env (append %sift-env (list "GUILE_LOAD_PATH=./core:."))
       #:verbose? #t))

;; ====== The site ======

;; The website is built out of two sister projects: `hygguile', whose
;; components every page is made of, and `olive-css', whose stylesheet the
;; pages link.  Both are read from a checkout beside this one -- the way the
;; projects this tree's author keeps are laid out -- unless `ANANSI_HYGGUILE' or
;; `ANANSI_OLIVE_CSS' names another one.  A Byggsteg job checks every project
;; out under `<job-clone>/<project>/<branch>', so when the beside-tree checkout
;; is absent the task looks for the sister project there too; that is what lets
;; the CI task in `.github/workflows/site.yml' run the same build a local
;; `maak site' runs.
(define (site-checkout variable sibling marker)
  "The checkout VARIABLE names, a sibling checkout, or a Byggsteg clone.

The local layout keeps SIBLING beside this tree (`../<sibling>').  A Byggsteg
job keeps each project at `<job-clone>/<project>/<branch>', so from
`<job-clone>/anansi/trunk' the sister project is `../../<sibling>/trunk'.  An
existing checkout carrying MARKER wins; when neither exists the beside-tree
path is returned, so the named skip says where it looked."
  (or (getenv variable)
      (let ((local (string-append "../" sibling)))
        (and (file-exists? (string-append local marker)) local))
      (let ((clone (string-append "../../" sibling "/trunk")))
        (and (file-exists? (string-append clone marker)) clone))
      (string-append "../" sibling)))

;; Where the site is rendered.  It is generated, and `website/dist' is in
;; `.gitignore': what is committed is the Scheme that renders it, not the pages.
(define %site-dist
  "website/dist")

;; Where the site is published.  jointhefreeworld.org serves
;; `/srv/http/jointhefreeworld.org/<name>/' as
;; `https://jointhefreeworld.org/<name>/' -- the way heks-linux and sift are
;; published -- so publishing is putting the built directory there.  The server
;; has nothing to be told when a project is added.
(define %site-deploy-root
  "/srv/http/jointhefreeworld.org")

(define %site-deploy-dir
  (string-append %site-deploy-root "/anansi"))

;; The port `maak site-serve' answers on: a constant, like `maak demo' URL,
;; because a task that asked for one would be a task with a question in it.
(define %site-port
  8099)

(define (shell-first-line command)
  "The first line COMMAND writes to its standard output, or #f.

The command is a shell line rather than an argv list because what it asks is a
question about a directory the shell globs."
  (catch #t
    (lambda ()
      (let* ((port (open-input-pipe command))
             (line (read-line port)))
        (close-pipe port)
        (and line
             (not (string-null? (string-trim-both line)))
             (string-trim-both line))))
    (lambda arguments #f)))

(define (guile-can-load-uuid? program . load-paths)
  "True when PROGRAM can load @code{(uuid generate)} with LOAD-PATHS."
  (let ((null (open-file "/dev/null" "w")))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (catch #t
               (lambda ()
                 (let* ((load-args
                         (apply append
                                (map (lambda (path) (list "-L" path))
                                     load-paths)))
                        (args (append load-args
                                      (list "-c" "(use-modules (uuid generate))")))
                        (status (parameterize ((current-output-port null)
                                               (current-error-port null))
                                  (apply system* program args))))
                   (and (status:exit-val status)
                        (zero? (status:exit-val status)))))
               (lambda arguments #f)))
      (lambda () (close-port null)))))

(define (site-uuid-checkout)
  "A guile-uuid checkout named by @env{ANANSI_GUILE_UUID}, or a sibling one."
  (or (getenv "ANANSI_GUILE_UUID")
      (let ((sibling "../guile-uuid"))
        (and (file-exists? (string-append sibling "/uuid/generate.scm"))
             sibling))))

(define (guile-uuid-load-path program)
  "A `-L' path that makes @code{(uuid generate)} loadable, or #f.

hygguile mints the ids its components carry with guile-uuid, which its own
manifest and package provide and a bare interpreter does not.  A checkout named
by @env{ANANSI_GUILE_UUID} (or a sibling `../guile-uuid') is asked first, so a
non-Guix machine can supply the library; a machine whose Guix store has built
the framework already holds it, so the store's copy is added to the load path as
the last fallback and named in the log."
  (if (guile-can-load-uuid? program)
      #f
      (let ((checkout (site-uuid-checkout)))
        (or (and checkout
                 (file-exists? (string-append checkout "/uuid/generate.scm"))
                 (guile-can-load-uuid? program checkout)
                 checkout)
            (shell-first-line
             "ls -d /gnu/store/*guile-uuid-*/share/guile/site/3.0 2>/dev/null | head -n 1")))))

(define (site)
  "Render the project's website into `website/dist'.

The site publishes what the tree already says: README.md, every chapter under
`docs/' and the ADR records, rendered from the Markdown they are written in, so
the page a visitor reads and the file a reviewer reads on GitHub cannot drift
apart.  The front page is `website/site/landing.scm', written in hygguile
components, and `website/prune.scm' writes `dist/olive.min.css' as Olive's own
sheet pruned to the classes the rendered pages use.

The site is a build of this tree, not part of the browser: neither `build' nor
`ci' compiles it, and nothing in it is on the core's load path.  A machine with
no hygguile or no olive-css checkout prints a named skip and succeeds.
`maak site-deploy' builds it with this same task and publishes it."
  (let ((hygguile (site-checkout "ANANSI_HYGGUILE"
                                 "hygguile"
                                 "/src/hygguile/hygguile.scm"))
        (olive (site-checkout "ANANSI_OLIVE_CSS"
                              "olive-css"
                              "/src/olive-css/tree-shaking.scm")))
    (cond
      ((not (file-exists? (string-append hygguile "/src/hygguile/hygguile.scm")))
       (log-info (string-append
                  "skipped: no hygguile checkout at " hygguile
                  ", so the pages have no components; name one with "
                  "ANANSI_HYGGUILE~%")))
      ((not (file-exists? (string-append olive "/src/olive-css/tree-shaking.scm")))
       (log-info (string-append
                  "skipped: no olive-css checkout at " olive
                  ", so the stylesheet cannot be pruned; name one with "
                  "ANANSI_OLIVE_CSS~%")))
      (else
       (let ((uuid (guile-uuid-load-path "guile")))
         (when uuid
           (log-info "anansi site: guile-uuid load path: ~a~%" uuid))
         (run (append (list "guile")
                      (if uuid (list "-L" uuid) '())
                      (list "-L" (string-append hygguile "/src")
                            "-L" "website"
                            "website/site.scm"))
              #:env (list (string-append "ANANSI_HYGGUILE=" hygguile)
                          (string-append "ANANSI_OLIVE_CSS=" olive)
                          "LC_ALL=C.UTF-8")
              #:verbose? #t)
         (run (list "guile"
                    "-L" (string-append olive "/src")
                    "website/prune.scm")
              #:env (list (string-append "ANANSI_HYGGUILE=" hygguile)
                          "LC_ALL=C.UTF-8")
              #:verbose? #t))))))

(define (site-deploy)
  "Render the website and publish it to `jointhefreeworld.org/anansi'.

`maak site' builds `website/dist'; this task copies it into
`/srv/http/jointhefreeworld.org/anansi', which nginx serves at
https://jointhefreeworld.org/anansi/.  It runs where that directory is: on the
machine that serves the site, or in the Byggsteg job that runs there, the way
the sibling projects under ~/Hacking publish theirs.  The directory is emptied
first, so a page removed from the corpus does not remain on the server beside
the page that replaced it.  Deployment is a copy: no ssh, no rsync and no
reload, because a file that is there is a file that is served.  The local build
directory is removed afterwards: what the tree keeps is the source."
  (site)
  (log-info "publishing ~a to ~a" %site-dist %site-deploy-dir)
  (mkdir-p %site-deploy-root)
  (delete-file-recursively %site-deploy-dir)
  (cp %site-dist %site-deploy-dir)
  (delete-file-recursively %site-dist))

(define (site-serve)
  "Serve `website/dist' on http://localhost:8099, for reading the site locally.

The server is whatever this machine has: `python3 -m http.server' is enough for
a directory of files with no build step behind it, and a machine with neither
prints a named skip.  A site that has not been rendered yet is rendered first,
so the task is always a page a reader can open."
  (if (program-on-path? "python3")
      (begin
        (unless (file-exists? (string-append %site-dist "/index.html"))
          (site))
        (log-info "anansi site: http://localhost:~a/ (Ctrl-C to stop)~%"
                  %site-port)
        (run (list "python3" "-m" "http.server"
                   "--bind" "127.0.0.1"
                   "--directory" %site-dist
                   (number->string %site-port))
             #:verbose? #t))
      (log-info (string-append
                 "skipped: python3 is not on PATH, so the site cannot be "
                 "served from here; `website/dist' is a directory of files "
                 "and any static server will do~%"))))

(define (emacs)
  "Byte-compile the Emacs client and run its ERT suite against a protocol double.

The client is `editors/emacs/anansi-client.el' (the transport and the two
projections) and `editors/emacs/anansi.el' (the session buffer and the
commands).  The suite is `editors/emacs/test/anansi-client-test.el' and it runs
against an in-Emacs protocol double that speaks `client.hello', the four methods
and the coalesced state event, so it needs no Guile core, no browser and no
display (M13-03..M13-05, ADR-049).

The byte-compilation writes its `.elc' files into a temporary directory so the
tree is not polluted, and treats a warning as an error, so the package stays
clean.  A machine with no `emacs' prints a named skip and succeeds."
  (if (program-on-path? "emacs")
      (let* ((dest (string-append (or (getenv "TMPDIR") "/tmp")
                                  "/anansi-emacs-elc-"
                                  (number->string (getpid))))
             (setup
              (string-append
               "(progn (setq byte-compile-error-on-warn t)"
               " (make-directory \"" dest "\" t)"
               " (setq byte-compile-dest-file-function"
               " (lambda (file) (expand-file-name"
               " (concat (file-name-nondirectory file) \"c\") \""
               dest "\"))))")))
        (run (list "emacs" "--batch" "-Q"
                   "-L" "editors/emacs"
                   "-L" "editors/emacs/test"
                   "--eval" setup
                   "-f" "batch-byte-compile"
                   "editors/emacs/anansi-client.el"
                   "editors/emacs/anansi.el"
                   "editors/emacs/test/anansi-client-test.el")
             #:verbose? #t)
        (run (list "emacs" "--batch" "-Q"
                   "-L" "editors/emacs"
                   "-L" "editors/emacs/test"
                   "-l" "anansi-client-test"
                   "-f" "ert-run-tests-batch-and-exit")
             #:verbose? #t)
        (when (file-exists? dest)
          (run (list "rm" "-rf" dest))))
      (log-info (string-append
                 "skipped: emacs is not on PATH, so the editor client's "
                 "package and its ERT suite cannot be run~%"))))

(define (build)
  "Build every crate of the workspace.

`--locked' is what makes this a gate rather than a suggestion: if `Cargo.toml'
and `Cargo.lock' disagree, the build fails instead of quietly resolving a
dependency graph nobody reviewed."
  (run (list "cargo" "build" "--workspace" "--locked") #:verbose? #t))

;; The two tiers this machine is not.  Linux is the default feature, and `build'
;; and `unit' already compile and test it; these are the two the host has to
;; answer for as well (M8-02).
(define %tier-features
  '("platform-macos" "platform-windows"))

(define (tiers)
  "Compile the host against every tier's platform crate.

M8-02 asks that \"a three-tier host build compiles\".  Since v0.40.0 the host
chooses its platform crate by feature (`src/platform.rs`), so the question has an
answer a single-tier machine can check: `--no-default-features --features
platform-macos` makes `anansi-host` answer with the macOS stub, and
`platform-windows` with the Windows one, and both have to compile.  A host that
still named `anansi_platform_linux` anywhere outside the seam would fail here at
once, on the machine the gate runs on, and that is the whole point of the step.

What it does not prove is a *port*, and cannot: `anansi-ipc`'s transport still
names tokio's Unix socket types and `anansi-chrome` still links GTK 4, which are
the Windows (M11) and macOS (M10) ports' own work.  So this checks the host's own
code and the platform seam -- `--lib --bins`, not the tests, because the host's
tests are the Linux tier's and start Linux processes."
  (for-each
   (lambda (feature)
     (run (list "cargo" "check" "--locked" "--no-default-features"
                "--features" feature "--lib" "--bins" "-p" "anansi-host")
          #:verbose? #t))
   %tier-features))

;; ====== Which engines a build carries (one, or all three) ======
;;
;; Every engine is a feature of `anansi-host`, off by default: `cef-runtime` for
;; Chromium, `webkit-runtime` for WebKit, `servo-runtime` for the experimental
;; Servo (ADR-041, ADR-064, ADR-082).  The host also names one preset per engine
;; (`chromium`, `webkit`, `servo`) and `all-engines`, so a person can say what
;; they want in one word: `maak build-chromium`, `maak build-webkit`,
;; `maak build-servo` or `maak build-all-engines`.  Plain `maak build` and
;; `maak ci` carry no engine at all and need neither browser, CEF, nor libservo.
;;
;; The Chromium preset needs the pinned CEF distribution (a cache root, ADR-041);
;; the WebKit preset needs `webkitgtk-6.0.pc`; the Servo preset builds libservo
;; from crates.io (a large dependency graph, fetched on first build) and is
;; experimental and never a release gate (ADR-082).

;; `libcef.so` names NSS, NSPR, CUPS, udev, ATK, AT-SPI, D-Bus and ALSA
;; among its DT_NEEDED entries, and GNU ld has to resolve those symbols while
;; linking the adapter.  A distribution keeps the libraries in the linker's
;; default search path; a Guix or Nix shell keeps them under store prefixes, and
;; nss puts its libraries in `lib/nss' rather than `lib'.  Ask pkg-config where
;; each package keeps its libraries -- one module at a time, so one missing
;; `.pc' file does not hide the others -- and give the answer to GNU ld through
;; `-rpath-link', to GCC through LIBRARY_PATH and to the loader through
;; LD_LIBRARY_PATH.  `-L' and LIBRARY_PATH alone do not resolve a shared
;; library's own DT_NEEDED entries, which is what issue #52 reported.
(define %cef-link-pc-modules
  '("nspr" "nss" "cups" "libudev" "atk" "atk-bridge-2.0" "atspi-2" "dbus-1" "alsa"))

(define (cef-pc-dirs module)
  "Return the library directories pkg-config names for MODULE, or the empty list."
  (catch #t
    (lambda ()
      (let* ((command (string-append "pkg-config --libs-only-L " module
                                     " 2>/dev/null"))
             (port (open-input-pipe command))
             (text (read-string port)))
        (close-pipe port)
        (delq #f (map (lambda (word)
                        (and (string-prefix? "-L" word)
                             (< 2 (string-length word))
                             (substring word 2)))
                      (string-tokenize text)))))
    (lambda _ '())))

(define (cef-link-dirs)
  "Return the library directories pkg-config names for CEF's runtime libraries.

The list is empty when pkg-config is absent or cannot find the modules: a
machine whose linker already searches its system library directories needs no
extra `-L', and guessing a store path here would be a second pin to rot."
  (if (program-on-path? "pkg-config")
      (let loop ((modules %cef-link-pc-modules) (seen '()) (out '()))
        (if (null? modules)
            (reverse out)
            (let inner ((dirs (cef-pc-dirs (car modules)))
                        (seen seen)
                        (out out))
              (if (null? dirs)
                  (loop (cdr modules) seen out)
                  (if (member (car dirs) seen)
                      (inner (cdr dirs) seen out)
                      (inner (cdr dirs)
                             (cons (car dirs) seen)
                             (cons (car dirs) out)))))))
      '()))

(define (cef-library-path)
  "Return LIBRARY_PATH with CEF's runtime directories in front, or #f."
  (let ((dirs (cef-link-dirs)))
    (and (pair? dirs)
         (let ((inherited (getenv "LIBRARY_PATH")))
           (string-join (append dirs
                                (if (and inherited
                                         (not (string-null? inherited)))
                                    (string-split inherited #\:)
                                    '()))
                        ":")))))

(define (cef-rustflags)
  "Return RUSTFLAGS with `-Wl,-rpath-link' for CEF's runtime directories, or #f.

GNU ld resolves the DT_NEEDED entries of a shared library through
`-rpath-link' when they are not in the linker's default search path; it does
not use LIBRARY_PATH or `-L' for that question.  The full directory list is
passed as one rpath-link argument so every library is found (issue #52)."
  (let ((dirs (cef-link-dirs)))
    (and (pair? dirs)
         (let ((flag (string-append "-Clink-arg=-Wl,-rpath-link,"
                                    (string-join dirs ":")))
               (inherited (getenv "RUSTFLAGS")))
           (if (and inherited (not (string-null? inherited)))
               (string-append inherited " " flag)
               flag)))))

(define (cef-ld-library-path)
  "Return LD_LIBRARY_PATH with `target/debug' and CEF's runtime directories.

`target/debug' stays first because the CEF probe loads the adapter and libcef
copied beside it; the runtime directories follow so a cached distribution with
no RUNPATH of its own still finds NSS, NSPR, CUPS, udev, ATK, AT-SPI, D-Bus and
ALSA."
  (let* ((target (string-append (getcwd) "/target/debug"))
         (inherited (getenv "LD_LIBRARY_PATH"))
         (paths (append (list target)
                        (cef-link-dirs)
                        (if (and inherited
                                 (not (string-null? inherited)))
                            (string-split inherited #\:)
                            '()))))
    (string-join paths ":")))

(define (cef-build-env root)
  "Return the environment cargo needs to link the CEF adapter at ROOT.

CEF_PATH points `cef-dll-sys' at the distribution; LIBRARY_PATH and RUSTFLAGS
carry the runtime libraries' directories when pkg-config found them."
  (let ((library-path (cef-library-path))
        (rustflags (cef-rustflags)))
    (append (list (string-append "CEF_PATH=" root))
            (if library-path
                (list (string-append "LIBRARY_PATH=" library-path))
                '())
            (if rustflags
                (list (string-append "RUSTFLAGS=" rustflags))
                '()))))

(define (build-chromium)
  "Build the workspace with only the Chromium (CEF) engine compiled in.

The `chromium` preset over `anansi-host`'s engine features: `cef-runtime` is on
and WebKit and Servo are off, so the host binary links only the CEF adapter.
Needs the pinned CEF distribution -- @env{ANANSI_CEF}, or the standard cache
@code{maak cef-fetch} fills -- and this task names what is missing before
cargo starts: a missing distribution is a sentence, not a build log."
  (let ((root (cef-root)))
    (unless root
      (task-error "no CEF distribution is named, so there is no Chromium to build"
                  #:hint "Set ANANSI_CEF to the cache root the bindings find their pinned distribution in (ADR-041), or run `maak cef-fetch' to fill the standard cache."))
    (run (list "cargo" "build" "--locked" "--workspace"
               "--features" "anansi-host/chromium")
         #:env (cef-build-env root)
         #:verbose? #t)))

(define (build-webkit)
  "Build the workspace with only the WebKit engine compiled in.

The `webkit` preset over `anansi-host`'s engine features: `webkit-runtime` is on
(carrying the window's engine host too) and Chromium and Servo are off.  Needs
WebKitGTK 6.0's development files on pkg-config's path, which this task names
before cargo starts (@code{webkitgtk-6.0.pc}); no display is needed to build."
  (require-webkit! "maak build-webkit")
  (run (list "cargo" "build" "--locked" "--workspace"
             "--features" "anansi-host/webkit")
       #:verbose? #t))

(define (build-servo)
  "Build the workspace with only the experimental Servo engine compiled in.

The `servo` preset over `anansi-host`'s engine features: `servo-runtime` is on
and Chromium and WebKit are off.  It compiles @code{libservo} 0.9 from the
pinned crates, a large dependency tree fetched on the first build; Servo is
experimental, several capabilities are named refusals and it is never a release
gate (ADR-082).  No display and no CEF distribution are needed."
  (run (list "cargo" "build" "--locked" "--workspace"
             "--features" "anansi-host/servo")
       #:verbose? #t))

(define (build-all-engines)
  "Build the workspace with all three engines compiled in.

The `all-engines` preset: Chromium, WebKit and the experimental Servo in one
binary.  It needs what each preset needs -- the pinned CEF distribution, the
WebKitGTK development files, and libservo's crates fetched -- and this task
names the first two before cargo starts."
  (let ((root (cef-root)))
    (unless root
      (task-error "no CEF distribution is named, so an all-engines build has no Chromium"
                  #:hint "Set ANANSI_CEF to the cache root the bindings find their pinned distribution in (ADR-041), or run `maak cef-fetch' to fill the standard cache, then run `maak build-all-engines' again."))
    (require-webkit! "maak build-all-engines")
    (run (list "cargo" "build" "--locked" "--workspace"
               "--features" "anansi-host/all-engines")
         #:env (cef-build-env root)
         #:verbose? #t)))

;; ====== The Veritas bound (issue #33) ======

;; `maak unit' runs two suites.  The Rust one ends when its binaries do: a test
;; that hangs is a test failure with libtest's own timeout.  The Scheme one is
;; one Guile process that walks every test file, and until issue #33 it had no
;; bound at all: one full run on 2026-12-14 stopped inside the buffer suite with
;; no worker children and nothing on the wire for nine minutes, and the gate
;; held pipes and an eventpoll rather than saying what had happened.
;;
;; So the run is wrapped in coreutils' `timeout' and its output is written to a
;; log this file reads back.  Exceeding the bound is a named failure: it says
;; how long the suite had, the last lines the runner printed (which include the
;; file and test it was on) and the seed the log names, and the hint says how to
;; replay it (`--only-failed') and how to raise the bound
;; (`ANANSI_VERITAS_TIMEOUT').  The bound is generous on purpose -- the whole
;; suite is under a minute on this machine -- because a bound tight enough to
;; fail a busy runner is a gate that flakes instead of a gate that names a hang.
(define %veritas-default-bound-seconds
  1200)

;; How long the kernel is given between the polite signal and the kill, after
;; the bound has passed.
(define %veritas-kill-after-seconds
  10)

;; Where the run's own output goes.  Under `reports/', which git ignores, so a
;; run leaves nothing behind in the tree; the `.status' file beside it is how the
;; shell wrapper hands the exit code back (a timeout is `timeout's own 124 and
;; 137, and both are named as a hang rather than as a red suite).
(define %veritas-log
  "reports/veritas.log")

(define (veritas-status-file)
  (string-append %veritas-log ".status"))

(define (veritas-bound-seconds)
  "Return how many seconds the Veritas suite may run for.

@env{ANANSI_VERITAS_TIMEOUT} names the bound, for a slower machine or a
deliberately shortened run; without it the bound is
@code{%veritas-default-bound-seconds}.  A value that is not a positive whole
number is refused by name rather than silently ignored: a bound that quietly
fell back to the default would be the silence this exists to end."
  (let ((named (named-env "ANANSI_VERITAS_TIMEOUT")))
    (if (not named)
      %veritas-default-bound-seconds
      (let ((value (string->number named)))
        (if (and (integer? value) (> value 0))
          value
          (task-error (string-append "ANANSI_VERITAS_TIMEOUT must be a positive whole number of seconds, not " named)
                      #:hint "Unset it to use the default bound, or name a number such as 1800."))))))

(define (read-file-lines path)
  "Return PATH's lines as a list of strings, or '() when there is no file."
  (if (not (file-exists? path))
    '()
    (call-with-input-file path
      (lambda (port)
        (let loop ((line (read-line port)) (lines '()))
          (if (eof-object? line)
            (reverse lines)
            (loop (read-line port) (cons line lines))))))))

(define (take-last items count)
  "Return the last COUNT members of ITEMS, oldest first."
  (let* ((length (length items))
         (skip (if (> length count) (- length count) 0)))
    (let loop ((rest items) (remaining skip) (kept '()))
      (cond
        [(null? rest) (reverse kept)]
        [(> remaining 0) (loop (cdr rest) (- remaining 1) kept)]
        [else (loop (cdr rest) 0 (cons (car rest) kept))]))))

(define (non-empty lines)
  (if (null? lines)
    '()
    (let loop ((rest lines) (kept '()))
      (if (null? rest)
        (reverse kept)
        (loop (cdr rest)
              (if (string-null? (string-trim-both (car rest)))
                kept
                (cons (car rest) kept)))))))

(define (veritas-log-tail count)
  "Return the last COUNT non-blank lines the Veritas run printed, oldest first."
  (take-last (non-empty (read-file-lines %veritas-log)) count))

(define (veritas-log-seed)
  "Return the `shuffled the files with seed N' line the Veritas log names, or #f."
  (let loop ((lines (read-file-lines %veritas-log)))
    (cond
      [(null? lines) #f]
      [(string-contains (car lines) "shuffled") (car lines)]
      [else (loop (cdr lines))])))

(define (veritas-log-report lines)
  "Print LINES as the tail of the Veritas log, indented under a sentence."
  (for-each (lambda (line) (log-info "  ~a" line)) lines))

(define (veritas-command guile)
  "The `veritas' argument list the gate runs over the Scheme suite."
  (list "veritas"
        "--scan-dir" %scheme-test-scan-dir
        "--test-top-dir" %scheme-test-top-dir
        "--test-module" %scheme-test-module
        "--test-type" %scheme-test-type))

(define (run-veritas guile)
  "Run the Scheme suite under its wall-clock bound, or fail naming the hang.

The shell wrapper is what lets `run' keep its no-shell guarantee: the program
and its arguments arrive as positional parameters, the log and its status file
are `$0' and `$0.status', and the wrapper writes the exit code where this file
can read it after the run.  `timeout' exits 124 when the bound passed and the
child took the TERM, and 137 when it had to be killed; both mean the same thing
here -- the suite did not finish -- and both are named as such rather than
mistaken for a red test."
  (let* ((bound (veritas-bound-seconds))
         (status-file (veritas-status-file))
         (wrapper (string-append
                   "timeout --signal=TERM --kill-after="
                   (number->string %veritas-kill-after-seconds)
                   " " (number->string bound)
                   " \"$@\" > \"$0\" 2>&1; code=$?; printf '%s\\n' \"$code\" > \"$0.status\"; exit $code")))
    ;; The log lives under `reports/', which a fresh clone has not written yet:
    ;; the directory is the tasks' to make, not the checkout's.
    (unless (file-exists? "reports") (system* "mkdir" "-p" "reports"))
    (when (file-exists? %veritas-log) (delete-file %veritas-log))
    (when (file-exists? status-file) (delete-file status-file))
    (unless (program-on-path? "timeout")
      (task-error "the Veritas suite runs under a wall-clock bound, and coreutils' `timeout' is not on PATH"
                  #:hint "Install coreutils (island `coreutils' is what ships `timeout' on Guix).  Issue #33 is why the bound is not optional."))
    (let* ((completed?
            (run (append (list "sh" "-c" wrapper %veritas-log) (veritas-command guile))
                 ;; The interpreter the gate chose travels to the specs too: a
                 ;; test that runs the core as a real child (the link checker's
                 ;; job child) must use the one that can load `(json)', and the
                 ;; first `guile' on PATH is not always it.
                 #:env (list "GUILE_LOAD_PATH=./core:."
                             (string-append "ANANSI_GUILE=" guile)
                             ;; The specs hold characters that are not ASCII --
                             ;; an emoji, an em dash -- and a Guile that cannot
                             ;; install a UTF-8 locale (the one `veritas' runs
                             ;; on prints "failed to install locale" when it
                             ;; cannot) reads them as bytes and fails an
                             ;; assertion about the echo area's own text.  The
                             ;; locale is named for the same reason %sift-env
                             ;; names it for the reader: the gate must not pass
                             ;; or fail by the locale of the shell it runs in.
                             "LC_ALL=C.UTF-8")
                 #:verbose? #t
                 #:allow-failure? #t))
           (lines (read-file-lines status-file))
           (code (and (pair? lines) (string->number (string-trim (car lines)))))
           (tail (veritas-log-tail 8))
           (seed (veritas-log-seed)))
      ;; The runner's own output is in the log, so a green run is still
      ;; readable in the gate's log, just after the fact rather than streamed.
      (if completed?
        (veritas-log-report (take-last (non-empty (read-file-lines %veritas-log)) 20))
        #t)
      (define tail-text
        (if (null? tail)
          "  (the log was empty)\n"
          (string-join (map (lambda (line) (string-append "  " line "\n")) tail) "")))
      (define seed-hint
        (if seed
          (string-append "The order it ran in was: " seed
                         "  (`veritas --only-failed' reruns what it recorded; VERITAS_SEED=<n> replays the order.)  ")
          "Run `veritas --only-failed' to rerun what it recorded.  "))
      (cond
        [(and completed? (eqv? code 0)) #t]
        [(or (eqv? code 124) (eqv? code 137))
         (task-error (string-append
                      "the Veritas suite did not finish within " (number->string bound)
                      " seconds, so the gate stopped it (issue #33)")
                     #:hint (string-append
                             "The last lines it printed before the bound were:\n" tail-text
                             seed-hint
                             "The whole log is " %veritas-log
                             "; raise the bound with ANANSI_VERITAS_TIMEOUT=<seconds> when the machine is merely slow."))]
        [(not (number? code))
         (task-error "the Veritas suite was ended by a signal before it finished"
                     #:hint (string-append
                             "The last lines it printed were:\n" tail-text
                             seed-hint
                             "The whole log is " %veritas-log))]
        [else
         (task-error (string-append "the Veritas suite failed (exit code "
                                    (number->string code) ")")
                     #:hint (string-append
                             "The last lines it printed were:\n" tail-text
                             seed-hint
                             "The whole log is " %veritas-log))]))))

(define (unit)
  "Run both suites: the Rust tests and the core's Veritas specs.

The Rust suite is `cargo test --workspace --locked', which is every crate's
unit tests, every integration test and the documentation tests.  It includes the
tests that start real processes -- the host's serve mode, the launcher with a
real core beside it, and the `socat' transcript -- so the interpreter those tests
spawn is named here, as `ANANSI_GUILE', and the checkout's core is on their
load path.

The Scheme suite is the Veritas runner over `core/tests', run through the
`veritas' CLI so that the test tree's load path is derived from the scan
directory rather than spelled out here, with `GUILE_LOAD_PATH' naming the core's
own sources.  It is run under a wall-clock bound (issue #33): a run that exceeds
it is a named failure naming the last file and test in `reports/veritas.log',
not a silent hang on the gate's runner.  @env{ANANSI_VERITAS_TIMEOUT} overrides
the bound.

The runner shuffles the files it found and prints the seed, so a red run is
replayable with `VERITAS_SEED'.  A suite that found no file is not a pass: the
runner says so, and this task fails on it, because a gate whose tests silently
disappeared is worse than one that is red."
  (let ((guile (core-interpreter)))
    ;; A transcript from an earlier run is not evidence for this one.
    (when (file-exists? %socat-transcript) (delete-file %socat-transcript))
    (run (list "cargo" "test" "--workspace" "--locked")
         #:env (list (string-append "ANANSI_GUILE=" guile)
                     "GUILE_LOAD_PATH=./core:.")
         #:verbose? #t)
    (run-veritas guile))
  (show-socat-transcript))

;; ====== The pinned siblings ======

;; The checker, the fetcher and the upstream-suite runner for `lenkesamler' and
;; `araneola' (M4-01).  It lives in `scripts/' because it is the tree's tooling,
;; and it reads its pins from `(siblings pins)' so that the task and the wrappers
;; cannot disagree about which release is pinned.
(define %siblings-script
  "scripts/siblings.scm")

(define (siblings)
  "Check the pinned sibling libraries against the files that repeat them.

M4-01's *done when*: the pin check fails on a mismatched tag or commit, and the
three files that install the toolchain agree.  The check reads
`siblings/pins.scm`, asks `manifest.scm`, `guix.scm` and `flake.nix` to name each
pinned tag, and -- when `siblings/checkouts/` holds a clone -- compares the
checkout's `HEAD` and tag with the pin.

A missing checkout is a named skip rather than a failure, so `maak ci` still runs
on a fresh machine with no network; `maak siblings-fetch` is what fills the
directory, and then this same check is the one that can fail.

Not part of the branch-protection story by accident: `ci` runs it after the lint,
because a pin that drifted is a dependency no compiler would notice."
  (run (list (core-interpreter) "-L" "." "-L" "core" %siblings-script "check")
       #:env (list "GUILE_LOAD_PATH=.:core")
       #:verbose? #t))

(define (siblings-fetch)
  "Clone each pinned sibling into `siblings/checkouts/' at its tag.

The directory is ignored by git: a checkout is a pin, not a copy in this tree
(the sibling rules, rule 2).  A checkout that is already there is left alone, because
fetching is a pin and not an update; `maak siblings` is what says whether it is
the right one."
  (run (list (core-interpreter) "-L" "." "-L" "core" %siblings-script "fetch")
       #:env (list "GUILE_LOAD_PATH=.:core")
       #:verbose? #t))

;; ====== The engine pins ======

;; The browser's three engines each pin a version in several files: CEF in
;; `cef.scm`, `cef.nix`, the adapter's `distribution.rs` and the `cef` crates;
;; WebKit in the `webkit6` binding crate; Servo in the workspace pin and
;; `SERVO_VERSION`.  `scripts/engine-pins.scm` is the one checker and the one
;; upgrader over those copies, so a maintainer never edits a version by hand.
(define %engine-pins-script
  "scripts/engine-pins.scm")

(define (engines-check)
  "Fail when an engine pin disagrees between the copies that carry it.

The offline half of `scripts/engine-pins.scm`: CEF's version, Chromium version,
commit, SHA-1 and SHA-256 (the Guix base32 and Nix SRI spellings decode to the
same bytes), the `cef`/`cef-dll-sys` lock and requirement, the adapter's
`PINNED_VERSION`/`PINNED_CHROMIUM_VERSION`/`MINIMUM_VERSION`; Servo's workspace
pin, `SERVO_VERSION` and lock; and the `webkit6`/`gtk4` bindings against the
lock.  It runs in `maak ci` because a drifted engine pin is a browser that
reports one version and links another."
  (run (list (core-interpreter) %engine-pins-script "check")
       #:env (list "GUILE_LOAD_PATH=.:core")
       #:verbose? #t))

(define (engines-update)
  "Upgrade CEF, the WebKit bindings and Servo to the latest releases.

The online half of `scripts/engine-pins.scm`: ask crates.io for the latest
`cef`, `servo` and `webkit6`, take the CEF distribution the newest `cef` crate
pins from the CEF index, hash its archive (or use the file `ANANSI_CEF_ARCHIVE`
names), rewrite every copy (`cef.scm`, `cef.nix`, `distribution.rs`, the crate
requirements and `SERVO_VERSION`) and run `cargo update` for the Rust
dependencies.  It needs the network; `maak engines-check` and the rest of the
gate are offline."
  (run (list (core-interpreter) %engine-pins-script "update")
       #:env (list "GUILE_LOAD_PATH=.:core")
       #:verbose? #t))

(define (siblings-test)
  "Run the upstream suites for the sibling modules anansi consumes.

`lenkesamler`'s Veritas suite covers the bookmarks model, the Scheme renderer,
both importers and the checker; `araneola`'s runner covers the URL
canonicaliser M4-04 merges visits by.  The interpreter is the one the gate chose
(`ANANSI_GUILE`), because the suites need `(scriba)`, `(htmlprag)` and `(json)`
as well as the standard library, and that is not always the first `guile`.

A checkout that is not there is a named skip.  `ci` runs this after the unit
suites, so a pinned dependency whose own tests fail is a red gate and not a
surprise in a release."
  (run (list (core-interpreter) "-L" "." "-L" "core" %siblings-script "test")
       #:env (list "GUILE_LOAD_PATH=.:core"
                   (string-append "ANANSI_GUILE=" (core-interpreter)))
       #:verbose? #t))

;; ====== The engine conformance suite ======

;; Where a machine that did not name a distribution keeps the pinned CEF runtime:
;; the place ADR-041 and the manual name, and the one a CI cache is expected to be.
(define (standard-cef-root)
  (string-append (or (getenv "HOME") "") "/.cache/anansi/cef"))

(define (program-on-path? program)
  "Return #t when PROGRAM is a command this machine can run."
  (zero? (status:exit-val
          (system* "sh" "-c"
                   (string-append "command -v " program " >/dev/null 2>&1")))))

(define (named-env name)
  "Return the value of environment variable NAME, or #f when it is unset or empty.

An exported-but-empty variable is not a name for anything: a shell that says
@code{ANANSI_CEF=} has not named a directory, and treating @code{\"\"} as a root
would turn it into the current directory."
  (let ((value (getenv name)))
    (and value (not (string=? value "")) value)))

(define (named-cef-root)
  "The cache root the environment names, or #f.

Two variables name it, and they are not redundant: @env{ANANSI_CEF} is the
tree's name for the root, and it is what every CEF task hands to the binaries it
starts (the probes are what decide a skip, so they read it); @env{CEF_PATH} is the
name @code{cef-dll-sys}'s build script reads, which is why it is the one that
decides where a *fetch* lands.  The first wins, so a developer's own name beats
the one a wrapper exported."
  (or (named-env "ANANSI_CEF") (named-env "CEF_PATH")))

(define (cef-root)
  "The cache root the pinned CEF distribution lives -- or is fetched -- under, or #f.

@code{named-cef-root} first, then the standard cache @code{standard-cef-root} --
the directory @code{cef-fetch} fills and the one a CI cache is expected to be --
taken only when it is really there, so a machine that never fetched a distribution
gets the named skip instead of a surprise 340 MB download.

A *named* root is used whether or not it exists yet.  Naming an empty directory is
how a distribution is fetched into it (ADR-041), so refusing a root for not
existing would make every first run on a new path fail for the one reason the run
meant to fix."
  (or (named-cef-root)
      (let ((standard (standard-cef-root)))
        (and (file-exists? standard) standard))))

(define (cef-distribution? root)
  "Return #t when ROOT holds an unpacked CEF distribution.

The bindings' build script unpacks the archive into
@code{ROOT/<version>/<os>_<arch>}, and nothing in this file knows the version or
the platform directory name it chose -- spelling them out here would be a second
copy of a pin that lives in @code{Cargo.lock}, and it would rot at the next bump.
So the answer is looked for instead: @code{libcef.so} three levels down is what a
distribution is.  The path travels to the shell as an argument rather than inside
the script, so a root with a space in it is not a quoting bug."
  (and (file-exists? root)
       (zero? (status:exit-val
               (system* "sh" "-c"
                        "find \"$1\" -maxdepth 3 -name libcef.so -print -quit | grep -q ."
                        "sh" root)))))

(define (gtk-chrome-ok?)
  "Return #t when this machine can build the GTK chrome, and so the window's binary.

The question is asked of @code{pkg-config} rather than of a version parser here,
because pkg-config is what @code{gdk4-sys}'s build script asks: one question, one
answer, and the floor stays the one Cargo.toml already names (@code{gtk4} with the
@code{v4_18} feature) instead of a second copy of it that a bump would leave
behind.

No display is involved, and a GTK *runtime* library is not enough: the build reads
@code{gtk4.pc}, so the development files have to be installed."
  (and (program-on-path? "pkg-config")
       (zero? (status:exit-val
               (system* "sh" "-c" "pkg-config --exists 'gtk4 >= 4.18' 2>/dev/null")))))

(define (require-gtk-chrome! task)
  "Refuse to start TASK when the GTK chrome cannot be built on this machine.

Four tasks start by building the window's binary -- @code{demo} because it starts
that binary beside the host, @code{browse}, @code{window} and @code{webkit}
because the launcher needs it -- and cargo's answer to a missing @code{gtk4.pc}
is a pkg-config essay in the middle of a build log.  A sentence that names the
package is worth more, and it is the same rule as the rest of the tree: a missing
thing is a named refusal, not a mystery."
  (unless (gtk-chrome-ok?)
    (task-error (string-append task " builds the window's binary, and GTK 4.18 or newer is not on this machine")
                #:hint "Install the GTK 4 development files (`gtk4-devel' on Void and Fedora, `libgtk-4-dev' on Debian, `gtk4' on Arch).  The crate is gtk4-rs with the v4_18 feature, so pkg-config has to find gtk4.pc and answer 4.18 or newer; a runtime library alone is not enough, and no display is needed to build it.  `maak cef' and `maak cef-stop' need none of this.")))

(define (conformance-display)
  "The wrapper that gives a windowless browser a display, when this machine has none.

CEF initialises an ozone platform even for an off-screen view, so a runner with no
display refuses to start; that refusal is reported rather than hidden, because it is
CEF's own sentence.  @code{xvfb-run -a} is the smallest answer and the one the display
tests in this tree already use; a machine with a display gets no wrapper."
  (if (or (getenv "DISPLAY") (getenv "WAYLAND_DISPLAY"))
      '()
      (if (program-on-path? "xvfb-run") (list "xvfb-run" "-a") '())))

(define (conformance)
  "Run the engine conformance suite with no engine at all.

M1-06's first half: the suite -- a load and its failure, a reload, an evaluation and
its refusal, input, frames, unknown views and missing capabilities -- against the
scripted double, with no browser, no display, no network and no fixture page.
@code{maak ci} already runs it as part of @code{cargo test --workspace}; this task
names the half, so it can be run and read on its own."
  (run (list "cargo" "test" "--locked" "-p" "anansi-conformance")
       #:verbose? #t))

(define* (conformance-chromium #:optional (root (cef-root)))
  "Run the same conformance suite against real Chromium.

The driver is @code{host/crates/engine-chromium-cef/tests/conformance.rs}, a
@code{harness = false} binary because CEF owns the thread that bootstrapped it.  It is
a task of its own and not a step of @code{ci} because it needs a 340 MB pinned runtime,
a display and a profile, none of which the gate may need (ADR-041): @code{maak ci}
runs on a machine with no browser, and this task runs where there is one.  The CI
workflow runs it as its own job beside the gate.

The same browser is then driven through the whole process tree by
@code{host/crates/anansi-host/tests/cef_popup.rs}: the core opens a page that
clicks a real @code{target=_blank} link, the host carries
@code{view.new-tab-request} to the core, and the core's default @code{child} policy
hides the parent, shows and focuses the child, and settles its mode line.

@code{host/crates/anansi-host/tests/cef_permission.rs} drives a page asking for
geolocation through the same tree: a seeded @code{privacy.scm} holds an
@code{always} denial, two visits get that stored denial without a prompt, and
the core's transcript names @code{view.permission-request} for each.

@code{host/crates/engine-chromium-cef/tests/m7_03.rs} requires the page's
accessibility tree (M7-03, #10, ADR-081): a page with a heading, a link and a
button has each by role and name in @code{Engine::accessibility_tree}, the
export names @code{cef-ax} and @code{chromium} and is not truncated, and a
second navigation replaces the first page's tree.

@env{ANANSI_CEF} names the distribution, as it does for every CEF task; on a
machine that keeps the pin in the standard cache the variable may be left unset,
because @code{cef-root} falls back to it (a cache @code{cef-fetch} can fill).
Without a named root and without a cache, the task prints a named skip and
succeeds: a CI runner may have no browser, and a red job has to mean the engine
started and failed, not that the runner never had one.  The skip names what is
missing and how to fill it, so a green log with the skip says no browser ran;
@code{maak conformance} is the half that needs no browser at all.  A direct run
of the test binary prints the same skip (README.md, the testing and CI chapter).

ROOT is the distribution to drive, defaulting to the one this machine names
(@code{cef-root}).  Passing it is what @code{maak packaged-conformance} does:
the same suites, against the CEF package a distribution's recipe built rather
than a developer's cache (M8-06, ADR-088)."
  (if (not root)
        (log-info "skipped: no pinned CEF distribution is named and the standard cache root does not exist, so the Chromium conformance suite cannot run (ADR-041; `maak cef-fetch' fills the standard cache)~%")
        (begin
          (run (append (conformance-display)
                       (list "cargo" "test" "--locked" "--features" "cef-runtime"
                             "--test" "conformance" "-p" "anansi-engine-chromium-cef"
                             "--" "--nocapture"))
               #:env (append (cef-build-env root)
                             (list (string-append "ANANSI_CEF=" root)
                                   (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                                   (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/conformance")))
               #:verbose? #t)
          ;; The popup path is not a scenario in the engine suite: it needs the
          ;; host's event translation and the core's tab policy, so it is one
          ;; process tree.  The test builds the CEF host binary with the feature
          ;; this command names and inherits the display wrapper above.
          ;; The target is built without the feature by `ci', so lint it where
          ;; the feature is on; otherwise the new test would be the one file in
          ;; the tree that no gate compiled with warnings denied.
          (run (list "cargo" "clippy" "--locked" "--features" "cef-runtime"
                     "--test" "cef-popup" "-p" "anansi-host" "--" "-D" "warnings")
               #:env (append (cef-build-env root)
                             (list (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))))
               #:verbose? #t)
          (run (append (conformance-display)
                       (list "cargo" "test" "--locked" "--features" "cef-runtime"
                             "--test" "cef-popup" "-p" "anansi-host"))
               #:env (append (cef-build-env root)
                             (list (string-append "ANANSI_CEF=" root)
                                   (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                                   (string-append "ANANSI_GUILE=" (core-interpreter))
                                   (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/cef-popup/cache")))
               #:verbose? #t)
          ;; M6-01c: the permission path through the whole process tree.  A page
          ;; asks for geolocation; Chromium's permission handler sends it to the
          ;; host and core, and a stored denial answers two visits without a
          ;; prompt.
          (run (list "cargo" "clippy" "--locked" "--features" "cef-runtime"
                     "--test" "cef-permission" "-p" "anansi-host" "--" "-D" "warnings")
               #:env (append (cef-build-env root)
                             (list (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))))
               #:verbose? #t)
          (run (append (conformance-display)
                       (list "cargo" "test" "--locked" "--features" "cef-runtime"
                             "--test" "cef-permission" "-p" "anansi-host"))
               #:env (append (cef-build-env root)
                             (list (string-append "ANANSI_CEF=" root)
                                   (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                                   (string-append "ANANSI_GUILE=" (core-interpreter))
                                   (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/cef-permission/cache")))
               #:verbose? #t)
          ;; M6-01: proxy, block, storage, download, cancel, print and screenshot
          ;; checks in a real browser, with local listeners the test owns, so the
          ;; check needs no network.
          (run (append (conformance-display)
                       (list "cargo" "test" "--locked" "--features" "cef-runtime"
                             "--test" "m6_01" "-p" "anansi-engine-chromium-cef"
                             "--" "--nocapture"))
               #:env (append (cef-build-env root)
                             (list (string-append "ANANSI_CEF=" root)
                                   (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                                   (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/m6_01")))
               #:verbose? #t)
          ;; M7-03 (#10): the page's accessibility tree is Chromium's own, and
          ;; `Engine::accessibility_tree` answers with its heading, link and
          ;; button by role and name.
          (run (append (conformance-display)
                       (list "cargo" "test" "--locked" "--features" "cef-runtime"
                             "--test" "m7_03" "-p" "anansi-engine-chromium-cef"
                             "--" "--nocapture"))
               #:env (append (cef-build-env root)
                             (list (string-append "ANANSI_CEF=" root)
                                   (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                                   (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/m7_03")))
               #:verbose? #t)
          ;; The same two writers through the host: `view.command save-page` must
          ;; reach the adapter, not only the adapter's own test.
          (run (append (conformance-display)
                       (list "cargo" "test" "--locked" "--features" "cef-runtime"
                             "--test" "cef_capture" "-p" "anansi-host"
                             "--" "--nocapture"))
               #:env (append (cef-build-env root)
                             (list (string-append "ANANSI_CEF=" root)
                                   (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                                   (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/cef_capture")))
               #:verbose? #t)
          ;; The packaged `find.js' in a real page: the host's own script file,
          ;; evaluated by the browser the suite just drove.
          (run (append (conformance-display)
                       (list "cargo" "test" "--locked" "--features" "cef-runtime"
                             "--test" "cef_content" "-p" "anansi-host" "--" "--nocapture"))
               #:env (append (cef-build-env root)
                             (list (string-append "ANANSI_CEF=" root)
                                   (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                                   ;; The reader's rules come from the core, so this
                                   ;; check runs an interpreter; name the one that can
                                   ;; load `(json)', as the popup check already does.
                                   (string-append "ANANSI_GUILE=" (core-interpreter))
                                   (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/cef_content")))
               #:verbose? #t))))

;; M8-06 (#43, ADR-088): the pinned CEF runtime became a package -- `cef.scm' for
;; Guix, `cef.nix' for Nix -- and `maak guix-package' / `maak nix-package' ask the
;; installed launcher whether it can see it.  The real-browser half is this task:
;; the same conformance suites `maak conformance-chromium' drives, against the
;; distribution the *package recipe* built rather than a developer's cache.
;;
;; It asks the package manager rather than a path in the environment because that
;; is the claim: a package built from this checkout fetches the archive by hash
;; once and the browser reads it from the store with no cache and no network.
;; Either tool may be absent, and a machine with neither gets a named skip.

(define (packaged-cef-root)
  "The CEF store path this tree's package recipes built, or @code{#f}.

The Guix recipe is asked first -- @code{guix build -f cef.scm}, a cache hit after
@code{maak guix-package} built the browser -- and the Nix recipe second
(@code{nix build .#anansi-cef}), because a machine may have one or the other.
An answer that is not a store path is not an answer: a build that failed and a
tool that is absent are both @code{#f}, and the caller names the skip."
  (or (and (program-on-path? "guix")
           (let ((path (captured-line "guix" "time-machine" "--channels=channels.scm" "--"
                                      "build" "-f" "cef.scm")))
             (and (string-prefix? "/gnu/store/" path) path)))
      (and (program-on-path? "nix")
           (let ((path (captured-line "nix" "build" ".#anansi-cef" "--no-link"
                                      "--print-out-paths")))
             (and (string-prefix? "/nix/store/" path) path)))
      #f))

(define (packaged-conformance)
  "Drive the Chromium conformance suite against the packaged CEF distribution.

This is M8-06's second half (#43, ADR-088): @code{maak conformance-chromium}
drives whatever distribution this machine names or keeps in the standard cache,
while this task drives the one the packaging recipe built -- @code{anansi-cef}
from @code{cef.scm} or @code{cef.nix}.  The difference is the claim: a package
built from this checkout unpacks the pinned archive into a store path, links the
adapter against it, and an installed browser finds it there with no
@code{~/.cache/anansi/cef} and no network.

Both package managers are optional, as they are everywhere else in this file: a
machine with neither prints a named skip and passes.  The suites themselves,
their display wrapper and their own named skips are
@code{conformance-chromium}'s -- this task only chooses the root.  CEF's sandbox
stays at CEF's default (README.md, invariant 7): nothing here turns it off."
  (let ((root (packaged-cef-root)))
    (if (not root)
        (log-info "skipped: neither guix nor nix answered with the anansi-cef package this tree's recipes build, so the Chromium conformance suite was not driven against a packaged runtime (#43; `maak guix-package' or `maak nix-package' builds one)~%")
        (begin
          (log-info "the packaged CEF distribution is ~a~%" root)
          (conformance-chromium root)))))

;; `maak bench-webkit-native' is issue #48's follow-up to `maak bench-webkit': it
;; builds the windowed WebKit latency harness (host/crates/chrome/examples/
;; webkit_native_bench.rs) and anansi-window in release with `webkit-runtime`, runs
;; the harness over a private Xvfb (the harness owns the Xvfb, so a machine with no
;; display still prints a named skip), and compares the three rows of
;; reports/bench/webkit-native.json -- first frame, input to paint and one evaluate's
;; round trip across the engine-control wire -- against config/budgets.scm's
;; `webkit-native-scenarios` with `scripts/budget-gate.scm --webkit-native`.
;;
;; The skip rule is the off-screen bench's: no webkitgtk-6.0.pc or no display means
;; a named skip and no artifact, and the task then compares no budget.
(define (bench-webkit-native)
  "Measure the windowed WebKit session's latency and fail when a row is over budget.

This is issue #48's follow-up to M9-09.  @code{maak bench-webkit} measures the
real WebKitGTK adapter off-screen in the host's own process; this task measures
the shape a windowed session uses (ADR-080): the real @code{anansi-window}
opened with @code{--engine webkit}, the page in a hosted @code{WebKitWebView},
and every engine call crossing the engine-control wire.  The example
@code{host/crates/chrome/examples/webkit_native_bench.rs} is built in release
with @code{anansi-chrome/webkit-runtime} and measures, at 1280x720 and scale
1.0: a fresh view's first frame (attach, navigate and the first painted pixel);
typed text through the wire to the page's repaint (input to paint, p50/p95 over
20 samples); and one @code{evaluate} call's round trip across the wire (p50/p95
over 30 samples).  It writes @code{reports/bench/webkit-native.json}, then
@code{scripts/budget-gate.scm --webkit-native} compares every
@code{webkit-native.<path>} row against @code{config/budgets.scm}'s
@code{webkit-native-scenarios} separately, with the same 10% tolerance,
@code{UNMEASURED} rule and seeded 1.11x proof the other suites use.

The harness starts a private Xvfb and reads pixels from it with Xlib loaded at
run time, so it needs no network and no desktop.  A machine without
@code{webkitgtk-6.0.pc} on pkg-config's path, without a display and
@code{xvfb-run}, or without @code{Xvfb} or Xlib prints a named skip and writes no
artifact; this task then compares no budget and says so.  It is not part of
@code{ci}, for the same reasons @code{maak bench-webkit} is not."
  (cond
    [(not (webkit-dev-available?))
     (log-info "skipped: no WebKitGTK 6.0 development files are on pkg-config's path (webkitgtk-6.0.pc is missing), so the windowed WebKit budgets cannot be measured (#48; install the webkitgtk-6.0 development files or use the pinned Guix shell)~%")]
    [(not (webkit-view-display))
     (log-info "skipped: no display (DISPLAY or WAYLAND_DISPLAY) and no xvfb-run, so the windowed WebKit session cannot open its window and its budgets cannot be measured (ADR-080)~%")]
    [else
     (let ((artifact (string-append (getcwd) "/" %webkit-native-bench-artifact)))
       ;; A stale artifact from an earlier run must not be read as this run's
       ;; measurement: the harness writes the file only when it measured.
       (when (file-exists? artifact)
         (delete-file artifact))
       (run (list "cargo" "build" "--release" "--locked"
                  "--features" "anansi-chrome/webkit-runtime"
                  "--bin" "anansi-window"
                  "--example" "webkit_native_bench" "-p" "anansi-chrome")
            #:verbose? #t)
       (run (append (webkit-view-display)
                    (list "target/release/examples/webkit_native_bench"))
            #:env (webkit-env)
            #:verbose? #t)
       (if (file-exists? artifact)
           (run (list (core-interpreter) %budget-gate "--webkit-native")
                #:env (list "GUILE_LOAD_PATH=./core:.")
                #:verbose? #t)
           (log-info "the native WebKit bench printed a named skip and wrote no artifact; no windowed WebKit budget was compared~%")))]))

;; ====== The WebKitGTK adapter (M9) ======

;; The second real engine, and the first that is a *system* library rather than a
;; pinned download: CEF is fetched into a cache root of its own (ADR-041), while
;; WebKitGTK 6.0 is what a distribution ships and what `webkitgtk-6.0.pc' answers
;; for (ADR-064).  So the question this section asks is not "where is the
;; distribution" but one pkg-config question -- and a machine that answers no gets
;; a refusal by name, or a named skip where a runner has to stay green.
;;
;; None of it is the gate's: the adapter's `webkit-runtime' feature is off by
;; default, so `maak ci' builds and tests the tree with no WebKitGTK on the
;; machine, exactly as it needs no CEF and no browser.  The three tasks are here
;; for a machine that has one: `webkit' is the engine through the whole pipeline,
;; `webkit-probe' is the adapter's own probe, and `conformance-webkit' is the
;; contract with real WebKitGTK behind it.

(define (webkit-dev-available?)
  "Return #t when this machine can build the WebKitGTK adapter.

The question is asked of @code{pkg-config} rather than of a version parser here, for
the reason @code{gtk-chrome-ok?} asks it the same way: pkg-config is what the
adapter's bindings ask, so one question and one answer, and the floor stays the one
the crate names instead of a second copy of it that a bump would leave behind.

No display is involved, and a WebKitGTK *runtime* library is not enough: the build
reads @code{webkitgtk-6.0.pc}, so the development files have to be installed."
  (and (program-on-path? "pkg-config")
       (zero? (status:exit-val
               (system* "sh" "-c"
                        "pkg-config --exists webkitgtk-6.0 2>/dev/null")))))

(define (require-webkit! task)
  "Refuse to start TASK when the WebKitGTK adapter cannot be built on this machine.

Two tasks start by building the adapter -- @code{webkit} and @code{webkit-probe} --
and cargo's answer to a missing @code{webkitgtk-6.0.pc} is a pkg-config essay in the
middle of a build log.  A sentence that names the package is worth more, and it is
the same rule as the rest of the tree: a missing thing is a named refusal, not a
mystery.

@code{conformance-webkit} is deliberately not one of the two: a runner with no
WebKitGTK prints a named skip there and stays green, because a red job has to mean
the engine started and failed rather than that the runner never had one."
  (unless (webkit-dev-available?)
    (task-error (string-append task " drives the WebKitGTK engine, and WebKitGTK 6.0's development files are not on this machine")
                #:hint "Install the WebKitGTK 6.0 development files (`webkitgtk6.0-devel' on Void and Fedora, `libwebkitgtk-6.0-dev' on Debian, `webkitgtk-6.0' on Arch), or run the task in the pinned Guix shell (`guix time-machine --channels=channels.scm -- shell -m manifest.scm`), which carries webkitgtk and libsoup.  pkg-config has to find webkitgtk-6.0.pc and a runtime library alone is not enough; no display is needed to build it.  `maak ci' needs none of it.")))

(define (canonical-path-list value)
  "Return VALUE's colon-separated directories with symlinks resolved and duplicates dropped.

An entry that does not exist is dropped: bubblewrap cannot mount it and
WebKitGTK's patch has nothing to add for it."
  (let loop ((entries (string-split value #\:)) (seen '()) (out '()))
    (if (null? entries)
        (string-join (reverse out) ":")
        (let* ((entry (car entries))
               (resolved (and (not (string-null? entry))
                              (catch #t
                                (lambda () (canonicalize-path entry))
                                (lambda _ #f)))))
          (if (and resolved (not (member resolved seen)))
              (loop (cdr entries) (cons resolved seen) (cons resolved out))
              (loop (cdr entries) seen out))))))

(define (webkit-env)
  "Environment assignments that keep WebKitGTK's Guix sandbox working.

Guix's WebKitGTK patch bind-mounts every directory named by `GUIX_LOCPATH',
`LOCPATH' and `LIBVA_DRIVERS_PATH' into the sandbox with bubblewrap.  A Guix
shell sets `GUIX_LOCPATH' to `<profile>/lib/locale', a symlink, and bwrap refuses
to mount on a symlink destination.  Resolve each entry to the store directory
it names before the engine starts; the sandbox stays on (ADR-064, issue #53)."
  (let loop ((names '("GUIX_LOCPATH" "LOCPATH" "LIBVA_DRIVERS_PATH"))
             (out '()))
    (if (null? names)
        (reverse out)
        (let* ((name (car names))
               (value (getenv name))
               (resolved (and value (canonical-path-list value))))
          (loop (cdr names)
                (if (and resolved (not (string-null? resolved)))
                    (cons (string-append name "=" resolved) out)
                    out))))))

(define (webkit-view-display)
  "The display wrapper a WebKitGTK view needs, or @code{#f} when this machine has neither a display nor @code{xvfb-run}.

WebKitGTK is GTK 4, and a GTK widget needs a display even when the window holding it
is undecorated, minimized and out of the way: the snapshot the adapter reads needs a
mapped surface (ADR-064), and GTK refuses to map one without a display.  A machine
with @env{DISPLAY} or @env{WAYLAND_DISPLAY} needs no wrapper (@code{'()}), one with
@code{xvfb-run} gets @code{xvfb-run -a}, and one with neither gets @code{#f}: the
WebKit budget task is what turns that into a named skip instead of a session that
cannot render a page."
  (cond
    [(or (getenv "DISPLAY") (getenv "WAYLAND_DISPLAY")) '()]
    [(program-on-path? "xvfb-run") (list "xvfb-run" "-a")]
    [else #f]))

(define (webkit-display)
  "The wrapper that gives a windowless WebKitGTK view a display, when this machine has none.

WebKitGTK is GTK 4, and a GTK widget needs a display even when the window holding it
is undecorated, minimized and out of the way: the snapshot the adapter reads needs a
mapped surface (ADR-064), and GTK refuses to map one without a display.  So this is
@code{conformance-display} -- the same @code{xvfb-run -a} -- under a name that says
which engine is asking; a machine with a display gets no wrapper, and a machine with
no answer at all gets none either here: @code{webkit-view-display} is the question
that tells the two apart."
  (or (webkit-view-display) '()))

(define (conformance-webkit)
  "Run the same conformance suite against real WebKitGTK.

The driver is @code{host/crates/engine-webkit/tests/conformance.rs}: the suite
@code{maak conformance} runs against the scripted double and @code{maak
conformance-chromium} against real Chromium, here with @code{webkit-runtime} on.  It
is a task of its own and not a step of @code{ci} because it needs WebKitGTK 6.0's
development files and a display -- the view is a GTK widget and its snapshot needs a
mapped surface (ADR-064), of which @code{xvfb-run -a} is the smallest answer --
neither of which the gate may need: @code{maak ci} runs on a machine with no engine,
and this task runs where there is one.  The CI workflow runs it as its own job beside
the gate.

A runner without @code{webkitgtk-6.0.pc} prints a named skip and succeeds: a red job
has to mean the engine started and failed, not that the runner never had one.  The
skip names what is missing and where to get it, so a green log with the skip says no
WebKit ran, and a green run *without* the skip means WebKit did.  Nothing is fetched
and no cache root is named: WebKitGTK is a distribution's library and not a pinned
download (ADR-064; ADR-041 is the one that is).

The same task runs the *windowed* native session too: `anansi-window` is opened with
`--engine webkit`, so the window process hosts the adapter and each view's
`WebKitWebView` is the pane a person looks at (ADR-080);
`host/crates/chrome/tests/native_engine.rs` attaches a pane, loads a `data:` page,
types into its field, reads the pixels off a private Xvfb and loads a second page
in a split to require each view's accessibility export to carry its own heading
(skipping by name when the session has no accessibility bus; a `dbus-run-session`
is enough).

The same run drives one real page through the *frame* display backend (M6-04, #4):
@code{host/crates/anansi-host/tests/view_frame.rs} attaches the real adapter to a
@code{FrameBackend} over the serialised-screen surface, waits for its frame, asserts the
downloaded bitmap is the contract's size and carries the page's own background colour,
types into the page's field through the backend, resizes through it, and requires one
screencast line per presentation.  That is the line M6-04 left open -- a real page
driven through the backend with its screenshot asserted -- and it takes the same
named skip as the rest of this task: the test prints its own sentence when it was
built without the feature or when GTK cannot open a display."
  (if (not (webkit-dev-available?))
      (log-info "skipped: no WebKitGTK 6.0 development files are on pkg-config's path (webkitgtk-6.0.pc is missing), so the WebKit conformance suite cannot run (M9; install the webkitgtk-6.0 development files or use the pinned Guix shell)~%")
      (begin
        (run (append (webkit-display)
                     (list "cargo" "test" "--locked" "--features" "webkit-runtime"
                           "--test" "conformance" "-p" "anansi-engine-webkit"
                           "--" "--nocapture"))
             #:env (append
                    (list (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/conformance-webkit")
                          (string-append "ANANSI_GUILE=" (core-interpreter)))
                    (webkit-env))
             #:verbose? #t)
        (run (append (webkit-display)
                     (list "cargo" "test" "--locked" "--features"
                           "anansi-host/webkit-runtime"
                           "--test" "view_frame" "-p" "anansi-host"
                           "--" "--nocapture"))
             #:env (append
                    (list (string-append "ANANSI_GUILE=" (core-interpreter)))
                    (webkit-env))
             #:verbose? #t)
        ;; And one windowed session, where the *window* hosts the engine: the page is a
        ;; `WebKitWebView` in its pane and the pixels are read off a private display
        ;; (ADR-080).  The test owns its display choice -- a private Xvfb -- and skips by
        ;; name without one, so a runner with WebKitGTK and no Xvfb still passes.
        (run (list "cargo" "test" "--locked" "--features"
                   "anansi-chrome/webkit-runtime"
                   "--test" "native_engine" "-p" "anansi-chrome"
                   "--" "--nocapture")
             #:env (webkit-env)
             #:verbose? #t))))

(define (webkit-probe)
  "Run the WebKit adapter's own probe against real WebKitGTK.

@code{webkit-probe} is the binary inside @code{anansi-engine-webkit}, the same shape
@code{cef-probe} has for the CEF adapter: it attaches a view, loads a page, types into
a field, finds in page, zooms, takes a snapshot, inspects the frames it reported,
stops a load, and asks the session about its storage and its proxy.  That list is the
adapter's own, and it is what proves a machine's WebKitGTK can do what the capability
table says before a conformance run or a browser session is blamed for it.

@env{ANANSI_CACHE_DIR} points under the ignored @code{reports/} tree, so a probe
leaves nothing behind in the checkout, and @env{ANANSI_GUILE} names the interpreter
that can load @code{(json)}: the probe reads the core's content rules, which is
harmless when it does not.

A one-second VP8 WebM is generated into that tree for the video check, the way
@code{maak cef} generates one for Chromium's.  The fixture is generated rather than
committed, and when @code{ffmpeg} is not on PATH the check skips by name; a WebKitGTK
whose GStreamer plugins lack the matroska and vpx elements also says so by name
instead of crashing, and @code{EngineCapability::Video} stays negotiated (ADR-075).

No named skip lives here: a probe that skipped would be a probe nobody had to run, so
this task refuses by name when the development files are absent
(@code{require-webkit!}) and @code{maak conformance-webkit} is the task that skips."
  (require-webkit! "maak webkit-probe")
  (let* ((directory (string-append (getcwd) "/reports/webkit-probe"))
         (video (string-append directory "/video.webm")))
    (mkdir-p directory)
    ;; The fixture the video check plays: generated, one second, VP8 in WebM.
    (if (not (program-on-path? "ffmpeg"))
        (log-info "no video fixture (ffmpeg is not on PATH), so the probe's video check skips by name")
        (if (zero? (status:exit-val
                    (system* "ffmpeg" "-hide_banner" "-loglevel" "error"
                             "-f" "lavfi" "-i" "testsrc=size=160x120:rate=10"
                             "-t" "1" "-c:v" "libvpx" "-b:v" "60k" "-an" "-y" video)))
            (log-info "video fixture: ~a" video)
            (log-info "no video fixture (ffmpeg failed), so the probe's video check skips by name")))
    (run (append (webkit-display)
                 (list "cargo" "run" "--locked" "--features"
                       "anansi-engine-webkit/webkit-runtime"
                       "--bin" "webkit-probe" "-p" "anansi-engine-webkit" "--"))
         #:env (append
                (list (string-append "ANANSI_CACHE_DIR=" directory)
                      (string-append "ANANSI_GUILE=" (core-interpreter))
                      (string-append "ANANSI_VIDEO=" video))
                (webkit-env))
         #:verbose? #t)))

(define (webkit)
  "Drive the real WebKitGTK engine through the whole pipeline.

The page is a real WebKitGTK page: the launcher starts the host and the core, the host
attaches a view to the WebKit adapter -- a WebView in a fixed-size, undecorated,
minimized GTK window, off-screen and out of the user's face (ADR-064) -- and the core
opens @env{ANANSI_URL}, defaulting to @code{%browse-url}, through its command
registry.  The core prints its mode line from the @code{view.*} events that page
reported, so a title in that line is a title WebKit read and not a scripted double's
answer.  No browser window opens: this is the engine and the pipeline seen from
outside it, and the window's own pane is @code{maak window}'s work.

WebKitGTK is a distribution's library rather than a pinned download (ADR-064), so
there is no cache root to name and nothing to fetch: the build carries the feature and
the machine carries the development files.  It is still optional -- @code{webkit-runtime}
is off by default and @code{maak ci} needs no WebKitGTK -- and what the task does need
is named before it starts: GTK 4.18's development files for the window's binary, which
is built beside the host because the launcher starts it as a sibling, and
@code{webkitgtk-6.0.pc} for the adapter.  With no display the run is wrapped in
@code{xvfb-run} by @code{webkit-display}, and the session's socket and cache stay
under the ignored @code{reports/} tree."
  (require-gtk-chrome! "maak webkit")
  (require-webkit! "maak webkit")
  (let ((url (or (getenv "ANANSI_URL") %browse-url)))
    (run (list "cargo" "build" "--locked" "--features" "anansi-host/webkit-runtime"
               "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
         #:verbose? #t)
    (log-info "visiting ~a in WebKitGTK" url)
    (run (append (webkit-display) (list "target/debug/anansi"))
         #:env (append
                (list (string-append "ANANSI_GUILE=" (core-interpreter))
                      (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                      "ANANSI_ENGINE=webkit"
                      (string-append "ANANSI_OPEN_URL=" url)
                      (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/webkit/cache")
                      (string-append "ANANSI_RUNTIME_DIR=" (webkit-runtime-dir)))
                (webkit-env))
         #:verbose? #t)))

(define (servo-probe)
  "Run the experimental Servo adapter's probe against real libservo.

@code{servo-probe} is the binary inside @code{anansi-engine-servo}, the same shape
@code{webkit-probe} and @code{cef-probe} have for their adapters: it attaches a view
on a software rendering surface, loads a page, reads the URL, title and load events,
evaluates a script, zooms, reads a painted frame back as pixels, types into a field,
clicks, writes a screenshot BMP, and proves the adapter's named refusals (stop and a
document-start preload).

Servo is experimental and never a release gate (M12, ADR-082): this task is the
adapter's own evidence, it needs no display and no browser binary, and it compiles
@code{libservo} 0.9 from the pinned crates on the first run.  Nothing about it is on
@code{maak ci}'s path."
  (run (list "cargo" "run" "--locked" "--features" "servo-runtime"
             "--bin" "servo-probe" "-p" "anansi-engine-servo" "--")
       #:verbose? #t))

(define (servo)
  "Drive the experimental Servo engine through the whole pipeline.

The page is a real @code{libservo} page: the launcher starts the host and the core,
the host attaches a view to the experimental adapter -- a libservo WebView on a
software rendering surface, off-screen in the host -- and the core opens
@env{ANANSI_URL}, defaulting to @code{%browse-url}.  The core prints its mode line
from the @code{view.*} events that page reported, so a title in that line is a title
Servo read.

Servo is experimental and never a release gate (M12, ADR-082): the adapter builds
@code{libservo} 0.9, several of its capabilities are named refusals, and the host
says so on the session's first use.  No display is needed: the page renders on the
software surface and its pixels reach the window through the page surface as the
other off-screen adapters' do (ADR-044)."
  (require-gtk-chrome! "maak servo")
  (let ((url (or (getenv "ANANSI_URL") %browse-url)))
    (run (list "cargo" "build" "--locked" "--features" "anansi-host/servo-runtime"
               "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
         #:verbose? #t)
    (log-info "visiting ~a in the experimental Servo engine" url)
    (run (list "target/debug/anansi")
         #:env (list (string-append "ANANSI_GUILE=" (core-interpreter))
                     (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                     "ANANSI_ENGINE=servo"
                     (string-append "ANANSI_OPEN_URL=" url)
                     (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/servo/cache")
                     (string-append "ANANSI_RUNTIME_DIR=" (servo-runtime-dir)))
         #:verbose? #t)))

(define (demo)
  "Run the whole pipeline once, with the scripted double, and print the session.

This is the minimal running example: the real launcher starts the real host and the
real Guile core, the core opens @code{%demo-url} through its command registry, the
host attaches a view to a display backend, the scripted double reports the load, and
the core applies the four @code{view.*} events, prints the mode line and quits with
the same @code{quit} command @code{C-x C-c} will run.

@code{ANANSI_ENGINE=mock} is what makes it runnable today: the Chromium adapter is
M0-06, so what the demo proves is the pipeline and not the engine -- handshake,
@code{view.create}, @code{view.command navigate}, the three events, and a clean end.
The interpreter is named for the same reason the suites name it: the core cannot start
without one that can load @code{(json)}.

Not part of @code{ci}: a demo is a thing to look at, not a claim to assert.  The claim
is @code{host/crates/anansi-host/tests/demo.rs}, which starts the same binary and
asserts the same transcript.

The window's binary is built here even though no window opens -- the launcher starts
it beside the host -- so a machine without GTK 4.18's development files gets a named
refusal instead of a build log (README.md, the architecture's requirements)."
  (require-gtk-chrome! "maak demo")
  (run (list "cargo" "build" "--locked" "--bins"
             "-p" "anansi-host" "-p" "anansi-chrome")
       #:verbose? #t)
  (run (list "target/debug/anansi")
       #:env (list (string-append "ANANSI_GUILE=" (core-interpreter))
                   "ANANSI_CORE_DIR=core"
                   "ANANSI_ENGINE=mock"
                   (string-append "ANANSI_RUNTIME_DIR=" (demo-runtime-dir)))
       #:verbose? #t))

(define (chosen-engine)
  "Return the engine @env{ANANSI_ENGINE} names for `browse' and `window'.

Unset or empty means =chromium=, which is what `anansi` defaults to.  =webkit= is the
other real engine (ADR-064).  The tasks that only have one engine -- `maak cef',
`maak webkit' -- name it themselves; these two can drive either, so a WebKit session
is @code{ANANSI_ENGINE=webkit maak window}."
  (let ((name (named-env "ANANSI_ENGINE")))
    (if name name "chromium")))

(define (require-known-engine! task engine)
  "Refuse TASK when ENGINE is not =chromium=, =webkit= or =servo=."
  (unless (or (string=? engine "chromium")
              (string=? engine "webkit")
              (string=? engine "servo"))
    (task-error (string-append task " drives chromium, webkit or servo, not " engine)
                #:hint "Set ANANSI_ENGINE to `chromium' (the default), `webkit' or `servo' (experimental, ADR-082).")))

(define (browse)
  "Visit a page in a real engine, through the whole pipeline.

The engine is @env{ANANSI_ENGINE}, defaulting to =chromium=; =ANANSI_ENGINE=webkit=
drives WebKitGTK through the adapter of ADR-064.  The URL is @env{ANANSI_URL},
defaulting to @code{%browse-url} (https://news.ycombinator.com/).  Run it from the
environment the tree is built in -- @code{guix time-machine --channels=channels.scm
-- shell -m manifest.scm}, or any shell with the same tools.  Chromium needs
@env{ANANSI_CEF} naming the cache root the bindings find their pinned CEF
distribution in (ADR-041; @code{maak cef} proves it works); WebKitGTK needs its
development files on pkg-config's path, which the pinned Guix shell carries.

What happens: the launcher starts the host and the core, the core opens the URL
through its command registry, the host drives the engine windowless on the thread
the engine owns (ADR-042 for CEF, ADR-064 for WebKit), and the core prints the mode
line from the @code{view.*} events the real page reported.  It opens no window --
@code{maak window} is the same page in one -- so this is the engine and the
pipeline seen from outside it."
  (require-gtk-chrome! "maak browse")
  (let* ((engine (chosen-engine))
         (url (or (getenv "ANANSI_URL") %browse-url)))
    (require-known-engine! "maak browse" engine)
    (cond
      [(string=? engine "chromium")
       (let ((root (cef-root)))
         (unless root
           (task-error "no CEF distribution is named, so there is no Chromium to visit a page in"
                       #:hint "Set ANANSI_CEF to the cache root the bindings find their pinned distribution in (ADR-041), or run `maak cef-fetch` to fill the standard cache."))
         (run (list "cargo" "build" "--locked" "--features" "anansi-host/cef-runtime"
                    "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
              #:env (cef-build-env root)
              #:verbose? #t)
         (log-info "visiting ~a in Chromium" url)
         (run (list "target/debug/anansi")
              #:env (list (string-append "ANANSI_GUILE=" (core-interpreter))
                          (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                          "ANANSI_ENGINE=chromium"
                          (string-append "ANANSI_OPEN_URL=" url)
                          (string-append "CEF_PATH=" root)
                          (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                          (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/browse/cache")
                          (string-append "ANANSI_RUNTIME_DIR=" (browse-runtime-dir)))
              #:verbose? #t))]
      [(string=? engine "webkit")
       (require-webkit! "maak browse")
       (run (list "cargo" "build" "--locked" "--features" "anansi-host/webkit-runtime"
                  "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
            #:verbose? #t)
       (log-info "visiting ~a in WebKitGTK" url)
       (run (append (webkit-display) (list "target/debug/anansi"))
            #:env (append
                   (list (string-append "ANANSI_GUILE=" (core-interpreter))
                         (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                         "ANANSI_ENGINE=webkit"
                         (string-append "ANANSI_OPEN_URL=" url)
                         (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                         (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/browse/cache")
                         (string-append "ANANSI_RUNTIME_DIR=" (browse-runtime-dir)))
                   (webkit-env))
            #:verbose? #t)]
      ;; The experimental Servo engine (M12, ADR-082): libservo on a software
      ;; surface, off-screen in the host; no display is needed to visit a page.
      [(string=? engine "servo")
       (run (list "cargo" "build" "--locked" "--features" "anansi-host/servo-runtime"
                  "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
            #:verbose? #t)
       (log-info "visiting ~a in the experimental Servo engine" url)
       (run (list "target/debug/anansi")
            #:env (list (string-append "ANANSI_GUILE=" (core-interpreter))
                        (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                        "ANANSI_ENGINE=servo"
                        (string-append "ANANSI_OPEN_URL=" url)
                        (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/browse/cache")
                        (string-append "ANANSI_RUNTIME_DIR=" (servo-runtime-dir)))
            #:verbose? #t)]) ))

(define (window)
  "Open the browser window on a real page: the frame, the chrome, and the engine.

This is `browse', with the one thing the tree did not have: a window.  The engine is
@env{ANANSI_ENGINE}, defaulting to =chromium=; =ANANSI_ENGINE=webkit= puts the
WebKitGTK adapter behind the same window and page surface.  The host starts the
window process beside itself, tells it the frame the core laid out and the mode line
the engine's events describe, and the page loads off-screen in the engine while the
mode line reports what it said.  The page's own pixels are composited into that pane
too: the host puts every frame it takes in a page surface, and the window draws it
(ADR-034, ADR-044).  The page in it is a page you can use: clicks, the wheel, keys
and typed text go from the window to that pane's engine on the host's frame clock
(ADR-045), and the mode line follows a title the page changes while you type.  What
this task shows is the window, the frame, the chrome and the page, live.

Closing the window -- or typing @code{C-x C-c} in it -- ends the session: the host
closes the socket, the core stops through its clean `closed' path, and the launcher
stops the other process.  So this task is a session to sit in front of, not a run
that ends by itself; the URL is @env{ANANSI_URL}, defaulting to
@code{%browse-url}.

It needs what `browse' needs and one thing more: a display (or @code{xvfb-run} around
the command for a headless smoke run).  With no display the host reports what GTK
said and this task fails; it does not hang behind a window that cannot exist.  A
session whose page surface cannot be created fails the same way, before the core
connects, with the operating system's sentence: a page area with nowhere to put a
page is not a window to serve behind.

Without an engine there is still a window: @code{ANANSI_WINDOW=1 maak demo} runs the
scripted double behind the same window, which is the path the tests and a machine
with no browser use.  Both tasks build the window binary beside the host, because
the host starts it as a sibling and refuses the session when it is missing."
  (require-gtk-chrome! "maak window")
  (let* ((engine (chosen-engine))
         (url (or (getenv "ANANSI_URL") %browse-url)))
    (require-known-engine! "maak window" engine)
    (cond
      [(string=? engine "chromium")
       (let ((root (cef-root)))
         (unless root
           (task-error "no CEF distribution is named, so there is no Chromium to show in the window"
                       #:hint "Set ANANSI_CEF to the cache root the bindings find their pinned distribution in (ADR-041), run `maak cef-fetch` to fill the standard cache, or run `ANANSI_WINDOW=1 maak demo' for the scripted double."))
         (run (list "cargo" "build" "--locked" "--features" "anansi-host/cef-runtime"
                    "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
              #:env (cef-build-env root)
              #:verbose? #t)
         (log-info "opening the window on ~a in Chromium" url)
         (run (list "target/debug/anansi")
              #:env (list (string-append "ANANSI_GUILE=" (core-interpreter))
                          (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                          "ANANSI_ENGINE=chromium"
                          "ANANSI_WINDOW=1"
                          (string-append "ANANSI_OPEN_URL=" url)
                          (string-append "CEF_PATH=" root)
                          (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                          (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/window/cache")
                          (string-append "ANANSI_RUNTIME_DIR=" (window-runtime-dir)))
              #:verbose? #t))]
      [(string=? engine "webkit")
       (require-webkit! "maak window")
       (run (list "cargo" "build" "--locked" "--features" "anansi-host/webkit-runtime"
                  "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
            #:verbose? #t)
       (log-info "opening the window on ~a in WebKitGTK" url)
       (run (list "target/debug/anansi")
            #:env (append
                   (list (string-append "ANANSI_GUILE=" (core-interpreter))
                         (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                         "ANANSI_ENGINE=webkit"
                         "ANANSI_WINDOW=1"
                         (string-append "ANANSI_OPEN_URL=" url)
                         (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                         (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/window/cache")
                         (string-append "ANANSI_RUNTIME_DIR=" (window-runtime-dir)))
                   (webkit-env))
            #:verbose? #t)]
      ;; The experimental Servo engine in the window (M12, ADR-082): the page is
      ;; rendered on the software surface in the host and its frames reach the
      ;; window's page area through the page surface, as Chromium's do.
      [(string=? engine "servo")
       (run (list "cargo" "build" "--locked" "--features" "anansi-host/servo-runtime"
                  "--bins" "-p" "anansi-host" "-p" "anansi-chrome")
            #:verbose? #t)
       (log-info "opening the window on ~a in the experimental Servo engine" url)
       (run (list "target/debug/anansi")
            #:env (list (string-append "ANANSI_GUILE=" (core-interpreter))
                        (string-append "ANANSI_CORE_DIR=" (getcwd) "/core")
                        "ANANSI_ENGINE=servo"
                        "ANANSI_WINDOW=1"
                        (string-append "ANANSI_OPEN_URL=" url)
                        (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                        (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/window/cache")
                        (string-append "ANANSI_RUNTIME_DIR=" (window-runtime-dir)))
            #:verbose? #t)])))

(define (gif)
  "Film the window, its chrome and the config as the short demo GIF.

This is `scripts/demo-gif.scm --format gif' as a task.  The script starts a
private Xvfb at a fixed size and DPI, runs the real `maak window' on the core's
start page with `resources/demo/config.scm', drives the window with the chords
a person would press -- the live sites, the tab strip walked page by page, the
which-key panel under a held `C-x', `M-x' and its narrowing, `M-x ui-preset'
applying `emacs-vertical' and `chrome-glass', the frosted glass over a live page
and the same pointer menu opaque, a split, a split to the right and the windmove
chords across three panes, find in page, the visit tree, the config edited and
reloaded under the running browser so the chrome flips from dark to light and
the right-click menu becomes the Emacs + Vertico bottom prompt, and M-x devtools
opening Chrome DevTools -- captures each settled state, and assembles the *short
cut* into `reports/demo-gif/anansi-demo.gif': the scenes a README embeds, at 960
pixels wide and 12 frames a second.  Three scenes are recorded motion.

`maak video' writes the long cut of the same session as a video.  One *feature*
at a time is the script's own selection: @env{ANANSI_FILM_FEATURE} (a feature's
name, or @env{ANANSI_FILM_SCENES} for a comma-separated list of scene ids)
narrows what the task keeps, because a task takes no arguments of its own --
`ANANSI_FILM_FEATURE=devtools maak gif' writes a GIF of the DevTools scenes, and
`guile scripts/demo-gif.scm --list' names every scene and every feature.

@env{ANANSI_ENGINE} picks the engine the film drives, the same variable `maak
window' reads: `chromium' (the default) needs the pinned CEF distribution,
`webkit' needs WebKitGTK 6.0 and no CEF.  The manifest beside the GIF records
which engine made it.

Not part of `ci': a film needs a display, an engine, `ffmpeg' with `x11grab'
and `xdotool', and a gate that needed a browser would not run on a machine
without one (ADR-041).  The script itself is the authority on what is missing
(ADR-070, ADR-089): it names `ffmpeg', `xdotool', `Xvfb', a Guile that can load
`(json)' and the engine's own requirement, and it refuses with one sentence
instead of a half-started session.  `--out', `--video', `--work' and `--list'
are the script's own options, so a maintainer who wants to publish one runs it
directly rather than through this task."
  (run (list (core-interpreter) "scripts/demo-gif.scm" "--format" "gif")
       #:verbose? #t))

(define (video)
  "Film the window, the live sites and the config as the long demo video.

This is `scripts/demo-gif.scm --format video' as a task: the same session `maak
gif' films, assembled into the *long cut* -- every scene, each held a little
longer -- as H.264 at the window's own width and 30 frames a second, with the
moov atom first so a browser can start playing before it has the whole file.
It lands in `reports/demo-gif/anansi-demo.mp4', with its manifest and SHA-256
beside it.  The README shows this film; `maak gif' is its short version, and
`docs/adr/089-the-film-is-a-short-gif-a-long-video-and-one-feature-at-a-time.md'
says why there are two.

The film visits live sites -- Hacker News, a Wikipedia article, SRFI and
guix.gnu.org -- so a run needs the network, and the script checks them before
it starts and names the one that did not answer.  A run that keeps no web scene
(`ANANSI_FILM_FEATURE=devtools maak video') stays local and needs none.

@env{ANANSI_FILM_FEATURE} and @env{ANANSI_FILM_SCENES} film one feature or a
list of scenes alone, as they do for `maak gif'."
  (run (list (core-interpreter) "scripts/demo-gif.scm" "--format" "video")
       #:verbose? #t))

(define (film)
  "Film both cuts in one session: the short GIF and the long video.

This is `scripts/demo-gif.scm --format both' as a task.  One session is driven
once and both outputs are assembled from the same captures -- the GIF from the
short cut at 960 pixels, the video from the long cut at the window's width --
each with its own manifest and SHA-256 in `reports/demo-gif/'.  `maak gif' and
`maak video' are the two halves when only one is wanted."
  (run (list (core-interpreter) "scripts/demo-gif.scm" "--format" "both")
       #:verbose? #t))

(define (doc-gifs)
  "Film one short GIF per feature into `resources/docs/, for the manual.

This is `scripts/demo-gif.scm --by-feature resources/docs --gif-width 720' as a
task: one session drives every scene once and the assembler writes a GIF per
feature -- `which-key.gif', `buffers.gif', `context-menu.gif', `config.gif',
`devtools.gif', `find.gif', `glass.gif', `history.gif', `palette.gif',
`preset.gif', `start.gif', `tabs.gif', `vertical.gif', `web.gif', `zoom.gif' --
each at 720 pixels wide with its manifest and SHA-256 beside it.  They are the
clips `docs/manual.md' embeds where a paragraph describes something easier to
show than to say (ADR-090).

A feature with one scene is a two-second loop; `buffers' is the long one, a
split, an independent buffer and the four `C-x 4' commands in one clip.  The
same script films one feature into wherever with `--by-feature DIR', and one
feature as a GIF or a video with `--feature NAME'."
  (run (list (core-interpreter) "scripts/demo-gif.scm"
             "--by-feature" "resources/docs" "--gif-width" "720"
             "--work" "reports/doc-gifs")
       #:verbose? #t))

(define (reshot)
  "Re-record every film the tree publishes: the README's and the manual's.

This is the two runs a release's media needs, in order:

1. `scripts/demo-gif.scm --format both --out resources/anansi-demo.gif --video
   resources/anansi-demo.mp4' -- the long video the README embeds and the short
   GIF beside it, from one session;
2. `scripts/demo-gif.scm --by-feature resources/docs --gif-width 720' -- the
   per-feature GIFs `docs/manual.md' embeds.

Each output is written with its manifest and SHA-256, and the manifests record
the commit and the sites the film visited, so a re-shot film says when and from
what it was made.  Run it after a change a viewer would see (a chrome change, a
new command, a new engine behaviour), then `maak ci', then `maak release' and
`maak release-publish' -- `docs/hacking.md' has the checklist.  It is not part
of `maak ci': a film needs a display, a browser and the network, and the gate
needs none of the three."
  (run (list (core-interpreter) "scripts/demo-gif.scm"
             "--format" "both"
             "--out" "resources/anansi-demo.gif"
             "--video" "resources/anansi-demo.mp4")
       #:verbose? #t)
  (run (list (core-interpreter) "scripts/demo-gif.scm"
             "--by-feature" "resources/docs" "--gif-width" "720"
             "--work" "reports/doc-gifs")
       #:verbose? #t))

(define (bench)
  "Measure the walking skeleton and write the artifact M0-10 asks for.

Not part of `ci': a measurement is a report, not a gate, and a gate that timed
things would fail on a busy machine.  The binary step comes first because the
harness starts the real launcher, which starts the real host and the real core,
so those programs have to exist in the profile it looks in; then the harness
itself writes `reports/bench/walking-skeleton.json' and prints it.  The
interpreter is named here because the core cannot start without one that can
load `(json)'."
  (run (list "cargo" "build" "--release" "--locked" "--bins" "--examples"
             "-p" "anansi-host")
       #:verbose? #t)
  (run (list "cargo" "run" "--release" "--locked" "--example" "bench"
             "-p" "anansi-host")
       #:env (list (string-append "ANANSI_GUILE=" (core-interpreter)))
       #:verbose? #t))

(define %budget-gate
  "scripts/budget-gate.scm")

(define (budget)
  "Measure the walking skeleton and fail when a scenario is over its budget.

This is M7-01's local gate.  It runs `bench' -- the artifact M0-10 writes --
and then `scripts/budget-gate.scm', which compares every scenario separately
against `config/budgets.scm': startup and the IPC round trip on the input and
command side, prompt ranking and its handler, and each present backend, so a
regression names the path that moved instead of a summary.  A scenario more than
10% over its number fails; the number is a ceiling, and a pull request that means
to move it edits the baseline, which is the re-approval docs/quality.md the gates
ask for.

It is not part of `ci': the gate runs on a machine with no browser and no reason
to spend minutes on a release build, and attaching the artifact to a run is
M6-02/#28's work.  This task is the half that runs where a person is measuring."
  (bench)
  (run (list (core-interpreter) %budget-gate)
       #:env (list "GUILE_LOAD_PATH=./core:.")
       #:verbose? #t))

(define (budget-seed)
  "Prove the budget gate refuses a seeded regression in both suites.

The gate is run over a synthetic artifact whose every scenario is 1.11x its
baseline -- the first value over the 10% tolerance (1.10 is the boundary and
passes).  The task succeeds only when the gate fails every scenario: a gate that
accepted the seeded artifact would be a gate that accepts a real regression, and
this task is written to fail in exactly that case.  It needs no benchmark.

Three suites are seeded: the walking-skeleton rows, the WebKit budget rows of
M9-09 (@code{--webkit}) and the windowed WebKit rows (#48, @code{--webkit-native}).
A seeded WebKit regression that the gate accepted would be a WebKit ceiling
nobody was checking."
  (run (list (core-interpreter) %budget-gate "--seed" "1.11" "--expect-failure")
       #:env (list "GUILE_LOAD_PATH=./core:.")
       #:verbose? #t)
  (run (list (core-interpreter) %budget-gate "--webkit" "--seed" "1.11" "--expect-failure")
       #:env (list "GUILE_LOAD_PATH=./core:.")
       #:verbose? #t)
  (run (list (core-interpreter) %budget-gate "--webkit-native" "--seed" "1.11" "--expect-failure")
       #:env (list "GUILE_LOAD_PATH=./core:.")
       #:verbose? #t))

;; Where `maak bench-webkit' writes its artifact: beside the walking skeleton's,
;; so the gate's `--webkit' mode reads it with no path argument.
(define %webkit-bench-artifact
  "reports/bench/webkit.json")

;; Where `maak bench-webkit-native' writes the windowed session's artifact (#48),
;; so the gate's `--webkit-native' mode reads it with no path argument.
(define %webkit-native-bench-artifact
  "reports/bench/webkit-native.json")

(define (bench-webkit)
  "Measure the WebKit adapter's paths and fail when a scenario is over its budget.

This is M9-09's gate.  @code{maak bench} measures the host seams with the
scripted double; this task measures the real WebKitGTK adapter (ADR-064,
ADR-072) and writes its own artifact, @code{reports/bench/webkit.json}.  The
example @code{host/crates/anansi-host/examples/webkit_bench.rs} is built in
release with the @code{webkit-runtime} feature and measures, at 1280x720 and
scale 1.0: a fresh view's first frame (attach, navigate, load and the first
resampled snapshot); a dirty frame to its delivered snapshot on a loaded view;
typed text and a click delivered on the host's 16 ms frame clock to the next
frame (@code{anansi_host::serve::FRAME_INTERVAL}); one view's attach and destroy;
a memory soak over two views navigated @code{ANANSI_SOAK_NAVIGATIONS} times
(200 by default); and the attach/destroy churn soak of 60 views, each attached,
loaded, framed and destroyed, sampled every 10 cycles -- both soaked by the
M7-02 rule: the process tree's resident set, judged against the 15% threshold.

Then @code{scripts/budget-gate.scm --webkit} compares every WebKit row of the
artifact against @code{config/budgets.scm}'s @code{webkit-scenarios} separately,
with the same 10% tolerance the walking-skeleton gate uses: a regression names
the @code{webkit.<path>} row, and a scenario the artifact skipped fails as
@code{UNMEASURED}.

It is not part of @code{ci}: @code{webkit-runtime} is off by default and the gate
may need no WebKit.  Two things make this task skip with a named sentence instead
of failing: a machine without @code{webkitgtk-6.0.pc} on pkg-config's path, and a
machine with no display (@env{DISPLAY}/@env{WAYLAND_DISPLAY}) and no
@code{xvfb-run}.  When the harness itself prints @code{skipped:} because GTK
cannot open the display it was given, it writes no artifact, and this task
compares no budget and says so: a skip is named, never a measured number.  The CI
workflow runs this task as its own job."
  (cond
    [(not (webkit-dev-available?))
     (log-info "skipped: no WebKitGTK 6.0 development files are on pkg-config's path (webkitgtk-6.0.pc is missing), so the WebKit budgets cannot be measured (M9-09; install the webkitgtk-6.0 development files or use the pinned Guix shell)~%")]
    [(not (webkit-view-display))
     (log-info "skipped: no display (DISPLAY or WAYLAND_DISPLAY) and no xvfb-run, so a WebKitGTK view cannot be mapped or snapshotted and the WebKit budgets cannot be measured (ADR-064)~%")]
    [else
     (let ((artifact (string-append (getcwd) "/" %webkit-bench-artifact)))
       ;; A stale artifact from an earlier run must not be read as this run's
       ;; measurement: the harness writes the file only when it measured, so
       ;; deleting it first is what tells a skip from a number.
       (when (file-exists? artifact)
         (delete-file artifact))
       (run (list "cargo" "build" "--release" "--locked"
                  "--features" "anansi-host/webkit-runtime"
                  "--example" "webkit_bench" "-p" "anansi-host")
            #:verbose? #t)
       (run (append (webkit-view-display)
                    (list "target/release/examples/webkit_bench"))
            #:env (webkit-env)
            #:verbose? #t)
       (if (file-exists? artifact)
           (run (list (core-interpreter) %budget-gate "--webkit")
                #:env (list "GUILE_LOAD_PATH=./core:.")
                #:verbose? #t)
           (log-info "the WebKit bench printed a named skip and wrote no artifact; no WebKit budget was compared~%")))]))

(define (bench-memory)
  "Measure what twenty real Chromium tabs cost and what suspending nineteen releases.

This is M1-10's number: the harness starts the real @code{anansi-host} with
the @code{cef-runtime} feature, completes the real IPC handshake, creates and
navigates twenty views, samples the resident set of the host's whole process
tree from @code{/proc}, sends @code{view.suspend} for nineteen of them, and
samples again once the tree stops shrinking.  It writes
@code{reports/bench/memory-20-tabs.json} and exits non-zero when suspending
released less than one MiB or no process exited.  The browser is the pinned CEF
distribution: @code{ANANSI_CEF}, or the standard cache root when it is present.
A checkout without one gets a named skip, the same rule as @code{maak cef}
(ADR-041); a non-skipped green run of this task must mean Chromium ran.

Not part of @code{ci}: a measurement is a report, not a gate, and it needs a
340 MB browser.  @code{maak ci} still proves the lifecycle model, the suspend
and resume events, and the idle policy without one."
  (let ((root (cef-root)))
    (if (not root)
        (log-info "skipped: no CEF distribution is named and the standard cache root does not exist, so there is no pinned CEF distribution to measure (ADR-041)~%")
        (begin
          (run (list "cargo" "build" "--locked" "--features" "anansi-host/cef-runtime"
                     "--bins" "--examples" "-p" "anansi-host")
               #:env (cef-build-env root)
               #:verbose? #t)
          (run (list "target/debug/examples/memory")
               #:env (cef-run-env root)
               #:verbose? #t)))))

(define (build-cef-probe root)
  (run (list "cargo" "build" "--locked" "--features" "cef-runtime"
             "--bin" "cef-probe" "-p" "anansi-engine-chromium-cef")
       #:env (cef-build-env root)
       #:verbose? #t))

(define (soak)
  "Run the thousand-navigation memory soak M7-02 asks for.

The harness starts the real @code{anansi-host} with @code{cef-runtime}, opens two
views, navigates them a thousand times in total, samples the resident set and
process count of the whole process tree every fifty navigations, and suspends and
resumes the background view at 250, 500 and 750.  It writes
@code{reports/bench/soak-1000.json} and exits non-zero when memory grew more than
15% over its first sample (naming the growth) or a suspend round released less
than a MiB.  @env{ANANSI_SOAK_NAVIGATIONS} shortens the run for development; the
artifact is named after the count it actually did.

The browser is the pinned CEF distribution: @env{ANANSI_CEF}, or the standard
cache root when it is present.  A checkout without one gets a named skip, the same
rule as @code{maak bench-memory} (ADR-041).  Not part of @code{ci}: a soak is a
report, and it needs a browser; the verdict's arithmetic is unit-tested in
@code{ci}, and the nightly schedule is #28's runner."
  (let ((root (cef-root)))
    (if (not root)
        (log-info "skipped: no CEF distribution is named and the standard cache root does not exist, so there is no pinned CEF distribution to soak (ADR-041)~%")
        (begin
          (run (list "cargo" "build" "--locked" "--features" "anansi-host/cef-runtime"
                     "--bins" "--examples" "-p" "anansi-host")
               #:env (cef-build-env root)
               #:verbose? #t)
          (run (list "target/debug/examples/soak")
               #:env (cef-run-env root)
               #:verbose? #t)))))

(define (cef-run-env root)
  (append (cef-build-env root)
          (list (string-append "ANANSI_CEF=" root)
                (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/cef"))))

(define (cef)
  "Run the real Chromium adapter against a real browser, through the engine contract.

This is M0-06's probe: it builds @code{anansi-engine-chromium-cef} with its
@code{cef-runtime} feature and runs @code{cef-probe}, which attaches a windowless
view, loads a @code{data:} URL, checks the three @code{view.*} facts it reports,
evaluates a script, waits for a frame, types into a field, and holds a page open
with a local server, stops the load and requires a terminal load event.  The
stop-only command is @code{cef-stop}.

Not part of @code{ci}: CEF is a pinned 340 MB runtime and a checkout without one
must still be able to run the gate (ADR-041).  What makes it runnable is a cache
root holding the distribution -- @env{ANANSI_CEF}, @env{CEF_PATH}, or the
standard cache @code{cef-fetch} fills; without one this task says so and skips
with a named reason, because a browser that is not there is not a passing test."
  (let* ((root (cef-root))
         (video (string-append (getcwd) "/reports/cef/video.webm"))
         (probe-env (and root
                         (append (cef-run-env root)
                                 (list (string-append "ANANSI_VIDEO=" video))))))
    (if root
        (begin
          (build-cef-probe root)
          ;; A one-second video fixture, so the probe can play something.  Generated
          ;; rather than committed, and skipped with a sentence when `ffmpeg` is not on
          ;; the machine (README.md, the testing and CI chapter).
          (if (zero? (status:exit-val
                      (system* "ffmpeg" "-hide_banner" "-loglevel" "error"
                               "-f" "lavfi" "-i" "testsrc=size=160x120:rate=10"
                               "-t" "1" "-c:v" "libvpx" "-b:v" "60k" "-an" "-y" video)))
              (log-info "video fixture: ~a" video)
              (log-info "no video fixture (ffmpeg failed), so playback is skipped"))
          (run (list "target/debug/cef-probe") #:env probe-env #:verbose? #t)
          ;; The whole pipeline, with the real engine: the launcher starts the real host
          ;; and the real core, the core opens a page through its command registry, the
          ;; host drives Chromium, and the three `view.*` events come back as the mode
          ;; line.  This is M0-06's *done when* minus video.
          (run (list "cargo" "build" "--locked" "--features" "cef-runtime"
                     "--bins" "-p" "anansi-host")
               #:env (cef-build-env root)
               #:verbose? #t)
          (run (list "target/debug/anansi")
               #:env (list (string-append "ANANSI_GUILE=" (core-interpreter))
                           "ANANSI_CORE_DIR=core"
                           "ANANSI_ENGINE=chromium"
                           (string-append "CEF_PATH=" root)
                           (string-append "LD_LIBRARY_PATH=" (cef-ld-library-path))
                           (string-append "ANANSI_CACHE_DIR=" (getcwd) "/reports/cef")
                           (string-append "ANANSI_RUNTIME_DIR=" (getcwd) "/reports/cef/runtime")
                           (string-append "ANANSI_OPEN_URL=" %cef-demo-url))
               #:verbose? #t))
      (log-info "skipped: no CEF distribution is named and the standard cache root does not exist, so there is no pinned distribution to drive (ADR-041; `maak cef-fetch' fills the standard cache)~%"))))

(define (cef-stop)
  "Run the stop-only CEF probe, or skip it with a named reason.

@code{cef-stop-probe} is plain @code{std}: it checks @code{ANANSI_CEF} before
CEF's libraries are loaded, prints the skip README.md, the testing and CI chapter asks for, and
exits successfully.  With a distribution it builds @code{cef-probe} and runs
@code{cef-probe --stop-only}, which holds a local page open, stops the load and
requires a terminal load event.

The distribution comes from @code{cef-root}, the same answer every other CEF task
reads, and it is handed to the probe as @env{ANANSI_CEF} -- the probe is what
decides whether there is a skip, so a root found in the standard cache has to
travel as a name.  This task is the command-level way to reach the skip without a
CEF runtime; @code{maak cef} also skips, but this task runs only the stop proof."
  (let ((root (cef-root)))
    ;; The wrapper has no CEF dependency, so this build works on every checkout.
    (run (list "cargo" "build" "--locked" "--bin" "cef-stop-probe")
         #:verbose? #t)
    (when root
      (build-cef-probe root))
    (run (list "target/debug/cef-stop-probe")
         #:env (if root (cef-run-env root) '())
         #:verbose? #t)))

(define (tor-exit)
  "Ask a real Chromium view, behind a Tor SOCKS5 proxy, for its exit.

@code{host/crates/engine-chromium-cef/tests/tor_exit.rs} attaches a view, points it at
@code{127.0.0.1:9050}, loads @code{https://check.torproject.org/api/ip} and requires the
answer to say @code{\"IsTor\":true}.  The page is the check: a request that went around
the proxy would not report an exit, and a proxy that is not Tor would not call itself
one.

The test needs a daemon and the public network, so it is not a step of
@code{conformance-chromium}.  It skips by name when nothing listens at
@code{127.0.0.1:9050}, and this task skips by name when there is no pinned distribution;
a machine without Tor therefore says so instead of passing the check by accident.  Run
the daemon first, with its SOCKS port at the default 9050."
  (let ((root (cef-root)))
    (if (not root)
        (log-info "skipped: no pinned CEF distribution is named and the standard cache root does not exist, so the Tor exit check cannot run (ADR-041; `maak cef-fetch' fills the standard cache)~%")
        (run (list "cargo" "test" "--locked" "--features" "cef-runtime"
                   "--test" "tor_exit" "-p" "anansi-engine-chromium-cef" "--" "--nocapture")
             #:env (cef-run-env root)
             #:verbose? #t))))

(define (cef-fetch)
  "Fetch the pinned CEF distribution into the cache root, without starting a browser.

The download is not this file's code: @code{cef-dll-sys}'s build script reads
@env{CEF_PATH}, asks the CEF index for the version the crate pins, fetches the
archive, verifies its SHA-1, unpacks it under the root, writes the
@code{archive.json} that every later build checks, and copies the runtime files
beside the binaries.  So this task names the root and runs the smallest build that
reaches that script: the adapter's own library with @code{cef-runtime} on.

The root is @code{cef-root}'s answer, except that the standard cache is created
here rather than only accepted -- fetching is what this task is for, so a machine
that never fetched a distribution gets the standard root (ADR-041) instead of a
refusal.  @env{ANANSI_CEF} and @env{CEF_PATH} still win, so a distribution can
be kept somewhere else.

A second run over a complete cache downloads nothing and needs no network: the
build script reruns on @env{CEF_PATH} and on the distribution directory, and both
are unchanged.  The first one needs the network and a few minutes.

What it leaves on disk, so the size is not a surprise: the verified archive (about
340 MB) beside the unpacked distribution (about 1.6 GB, unstripped), and the
runtime files the same build script copies into @code{target/debug} -- about
3.5 GB in all on a first fetch.  Nothing here needs a display, and nothing here
needs the core.

It fails when the fetch fails.  A cache task that printed success without a
distribution would be one nobody could trust, so a build that comes back without
@code{libcef.so} under the root is an error here and not a warning.
@code{cef-stop} is the cheapest proof that what landed actually runs; if the size
or the location is wrong, the reader is one wrong variable away from downloading
it again."
  (let ((root (or (named-cef-root) (standard-cef-root))))
    (log-info "fetching the pinned CEF distribution into ~a" root)
    (run (list "cargo" "build" "--locked" "--features" "cef-runtime"
               "--lib" "-p" "anansi-engine-chromium-cef")
         #:env (cef-build-env root)
         #:verbose? #t)
    (unless (cef-distribution? root)
      (task-error "the CEF build finished without leaving a distribution under the cache root"
                  #:hint (string-append "nothing was fetched into " root
                                        ", so check that the network reaches the CEF index and run `maak cef-fetch` again; a `.so` three levels down is what this task looks for")))
    (log-info "the pinned distribution is in ~a~%export ANANSI_CEF=~a~%"
              root root)))

(define (bakeoff)
  "Measure `native' against `texture' and write M0-11's artifact.

Both display backends are driven through the same workload -- attach, 300
presents, 300 forwarded keys, 300 wheel events -- by the scripted double, and the
artifact carries each seam's cost, the two capability sets side by side, and the
tree's own size.  ADR-034 is where the numbers and the chosen default are read
together; this task is how they are produced, reproducibly and without an engine.

Not part of `ci': a measurement is a report, not a gate, and a gate that timed
things would fail on a busy machine.  The binary step comes first because the
example is what writes the artifact, and `maak ci' still proves the module's own
unit tests."
  (run (list "cargo" "build" "--locked" "--examples" "-p" "anansi-host")
       #:verbose? #t)
  (run (list "cargo" "run" "--locked" "--example" "bakeoff" "-p" "anansi-host")
       #:verbose? #t))

;; ====== The release ritual (M8-05, ADR-026) ======

;; The repository layout's tooling note promised a `maak release' that runs the ritual --
;; version source, version copies, changelog, gate, tag, push, forge release --
;; and left it unbuilt while snapshots were cut by hand.  These four tasks are
;; that promise's first complete slice: `scripts/release.scm' owns the checks,
;; the deterministic artifacts and the SBOM, and each task is one named step so
;; a maintainer runs the step they mean and nothing pushes by accident.
;;
;;   maak release-check     the version copies agree (Cargo.toml, the core,
;;                           guix.scm, default.nix, the Debian changelog, the
;;                           Void template, the Flatpak's AppStream metadata,
;;                           the notes) and a tag points where it should
;;   maak release-dry-run   write the artifacts twice and require identical bytes
;;   maak release           check, dry-run, and create the annotated tag and notes
;;   maak release-publish   push the trunk and the tag and create the GitHub release
;;
;; Since v0.31.0 the releases themselves were cut by hand before `maak release`
;; existed; the next one is cut by these tasks, which is M8-05's *done when*:
;; "the tag and the notes are created by the task, not by hand".
(define %release-script
  "scripts/release.scm")

(define (release-step step)
  "Run the release script's STEP with the core on the load path."
  (run (list (core-interpreter) %release-script step)
       #:env (list "GUILE_LOAD_PATH=./core:.")
       #:verbose? #t))

(define (release-check)
  "Fail when the version copies or the release notes disagree.

The copies are @code{Cargo.toml}'s @code{[workspace.package]} version, the core's
@code{anansi-version}, @code{guix.scm}'s and @code{default.nix}'s package
versions, the Debian changelog's upstream version, the Void template's
@code{version=} line, the Flatpak's AppStream metadata's newest release, the
Emacs client's version and the release-notes entry; a tag for the version, when
it exists, must point at
@code{HEAD}.  A mismatch names the file and both values."
  (release-step "check"))

(define (release-dry-run)
  "Write the release artifacts twice and fail unless they are byte-identical.

The artifacts are a source tarball from @code{git archive} gzipped with
@code{-n}, a CycloneDX 1.5 SBOM of the cargo packages and the pinned siblings,
the release notes as Markdown and a manifest naming each with its size and
sha256.  They are written under the git-ignored @code{reports/release/} and
nothing is tagged or pushed."
  (release-step "dry-run"))

(define (release)
  "Cut the release: checks, dry run, and the annotated tag and notes.

The tag's subject and body come from the version's entry in
@code{docs/release-notes.md}; the notes are rendered to Markdown for the forge
release.  Nothing is pushed: @code{maak release-publish} is the step that
publishes."
  (release-step "cut"))

(define (release-publish)
  "Publish the release: push the trunk and the tag, and create the GitHub release.

Refuses unless the working tree is clean, the tag points at @code{HEAD} and the
release does not exist yet; the release body is the notes @code{maak release}
wrote."
  (release-step "publish"))

;; ====== Packaging (M8-01) ======

;; `guix.scm' and `default.nix' are the same program for two package managers,
;; and both install the same tree: the three binaries beside each other, the core
;; and the configuration vocabulary on Guile's site path, a desktop entry, and a
;; launcher *wrapped* so that an installed `anansi' finds the store's core and the
;; store's interpreter instead of looking for `core' in the current directory.
;;
;; Two tasks and one smoke test, because the two tools are not always both on a
;; machine: each task prints a named skip when its tool is absent (README.md,
;; The testing and CI chapter -- a skip that is silent is a pass nobody earned).
;;
;; What the smoke test is: the installed launcher's own answers.  `anansi
;; --version' runs the *core* (`(anansi api)' reads `%version' at run time), so it
;; fails unless the wrapper, the load path, guile and `(json)' are all right;
;; `anansi-host --version' proves the sibling the launcher starts is installed
;; beside it (ADR-043); and `anansi --doctor' prints the host's JSON report, which
;; proves the report the tree derives from the platform trait still answers from a
;; store path.  None of the three needs a display, an engine or a network.
(define (declared-version)
  "Return the version @code{[workspace.package]} in Cargo.toml names, or #f."
  (let ((text (call-with-input-file "Cargo.toml" get-string-all)))
    (let loop ((lines (string-split text #\newline)) (in-package? #f))
      (cond
        [(null? lines) #f]
        [(string-prefix? "[" (string-trim-both (car lines)))
         (loop (cdr lines)
               (string=? (string-trim-both (car lines)) "[workspace.package]"))]
        [(and in-package? (string-prefix? "version" (string-trim (car lines))))
         (let* ((parts (string-split (car lines) #\")))
           (and (>= (length parts) 2) (cadr parts)))]
        [else (loop (cdr lines) in-package?)]))))

(define (captured-line program . arguments)
  "Run PROGRAM with ARGUMENTS and return its first line of output, trimmed.

The exit status is not read: every caller here asks a program that answers or
fails, and a failure falls through to the comparison that names both values --
which is a better sentence than \"exit 1\"."
  (let* ((port (apply open-pipe* OPEN_READ program arguments))
         (line (read-line port)))
    (close-pipe port)
    (if (eof-object? line) "" (string-trim-both line))))

(define (captured-output program . arguments)
  "Run PROGRAM with ARGUMENTS and return its whole output as one string.

@code{captured-line} reads the first line, which is what a version answer is;
this reads all of it, which is what a JSON report is."
  (let* ((port (apply open-pipe* OPEN_READ program arguments))
         (text (get-string-all port)))
    (close-pipe port)
    text))

(define (engine-available? engines-json name)
  "Return #t when an @code{anansi --engines} report says NAME is available.

The report is a JSON list of one object per engine, each with @code{name},
@code{available} and a @code{reason}; the question is whether NAME's entry
answers @code{true}.  It is read as text rather than as JSON because the answer
this task wants is one field of one object, and a report that cannot be parsed
is a report that does not say the engine is available."
  (let ((marker (string-contains engines-json (format #f "\"name\": \"~a\"" name))))
    (and marker
         (let ((entry (substring engines-json marker
                                 (min (string-length engines-json)
                                      (+ marker 400)))))
           (and (string-contains entry "\"available\": true") #t)))))

(define (chromium-available? engines-json)
  "Return #t when an @code{anansi --engines} report says chromium is available."
  (engine-available? engines-json "chromium"))

(define (package-smoke package out)
  "Check that the installed PACKAGE at OUT answers as this tree declares.

Four questions, each of which fails for a different reason: the launcher's
version (which runs the core, so it proves the wrapper and the load path), the
host's version (which proves the sibling binary), the doctor report (which proves
the platform report answers from a store path), and @code{anansi --engines}
(which proves the packaged launcher ships an engine -- chromium, since M8-06 made
the pinned CEF runtime a package, ADR-088 -- out of the store it was installed
from, with no cache and no network)."
  (let* ((anansi (string-append out "/bin/anansi"))
         (host (string-append out "/bin/anansi-host"))
         (expected (declared-version)))
    (unless expected
      (task-error "Cargo.toml names no version in [workspace.package]"
                  #:hint "The package smoke test compares the installed launcher's version with it."))
    (let ((launcher-version (captured-line anansi "--version"))
          (host-version (captured-line host "--version")))
      (unless (string-contains launcher-version expected)
        (task-error (string-append package ": the installed launcher says \"" launcher-version
                                   "\" and this tree is " expected)
                    #:hint "The wrapper's ANANSI_CORE_DIR, ANANSI_GUILE or GUILE_LOAD_PATH is wrong, or the core was not installed."))
      (unless (string-contains host-version expected)
        (task-error (string-append package ": the installed host says \"" host-version
                                   "\" and this tree is " expected)
                    #:hint "anansi-host is installed beside the launcher from the same store path; check the install phase."))
      (log-info "anansi --version: ~a" launcher-version)
      (log-info "anansi-host --version: ~a" host-version))
    (unless (zero? (status:exit-val (system* anansi "--doctor")))
      (task-error (string-append package ": the installed `anansi --doctor` refused")
                  #:hint "The doctor report is the host's; a refusal here is a sentence to read above."))
    ;; M8-06 (#43, ADR-088): the packaged launcher must ship a browser.  The
    ;; question is asked of the installed `anansi`, whose wrapper names the CEF
    ;; distribution the package depends on; a run answered by ~/.cache/anansi/cef
    ;; would be the cache answering, not the package.
    (let ((engines (captured-output anansi "--engines")))
      (unless (chromium-available? engines)
        (task-error (string-append package ": the installed launcher does not report Chromium available")
                    #:hint (string-append "The package links `anansi-host/cef-runtime' and its wrapper exports ANANSI_CEF pointing at the anansi-cef input (ADR-088).  What `anansi --engines` answered:\n" engines)))
      (log-info "anansi --engines: chromium is available from ~a" out))
    (log-info "anansi --doctor answered from ~a" out)))

(define (guix-package)
  "Build the Guix package and smoke the installed launcher.

@code{guix time-machine --channels=channels.scm -- build -f guix.scm}, and not a
plain @code{guix build}: the package needs Rust 1.92 or newer (gtk4-rs 0.11's
MSRV), and a Guix release that still ships 1.85 stops in the build phase with
\"rustc 1.85.1 is not supported\".  The pin in channels.scm is the same one
@code{maak ci} runs in, so the package is built by the toolchain the gate uses.

What it installs: @code{bin/anansi}, @code{bin/anansi-host} and
@code{bin/anansi-window}; the core and the configuration vocabulary on Guile's
site path under @code{share/guile/site/3.0}; a desktop entry and an icon; the
pinned CEF runtime's resources beside the binaries (links into the
@code{anansi-cef} store path, M8-06, ADR-088); and a wrapper for the launcher
that names the store's core, interpreter, load path and the CEF distribution
(@code{ANANSI_CEF}).

The smoke test then asks the installed program four questions -- its version,
the host's version, @code{--doctor}, and @code{--engines} reporting Chromium
available from the store, with no cache in the picture (ADR-088) -- and a
machine without @code{guix} gets a named skip."
  (if (not (program-on-path? "guix"))
      (log-info "skipped: guix is not on PATH, so the Guix package cannot be built here (the recipe is guix.scm)~%")
      (let* ((build-log "reports/packaging/guix-build.log")
             (_ (system* "mkdir" "-p" "reports/packaging"))
             (port (open-output-file build-log))
             (status (parameterize ((current-output-port port)
                                    (current-error-port port))
                       (system* "guix" "time-machine" "--channels=channels.scm" "--"
                                "build" "-f" "guix.scm" "-v1"))))
        (close-output-port port)
        (unless (zero? status)
          (task-error "the Guix package did not build"
                      #:hint (string-append "The whole build log is " build-log
                                            "; the last lines it wrote are above.")))
        (let* ((port (open-input-pipe "guix time-machine --channels=channels.scm -- build -f guix.scm"))
               (out (string-trim-both (get-string-all port)))
               (status (close-pipe port)))
          (unless (zero? status)
            (task-error "guix build did not answer with a store path"
                        #:hint "The package built in the first step; the second call only names it (it is a cache hit)."))
          (log-info "guix package: ~a" out)
          (package-smoke "the Guix package" out)))))

(define (nix-package)
  "Build the Nix package and smoke the installed launcher.

@code{nix build .#anansi} builds @code{default.nix} -- the same tree the Guix
package installs -- and the smoke test is the same four questions.  The flake's
own @code{checks.anansi-smoke} asks the versions and the @code{--engines}
question from inside a derivation, so a machine that runs @code{nix flake check}
gets them without this task.

A machine without @code{nix} gets a named skip."
  (if (not (program-on-path? "nix"))
      (log-info "skipped: nix is not on PATH, so the Nix package cannot be built here (the recipe is default.nix, exposed by flake.nix)~%")
      (let* ((build-log "reports/packaging/nix-build.log")
             (_ (system* "mkdir" "-p" "reports/packaging"))
             (port (open-output-file build-log))
             (status (parameterize ((current-output-port port)
                                    (current-error-port port))
                       (system* "nix" "build" ".#anansi" "--no-link" "--print-out-paths"))))
        (close-output-port port)
        (unless (zero? status)
          (task-error "the Nix package did not build"
                      #:hint (string-append "The whole build log is " build-log
                                            "; `nix build .#anansi' runs the same thing directly.")))
        (let* ((port (open-input-pipe "nix build .#anansi --no-link --print-out-paths"))
               (out (string-trim-both (get-string-all port)))
               (status (close-pipe port)))
          (unless (zero? status)
            (task-error "nix build did not answer with a store path"
                        #:hint "The package built in the first step; the second call only names it."))
          (log-info "nix package: ~a" out)
          (package-smoke "the Nix package" out)))))

;; ====== Distribution packages (M8-07, #44) ======
;;
;; `packaging/debian/anansi/debian' and `packaging/void/anansi/template' are the
;; distribution recipes.  Both build the WebKitGTK engine (a system library) and
;; install the same layout through `scripts/install.scm --destdir', without the
;; pinned CEF runtime the Guix and Nix recipes carry.  `maak debian-package'
;; builds the .deb and smokes the tree extracted from it; `maak void-package'
;; builds the template through an xbps-src checkout and checks the package's
;; version.  Each prints a named skip when its tool is absent, so `maak ci' and
;; the packaging CI job stay green on a machine that carries neither tool.

;; The layout both distribution recipes install through scripts/install.scm.
;; The paths are relative to the package prefix (`/usr' in both recipes) and a
;; missing one is a package that would fail on a clean machine.
(define %distribution-layout
  '("bin/anansi" "bin/anansi.real" "bin/anansi-host" "bin/anansi-host.real"
    "bin/anansi-window" "bin/anansi-window.real"
    "share/guile/site/3.0/anansi/api.scm"
    "share/guile/site/3.0/config/key-specs.scm"
    "share/guile/site/3.0/config/budgets.scm"
    "share/guile/site/3.0/siblings/pins.scm"
    "lib/guile/3.0/site-ccache/anansi/api.go"
    "share/applications/anansi.desktop"
    "share/icons/hicolor/256x256/apps/anansi.png"
    "share/metainfo/anansi.metainfo.xml"
    "share/doc/anansi/README.md"
    "share/doc/anansi/LICENSE"
    "share/doc/anansi/manual.md"))

;; Where the chosen interpreter finds guile-json: (LOAD COMPILED), either empty.
;; The wrapper `scripts/install.scm' writes asks the interpreter the same
;; question, so a package extraction smoked outside its wrapper gets the same
;; two paths the installed launcher would export.
(define (guile-json-sites guile)
  (let* ((expression
          (string-append
           "(use-modules (ice-9 format) (srfi srfi-1))"
           " (let ((find-it (lambda (paths name)"
           " (find (lambda (dir) (file-exists? (string-append dir \"/\" name))) paths))))"
           " (format #t \"~a|~a\""
           " (or (find-it %load-path \"json.scm\") \"\")"
           " (or (find-it %load-compiled-path \"json.go\") \"\")))"))
         (parts (string-split (captured-output guile "-c" expression) #\|)))
    (list (if (pair? parts) (car parts) "")
          (if (pair? (cdr parts)) (cadr parts) ""))))

;; The environment variables that let a package's real launcher run from an
;; extracted tree at ROOT whose logical prefix is PREFIX.  The installed wrapper
;; hard-codes that prefix, so the smoke sets the four variables the wrapper would
;; export and names the host beside the real launcher (its wrapper hard-codes the
;; prefix too).
(define (distribution-env root prefix guile)
  (let* ((json (guile-json-sites guile))
         (site (string-append root prefix "/share/guile/site/3.0"))
         (ccache (string-append root prefix "/lib/guile/3.0/site-ccache"))
         (load (string-join
                (filter (lambda (path) (not (string-null? path)))
                        (list site (car json)))
                ":"))
         (compiled (string-join
                    (filter (lambda (path) (not (string-null? path)))
                            (list ccache (cadr json)))
                    ":")))
    (list (string-append "ANANSI_GUILE=" guile)
          (string-append "ANANSI_CORE_DIR=" site "/anansi")
          (string-append "ANANSI_HOST=" root prefix "/bin/anansi-host.real")
          (string-append "GUILE_LOAD_PATH=" load)
          (string-append "GUILE_LOAD_COMPILED_PATH=" compiled))))

;; Run PROGRAM with ARGUMENTS under ENV (a list of VAR=value strings) and
;; return its whole output and exit code, as two values.
(define (run-with-env env program . arguments)
  (let* ((port (apply open-pipe* OPEN_READ "env"
                      (append env (cons program arguments))))
         (text (get-string-all port))
         (status (close-pipe port)))
    (values text (status:exit-val status))))

;; The first line of TEXT, trimmed; empty when TEXT has no line.
(define (first-line text)
  (let ((lines (string-split text #\newline)))
    (if (pair? lines) (string-trim-both (car lines)) "")))

;; Fail unless the package extracted at ROOT carries the distribution layout.
(define (check-distribution-layout package root prefix)
  (for-each
   (lambda (relative)
     (unless (file-exists? (string-append root prefix "/" relative))
       (task-error (string-append package ": the package is missing " prefix "/" relative)
                   #:hint "Both distribution recipes install the layout scripts/install.scm stages; a missing entry is a recipe that drifted from the shared layout.")))
   %distribution-layout))

;; Smoke the package extracted at ROOT under PREFIX in the event ENGINE
;; ("webkit" for both distribution recipes) and the declared version.
(define (distribution-tree-smoke package root prefix guile engine)
  (let* ((expected (declared-version))
         (env (distribution-env root prefix guile))
         (anansi (string-append root prefix "/bin/anansi.real"))
         (host (string-append root prefix "/bin/anansi-host.real")))
    (unless expected
      (task-error "Cargo.toml names no version in [workspace.package]"
                  #:hint "The distribution smoke compares the package's version with it."))
    (check-distribution-layout package root prefix)
    (call-with-values
     (lambda () (run-with-env env anansi "--version"))
     (lambda (text status)
       (let ((line (first-line text)))
         (unless (and (zero? status) (string-contains line expected))
           (task-error (format #f "~a: `anansi --version` said ~s and this tree is ~a"
                               package line expected)
                       #:hint "The extracted launcher could not load the core the package installed; the smoke's ANANSI_CORE_DIR, GUILE_LOAD_PATH or compiled cache is wrong.")))))
    (call-with-values
     (lambda () (run-with-env env host "--version"))
     (lambda (text status)
       (let ((line (first-line text)))
         (unless (and (zero? status) (string-contains line expected))
           (task-error (format #f "~a: `anansi-host --version` said ~s and this tree is ~a"
                               package line expected)
                       #:hint "anansi-host.real is installed beside the launcher from the same build; check the package's bin directory.")))))
    (call-with-values
     (lambda () (run-with-env env anansi "--doctor"))
     (lambda (output status)
       (unless (zero? status)
         (task-error (string-append package ": the extracted `anansi --doctor` refused")
                     #:hint (string-append "The doctor report was:\n" output)))))
    (call-with-values
     (lambda () (run-with-env env anansi "--engines"))
     (lambda (output status)
       (unless (and (zero? status) (engine-available? output engine))
         (task-error (format #f "~a: `anansi --engines` does not report ~a available"
                             package engine)
                     #:hint (string-append "Both distribution recipes compile the WebKitGTK engine in and depend on its runtime; the report was:\n" output)))))
    (log-info "~a: ~a --version, anansi-host --version, --doctor and --engines (~a available) answered from ~a~%"
              package anansi engine root)))

;; The upstream part of a Debian version: `1.1.29-1' is `1.1.29'.
(define (debian-upstream-version version)
  (let ((parts (string-split (string-trim-both version) #\-)))
    (if (> (length parts) 1)
      (let loop ((rest parts) (acc '()))
        (if (null? (cdr rest))
          (string-join (reverse acc) "-")
          (loop (cdr rest) (cons (car rest) acc))))
      (string-trim-both version))))

(define (debian-package)
  "Build the Debian package in packaging/debian/anansi and smoke the .deb.

The recipe is `packaging/debian/anansi/debian': debhelper 13 with `rules'
building the WebKitGTK engine, `scripts/install.scm --destdir' staging the shared
layout, and an autopkgtest `smoke'.  The task copies the working tree into
`reports/packaging/debian/source' (without .git, target and reports), places
the recipe's `debian/' beside it, and runs `dpkg-buildpackage -us -uc -b' there;
the build log is `reports/packaging/debian/build.log'.

The built `.deb' is then checked: its Package is @code{anansi}, its upstream
version is the tree's declared version, the tree extracted from it carries the
shared layout, and the extracted `anansi.real' answers `--version', the host
`--version', `--doctor' and `--engines' reporting WebKitGTK available.  A
machine without @code{dpkg-buildpackage}, debhelper's @code{dh} or
@code{dpkg-deb} gets a named skip, so `maak ci' stays green without them."
  (let ((missing (filter (lambda (program) (not (program-on-path? program)))
                         '("dpkg-buildpackage" "dh" "dpkg-deb"))))
    (if (pair? missing)
      (log-info "skipped: debian-package needs dpkg-buildpackage, debhelper's dh and dpkg-deb on PATH; ~a missing, so no Debian package was built (the recipe is packaging/debian/anansi/debian)~%"
                (string-join missing ", "))
      (let* ((root "reports/packaging/debian")
             (source (string-append root "/source"))
             (build-log (string-append root "/build.log"))
             (guile (core-interpreter)))
        (when (file-exists? root) (run (list "rm" "-rf" root) #:verbose? #t))
        (run (list "mkdir" "-p" source) #:verbose? #t)
        (run (list "sh" "-c"
                   "tar -C . --exclude=./.git --exclude=./target --exclude=./reports --exclude=./website/dist -cf - . | tar -C \"$1\" -xf - && mkdir -p \"$1/debian\" && cp -a packaging/debian/anansi/debian/. \"$1/debian/\""
                   "sh" source)
             #:verbose? #t)
        (let* ((port (open-output-file build-log))
               (status (parameterize ((current-output-port port)
                                      (current-error-port port))
                         (system* "sh" "-c"
                                  "cd \"$1\" && exec dpkg-buildpackage -us -uc -b"
                                  "sh" source))))
          (close-output-port port)
          (unless (zero? status)
            (task-error "the Debian package did not build"
                        #:hint (string-append "The whole build log is " build-log
                                              "; the last lines it wrote are above."))))
        (let ((debs (filter (lambda (name)
                              (and (string-suffix? ".deb" name)
                                   (not (member name '("." "..")))))
                            (or (scandir root (lambda (name)
                                                (and (not (member name '("." "..")))
                                                     (string-suffix? ".deb" name))))
                                '()))))
          (when (null? debs)
            (task-error "dpkg-buildpackage finished but wrote no .deb package"
                        #:hint (string-append "The build log is " build-log
                                              "; dpkg-buildpackage writes its output in the parent of the source directory it built in.")))
          (let* ((deb (string-append root "/" (car debs)))
                 (package-name (string-trim-both (captured-line "dpkg-deb" "-f" deb "Package")))
                 (package-version (string-trim-both (captured-line "dpkg-deb" "-f" deb "Version")))
                 (expected (declared-version))
                 (upstream (debian-upstream-version package-version)))
            (unless (equal? package-name "anansi")
              (task-error (format #f "the Debian package is named ~s, not anansi" package-name)
                          #:hint "packaging/debian/anansi/debian/control names the source and binary package anansi."))
            (unless (and expected (equal? upstream expected))
              (task-error (format #f "the Debian package is version ~a (upstream ~a) and Cargo.toml names ~a"
                                  package-version upstream (or expected "no version"))
                          #:hint "Bump packaging/debian/anansi/debian/changelog with the rest of the release copies; maak release-check reads it."))
            (run (list "mkdir" "-p" (string-append root "/root")) #:verbose? #t)
            (run (list "dpkg-deb" "-x" deb (string-append root "/root")) #:verbose? #t)
            (distribution-tree-smoke "the Debian package" (string-append root "/root")
                                     "/usr" guile "webkit")
            (log-info "debian package: ~a~%" deb)))))))

;; The void-packages checkout to build through: ANANSI_XBPS_SRC, else the
;; directory of the xbps-src on PATH, else /void-packages or ~/void-packages.
;; A directory that does not hold xbps-src and srcpkgs is not a checkout.
(define (existing-directory? path)
  (and path (file-exists? path)
       (eq? 'directory (stat:type (stat path)))))

(define (void-checkout? path)
  (and (existing-directory? path)
       (file-exists? (string-append path "/xbps-src"))
       (file-exists? (string-append path "/srcpkgs"))))

(define (xbps-src-tree)
  (let ((named (named-env "ANANSI_XBPS_SRC")))
    (if named
        (and (void-checkout? named) named)
        (let* ((where (string-trim-both
                       (captured-output
                        "sh" "-c"
                        "command -v xbps-src >/dev/null 2>&1 && dirname \"$(readlink -f \"$(command -v xbps-src)\")\" || true")))
               (home (getenv "HOME"))
               (candidates (filter (lambda (path) (and path (not (string-null? path))))
                                   (list where "/void-packages"
                                         (and home (string-append home "/void-packages"))))))
          (let loop ((rest candidates))
            (cond
              [(null? rest) #f]
              [(void-checkout? (car rest)) (car rest)]
              [else (loop (cdr rest))]))))))

(define (void-template-version)
  (let* ((text (call-with-input-file "packaging/void/anansi/template" get-string-all))
         (line (let loop ((lines (string-split text #\newline)))
                 (cond
                   [(null? lines) #f]
                   [(string-prefix? "version=" (car lines))
                    (string-trim-both (substring (car lines) (string-length "version=")))]
                   [else (loop (cdr lines))]))))
    line))

(define (void-package)
  "Build packaging/void/anansi through xbps-src and check the package it wrote.

The recipe is `packaging/void/anansi/template': `build_style=cargo' with the
WebKitGTK engine and `do_install' calling `scripts/install.scm --destdir'.
The task installs the tree's template into the void-packages checkout's
`srcpkgs/anansi/template' (restoring any previous one afterwards) and runs
`xbps-src pkg anansi' there, with the log in `reports/packaging/void/build.log'.
`ANANSI_XBPS_SRC' names the checkout, even when the `xbps-src' is not on PATH;
when it is unset the task uses the directory of the `xbps-src' on PATH, then
`/void-packages' or `~/void-packages'.  An `ANANSI_XBPS_SRC' that does not
name a checkout is refused naming it.  The package's filename must name the
version Cargo.toml declares.

A machine with no checkout (no @env{ANANSI_XBPS_SRC}, no @code{xbps-src} on
PATH and no default checkout) gets a named skip, so `maak ci' stays green
without it."
  (let* ((named (named-env "ANANSI_XBPS_SRC"))
         (tree (xbps-src-tree)))
    (when (and named (not tree))
      (task-error (format #f "ANANSI_XBPS_SRC=~a is not a void-packages checkout" named)
                  #:hint "ANANSI_XBPS_SRC must name the directory that holds xbps-src and srcpkgs; leave it unset to use the xbps-src on PATH, /void-packages or ~/void-packages."))
    (if (not tree)
        (log-info "skipped: no void-packages checkout was found (ANANSI_XBPS_SRC is unset, xbps-src is not on PATH, and /void-packages and ~~/void-packages are not checkouts), so the Void package cannot be built here (the recipe is packaging/void/anansi/template)~%")
        (let* ((expected (declared-version))
               (template-version (void-template-version)))
          (unless expected
            (task-error "Cargo.toml names no version in [workspace.package]"
                        #:hint "The Void package smoke compares the template's version with it."))
          (unless (equal? template-version expected)
            (task-error (format #f "packaging/void/anansi/template names version ~a and Cargo.toml names ~a"
                                (or template-version "no version") expected)
                        #:hint "Bump the Void template with the rest of the release copies; maak release-check reads it."))
          (let* ((root "reports/packaging/void")
               (template "packaging/void/anansi/template")
               (dest (string-append tree "/srcpkgs/anansi/template"))
               (backup (string-append root "/previous-template"))
               (build-log (string-append root "/build.log")))
          (when (file-exists? root) (run (list "rm" "-rf" root) #:verbose? #t))
          (run (list "mkdir" "-p" root) #:verbose? #t)
          (let* ((script
                  (string-append
                   "set -e\n"
                   "dest=\"$1\"; backup=\"$2\"; template=\"$3\"; tree=\"$4\"; xbps=\"$5\"\n"
                   "mkdir -p \"$(dirname \"$dest\")\"\n"
                   "had=0\n"
                   "if [ -e \"$dest\" ] || [ -L \"$dest\" ]; then cp -a \"$dest\" \"$backup\"; had=1; fi\n"
                   "restore() { rm -rf \"$dest\"; if [ \"$had\" = 1 ]; then cp -a \"$backup\" \"$dest\"; rm -f \"$backup\"; else rmdir \"$(dirname \"$dest\")\" 2>/dev/null || true; fi; }\n"
                   "trap restore EXIT\n"
                   "rm -f \"$dest\"\n"
                   "cp \"$template\" \"$dest\"\n"
                   "cd \"$tree\"\n"
                   "set +e\n"
                   "\"$xbps\" pkg anansi\n"
                   "code=$?\n"
                   "set -e\n"
                   "restore\n"
                   "trap - EXIT\n"
                   "exit $code\n"))
                 (port (open-output-file build-log))
                 (status (parameterize ((current-output-port port)
                                        (current-error-port port))
                           (system* "sh" "-c" script "sh" dest backup template tree
                                    (string-append tree "/xbps-src")))))
            (close-output-port port)
            (unless (zero? status)
              (task-error "the Void package did not build"
                          #:hint (string-append "The whole build log is " build-log
                                                "; xbps-src builds the WebKitGTK engine and fetches the release archive the template's distfiles names.")))
            (let* ((pattern (string-append "anansi-" expected "_*.xbps"))
                   (found (string-trim-both
                           (captured-output
                            "sh" "-c"
                            "find \"$1\" -maxdepth 4 -type f -name \"$2\" -print -quit 2>/dev/null"
                            "sh" (string-append tree "/hostdir/binpkgs") pattern))))
              (when (string-null? found)
                (task-error (format #f "xbps-src finished but wrote no anansi-~a_*.xbps package" expected)
                            #:hint (string-append "The build log is " build-log
                                                  "; the package lands under the checkout's hostdir/binpkgs.")))
              (log-info "void package: ~a (version ~a matches Cargo.toml)~%" found expected))))))))

;; ====== The Flatpak (M8-08, ADR-108) ======
;;
;; `packaging/flatpak/org.jointhefreeworld.anansi.yml' is the Flatpak recipe:
;; the GNOME runtime (which carries GTK 4.18+ and WebKitGTK 6.0), bdw-gc, Guile
;; 3 and guile-json built from their tarballs, and this checkout installed
;; through `scripts/install.scm' with the WebKit feature compiled in -- the same
;; layout Debian and Void stage.  `maak flatpak-package' builds it, checks the
;; app tree, asks the app the smoke's four questions inside the build sandbox,
;; and writes the single-file bundle
;; `reports/packaging/flatpak/anansi-<version>.flatpak' that a machine installs
;; with `flatpak install --user'.  A machine with no `flatpak' on PATH, or with
;; neither `flatpak-builder' on PATH nor Flathub's `org.flatpak.Builder' app
;; installed, gets a named skip.

(define %flatpak-manifest
  "packaging/flatpak/org.jointhefreeworld.anansi.yml")

(define %flatpak-metainfo
  "packaging/flatpak/org.jointhefreeworld.anansi.metainfo.xml")

(define %flatpak-app-id
  "org.jointhefreeworld.anansi")

;; The layout a built Flatpak app tree carries, relative to the tree's root:
;; the shared layout `scripts/install.scm' writes, under the app id Flatpak
;; requires for the desktop entry, the icon and the AppStream metadata.  A
;; missing entry is an app that would not start, or would start with no icon.
(define %flatpak-layout
  '("bin/anansi" "bin/anansi.real" "bin/anansi-host" "bin/anansi-host.real"
    "bin/anansi-window" "bin/anansi-window.real"
    "bin/guile" "bin/guild"
    "share/guile/site/3.0/anansi/api.scm"
    "share/guile/site/3.0/config/key-specs.scm"
    "share/guile/site/3.0/config/budgets.scm"
    "share/guile/site/3.0/siblings/pins.scm"
    "share/guile/site/3.0/json.scm"
    "lib/guile/3.0/site-ccache/anansi/api.go"
    "share/applications/org.jointhefreeworld.anansi.desktop"
    "share/icons/hicolor/256x256/apps/org.jointhefreeworld.anansi.png"
    "share/metainfo/org.jointhefreeworld.anansi.metainfo.xml"
    "share/doc/anansi/README.md"
    "share/doc/anansi/LICENSE"
    "share/doc/anansi/manual.md"))

;; The `release version' the Flatpak's AppStream metadata names, or #f.
;;
;; It is one of the version copies `maak release-check' reads, and the reason is
;; AppStream's rather than this task's: a catalogue shows the newest `<release>'
;; the metadata lists, so metadata that forgot a bump describes an older browser
;; than the bundle carries.
(define (flatpak-metainfo-version)
  (let* ((text (and (file-exists? %flatpak-metainfo)
                    (call-with-input-file %flatpak-metainfo get-string-all)))
         (marker "<release version=\""))
    ;; The value has to begin with a digit: the file's own commentary spells
    ;; the element out with a `...' placeholder, and a reader that took any
    ;; value would report the comment as the release.
    (and text
         (let loop ((offset 0))
           (let ((at (string-contains text marker offset)))
             (and at
                  (let* ((start (+ at (string-length marker)))
                         (close (string-index text #\" start)))
                    (if (and close (> close start)
                             (char-numeric? (string-ref text start)))
                      (substring text start close)
                      (loop (+ at 1))))))))))

;; The command prefix that runs flatpak-builder, or #f when this machine has
;; neither.  Flathub's `org.flatpak.Builder' app is flatpak-builder itself inside
;; a sandbox, which is how a machine with no system package for it builds a
;; Flatpak at all; `--filesystem=host' lets it read the checkout under test, and
;; `--disable-rofiles-fuse' is what the builder needs there, because a sandboxed
;; build cannot mount the read-only FUSE view of `/app' it would otherwise use.
(define (flatpak-builder-command)
  (cond
    [(program-on-path? "flatpak-builder") (list "flatpak-builder")]
    [(and (program-on-path? "flatpak")
          (string=? "yes"
                    (string-trim-both
                     (captured-output "sh" "-c"
                                      "flatpak info \"$1\" >/dev/null 2>&1 && echo yes || echo no"
                                      "sh" "org.flatpak.Builder"))))
     (list "flatpak" "run" "--filesystem=host" "org.flatpak.Builder"
           "--disable-rofiles-fuse")]
    [else #f]))

;; Run COMMAND inside the built Flatpak app tree at BUILD-DIR and return its
;; whole output and its exit status, as two values.
;;
;; `flatpak build' puts the app tree at `/app` with the runtime the app declares
;; (`--runtime`: the GNOME platform, as a user runs it, not the SDK the build
;; ran in), so this asks the built browser its questions without installing
;; anything into the user's Flatpak installation.  Nothing is shared with the
;; host that the questions do not need: no network, no home directory, no
;; display.
(define (flatpak-run build-dir command)
  (let* ((port (apply open-pipe* OPEN_READ "flatpak" "build" "--runtime"
                      build-dir command))
         (text (get-string-all port))
         (status (close-pipe port)))
    (values text (status:exit-val status))))

;; Run COMMAND inside the built Flatpak app tree and refuse when it exits
;; non-zero; return its output when it did not.
(define (flatpak-run-check build-dir package command)
  (call-with-values
   (lambda () (flatpak-run build-dir command))
   (lambda (text status)
     (unless (zero? status)
       (task-error (format #f "~a: `~a` refused inside the Flatpak sandbox (exit ~a)"
                           package (string-join command " ") status)
                   #:hint (string-append "Its output was:\n" text)))
     text)))

(define (flatpak-package)
  "Build packaging/flatpak, smoke the app tree, and write the Flatpak bundle.

The recipe is `packaging/flatpak/org.jointhefreeworld.anansi.yml': the GNOME 51
runtime, bdw-gc, Guile 3.0.11 and guile-json 4.8.0 from their tarballs, and this
checkout built with `anansi-host/webkit-runtime' and installed through
`scripts/install.scm'.  The build log is `reports/packaging/flatpak/build.log',
and the build directory and the OSTree repository are under
`reports/packaging/flatpak' too; the task wipes that directory on every run, so
what it builds is this checkout and nothing kept from an older one.

flatpak-builder's own cache stays in `reports/packaging/flatpak-state', outside
the wipe: it is keyed by each module's source, so Guile and guile-json are
rebuilt when their tarballs change and restored in seconds when they have not --
without it every run of this task would recompile Guile 3 from scratch.

What the smoke asks, through `flatpak build --runtime' (the built app tree at
`/app` with the runtime the app declares, nothing installed into the user's
Flatpak installation):

 * the layout, under the app id Flatpak requires for the desktop entry, the icon
   and the AppStream metadata (`org.jointhefreeworld.anansi');
 * `anansi --version' and `anansi-host --version', both naming the version
   Cargo.toml declares;
 * `anansi --doctor';
 * `anansi --engines' reporting WebKitGTK available -- the engine this build
   compiles in, out of the GNOME runtime it links against.

The metadata's `<release version=\"...\">' must name the same version, and the
bundle is written to `reports/packaging/flatpak/anansi-<version>.flatpak'.

`flatpak-builder' on PATH is used when it is there, else Flathub's
`org.flatpak.Builder' app through `flatpak run'.  A machine with neither, or
with no `flatpak', gets a named skip, so `maak ci' stays green without them."
  (let ((builder (flatpak-builder-command))
        (expected (declared-version)))
    (cond
      [(not (program-on-path? "flatpak"))
       (log-info "skipped: flatpak is not on PATH, so no Flatpak was built here (the recipe is packaging/flatpak/org.jointhefreeworld.anansi.yml)~%")]
      [(not builder)
       (log-info "skipped: flatpak-builder is not on PATH and the Flathub org.flatpak.Builder app is not installed, so no Flatpak was built here (the recipe is packaging/flatpak/org.jointhefreeworld.anansi.yml)~%")]
      [else
        (unless expected
          (task-error "Cargo.toml names no version in [workspace.package]"
                      #:hint "The Flatpak smoke compares the built launcher's version with it."))
        (let ((named (flatpak-metainfo-version)))
          (unless (equal? named expected)
            (task-error (format #f "~a names release ~a and Cargo.toml names ~a"
                                %flatpak-metainfo (or named "no release") expected)
                        #:hint "Bump packaging/flatpak's AppStream metadata with the rest of the release copies; maak release-check reads it.")))
        (let* ((root "reports/packaging/flatpak")
               (build-dir (string-append root "/build"))
               (state-dir "reports/packaging/flatpak-state")
               (repo-dir (string-append root "/repo"))
               (build-log (string-append root "/build.log")))
          (when (file-exists? root) (run (list "rm" "-rf" root) #:verbose? #t))
          (run (list "mkdir" "-p" root) #:verbose? #t)
          (let* ((port (open-output-file build-log))
                 (status (parameterize ((current-output-port port)
                                        (current-error-port port))
                           (apply system*
                                  (append builder
                                          (list "--force-clean"
                                                ;; The branch a Flatpak is installed
                                                ;; under: Flathub's is `stable', and
                                                ;; a bundle keeps whatever branch it
                                                ;; was exported with, so the ref a
                                                ;; machine ends up with is the
                                                ;; conventional one.
                                                "--default-branch=stable"
                                                (string-append "--repo=" repo-dir)
                                                (string-append "--state-dir=" state-dir)
                                                build-dir %flatpak-manifest))))))
            (close-output-port port)
            (unless (zero? status)
              (task-error "the Flatpak did not build"
                          #:hint (string-append "The whole build log is " build-log
                                                "; flatpak-builder builds Guile and the workspace from their tarballs, so it needs the network, the GNOME 51 SDK and the rust-stable SDK extension installed."))))
          (for-each
           (lambda (relative)
             (unless (file-exists? (string-append build-dir "/files/" relative))
               (task-error (string-append "the Flatpak app tree is missing " relative)
                           #:hint "scripts/install.scm stages the shared layout; the manifest's anansi-appdata module renames the desktop entry, icon and AppStream metadata to the app id and rewrites the entry's Icon= key.")))
           %flatpak-layout)
          ;; One app tree describes one AppStream component.  The distribution
          ;; packages' metadata names `anansi.desktop'; an app id's Flatpak
          ;; installs the metadata named after the app id instead, and the other
          ;; file beside it would be a second component under a desktop entry
          ;; the app does not carry.
          (when (file-exists? (string-append build-dir "/files/share/metainfo/anansi.metainfo.xml"))
            (task-error "the Flatpak app tree carries share/metainfo/anansi.metainfo.xml beside the app id's metadata"
                        #:hint "The manifest's anansi-appdata module drops the distribution packages' metadata; its component is `anansi.desktop', not `org.jointhefreeworld.anansi.desktop'."))
          (let* ((package "the Flatpak")
                 (version (flatpak-run-check build-dir package
                                             (list "anansi" "--version")))
                 (host-version (flatpak-run-check build-dir package
                                                  (list "anansi-host" "--version")))
                 (doctor (flatpak-run-check build-dir package
                                            (list "anansi" "--doctor")))
                 (engines (flatpak-run-check build-dir package
                                             (list "anansi" "--engines"))))
            (unless (string-contains (first-line version) expected)
              (task-error (format #f "~a: `anansi --version` said ~s and this tree is ~a"
                                  package (first-line version) expected)
                          #:hint "The installed launcher could not load the core the manifest installed; the wrapper's ANANSI_CORE_DIR, ANANSI_GUILE or load paths are wrong."))
            (unless (string-contains (first-line host-version) expected)
              (task-error (format #f "~a: `anansi-host --version` said ~s and this tree is ~a"
                                  package (first-line host-version) expected)
                          #:hint "anansi-host.real is installed beside the launcher from the same build; check the manifest's install step."))
            (unless (engine-available? engines "webkit")
              (task-error "the Flatpak's `anansi --engines` does not report WebKitGTK available"
                          #:hint (string-append "The manifest compiles `anansi-host/webkit-runtime' in and the GNOME runtime carries WebKitGTK 6.0; the report was:\n" engines)))
            (let ((bundle (string-append root "/anansi-" expected ".flatpak")))
              ;; The branch is the one the build exported (`stable', passed to
              ;; flatpak-builder as --default-branch): `build-bundle' defaults to
              ;; `master', and naming a branch the repository does not hold is
              ;; the "Refspec not found" it refuses with.
              (run (list "flatpak" "build-bundle" repo-dir bundle %flatpak-app-id "stable")
                   #:verbose? #t)
              (unless (file-exists? bundle)
                (task-error (format #f "flatpak build-bundle wrote no ~a" bundle)
                            #:hint "The build exported the app into reports/packaging/flatpak/repo; a missing bundle is that export that did not happen."))
              (log-info (string-append "flatpak package: ~a (org.jointhefreeworld.anansi "
                                       "~a; --version, --doctor and WebKitGTK available "
                                       "answered inside the sandbox)~%")
                        bundle expected)
              (log-info "flatpak package: install it with `flatpak install --user ~a`~%"
                        bundle))))]))) 

;; ====== Installing from a checkout (M8-01, ADR-097) ======
;;
;; `scripts/install.scm' writes the recipes' layout into any prefix, for a
;; machine with neither Guix nor Nix.  `maak install' builds a release with the
;; engines this machine can build and then hands it to the script; `maak
;; install-smoke' installs the debug build into `reports/packaging/install-smoke'
;; and asks the installed launcher the same version, host-version and doctor
;; questions the package smoke asks.  The gate runs the smoke, so the layout
;; cannot drift without a red `maak ci'.

(define %install-script
  "scripts/install.scm")

(define (install)
  "Build a release and install it into a prefix, without Guix or Nix.

The prefix is @env{ANANSI_PREFIX} when it is set, else @code{$HOME/.local}; it
has to be absolute.  The engines compiled in are the ones this machine can
build: @code{anansi-host/cef-runtime} when a CEF distribution is present
(@env{ANANSI_CEF}, @env{CEF_PATH} or the standard cache) and
@code{anansi-host/webkit-runtime} when @code{pkg-config} finds
@code{webkitgtk-6.0.pc}; the task logs which features it chose, and a build with
neither is still an installable browser that names its engines' reasons.  The
release is built with @code{--locked}, and then @code{scripts/install.scm}
writes the same tree @code{guix.scm} and @code{default.nix} install: the three
binaries, the core and its compiled cache, the config vocabulary, the desktop
entry, the icon, the AppStream metadata, the docs and the CEF resource links
(ADR-097)."
  (let* ((named-prefix (getenv "ANANSI_PREFIX"))
         (home (getenv "HOME"))
         (prefix (cond
                   [(and named-prefix (not (string-null? named-prefix))) named-prefix]
                   [(and home (not (string-null? home))) (string-append home "/.local")]
                   [else
                    (task-error "no ANANSI_PREFIX was given and HOME is not set"
                                #:hint "Set ANANSI_PREFIX to an absolute prefix, for example /usr/local.")]))
         (root (cef-root))
         (cef? (and root (cef-distribution? root)))
         (webkit? (webkit-dev-available?))
         (features (append (if cef? '("anansi-host/cef-runtime") '())
                           (if webkit? '("anansi-host/webkit-runtime") '())))
         (guile (core-interpreter)))
    (unless (string-prefix? "/" prefix)
      (task-error (string-append "ANANSI_PREFIX=" prefix " is not an absolute path")
                  #:hint "Name an absolute prefix, for example /usr/local or $HOME/.local."))
    (log-info "install: engines: ~a~%"
              (cond
                [(null? features)
                 "none (no CEF distribution and no webkitgtk-6.0.pc on this machine)"]
                [else (string-join features ", ")]))
    (run (append (list "cargo" "build" "--release" "--locked" "--workspace")
                 (if (null? features)
                   '()
                   (list "--features" (string-join features ","))))
         #:env (if cef? (cef-build-env root) '())
         #:verbose? #t)
    (run (append (list guile %install-script
                       "--prefix" prefix
                       "--build-dir" "target/release"
                       "--guile" guile)
                 (if cef? (list "--cef-root" root) '()))
         #:verbose? #t)))

(define (install-smoke)
  "Install target/debug into a temporary prefix and smoke the installed program.

This is the gate's check of the install layout (ADR-097):
@code{scripts/install.scm} writes the recipe layout into
@code{reports/packaging/install-smoke} and this task asks the installed
@code{anansi} and @code{anansi-host} the same version, host-version and
@code{--doctor} questions the Guix and Nix smoke tasks ask, plus one existence
question per layout entry so a missing file names itself.  It installs the
debug build @code{maak build} produced, with no CEF resources and no
ahead-of-time compilation -- the package recipes' smoke and
@code{scripts/compile-core.sh} are where those are exercised -- so the check is
fast and needs no browser, display or network."
  (let* ((prefix (string-append (getcwd) "/reports/packaging/install-smoke"))
         (guile (core-interpreter))
         (expected (declared-version)))
    (unless expected
      (task-error "Cargo.toml names no version in [workspace.package]"
                  #:hint "The install smoke compares the installed launcher's version with it."))
    (when (file-exists? prefix)
      (run (list "rm" "-rf" prefix) #:verbose? #t))
    (run (list "mkdir" "-p" "reports/packaging") #:verbose? #t)
    (run (list guile %install-script
               "--prefix" prefix
               "--build-dir" "target/debug"
               "--guile" guile
               "--no-cef" "--no-compile")
         #:verbose? #t)
    (for-each
     (lambda (relative)
       (unless (file-exists? (string-append prefix "/" relative))
         (task-error (string-append "the install layout is missing " relative)
                     #:hint "scripts/install.scm and the package recipes share one layout; a missing entry here is an install that would fail on a clean machine.")))
     '("bin/anansi" "bin/anansi.real" "bin/anansi-host" "bin/anansi-host.real"
       "bin/anansi-window" "bin/anansi-window.real"
       "share/guile/site/3.0/anansi/api.scm"
       "share/guile/site/3.0/config/key-specs.scm"
       "share/guile/site/3.0/config/budgets.scm"
       "share/guile/site/3.0/siblings/pins.scm"
       "lib/guile/3.0/site-ccache"
       "share/applications/anansi.desktop"
       "share/icons/hicolor/256x256/apps/anansi.png"
       "share/metainfo/anansi.metainfo.xml"
       "share/doc/anansi/README.md"
       "share/doc/anansi/LICENSE"
       "share/doc/anansi/manual.md"))
    (let* ((anansi (string-append prefix "/bin/anansi"))
           (host (string-append prefix "/bin/anansi-host"))
           (launcher-version (captured-line anansi "--version"))
           (host-version (captured-line host "--version")))
      (unless (string-contains launcher-version expected)
        (task-error (string-append "the installed launcher says \"" launcher-version
                                   "\" and this tree is " expected)
                    #:hint "The wrapper's ANANSI_CORE_DIR, ANANSI_GUILE or GUILE_LOAD_PATH is wrong, or scripts/install.scm did not install the core."))
      (unless (string-contains host-version expected)
        (task-error (string-append "the installed host says \"" host-version
                                   "\" and this tree is " expected)
                    #:hint "anansi-host is installed beside the launcher from the same build; check scripts/install.scm."))
      (unless (zero? (status:exit-val (system* anansi "--doctor")))
        (task-error "the installed `anansi --doctor` refused"
                    #:hint "The doctor report is the host's; a refusal here is a sentence to read above."))
      (log-info "install-smoke: ~a says ~a and ~a says ~a; --doctor answered from ~a~%"
                anansi launcher-version host host-version prefix))))

;; ====== The toolchain the gate runs in ======

;; Issue #28: the GitHub Gates job ran `maak ci' in a container image that had
;; no Rust toolchain, and the job stopped at `cargo fmt --all --check' with
;; `cargo: command not found' -- a shell's sentence about a missing program, at
;; the first step, saying nothing about what the image owed the gate.  A gate
;; whose first failure names the program it needed, what that program is and
;; where the workflow expects it, is worth more than one that dies in a shell.
;;
;; This is not a fix for the image (that is the deployment's job, and the
;; workflow's own comment names the toolchain); it is the preflight that makes
;; the failure legible on whatever image the job lands in.
(define %toolchain-requirements
  '(("cargo" "the Rust build tool")
    ("rustc" "the Rust compiler")
    ("sift" "the Scheme formatter and linter")
    ("veritas" "the Scheme test runner")
    ("timeout" "coreutils' timeout, which bounds the Veritas run (issue #33)")
    ("pkg-config" "pkg-config, which the GTK chrome crate's build script asks")))

(define (toolchain)
  "Refuse to start the gate when a program the gate runs is not on this machine.

The programs are @code{cargo}, @code{rustc}, @code{sift}, @code{veritas},
@code{timeout}, @code{pkg-config}, the Guile interpreter that can load
@code{(json)}, and GTK 4.18's development files through @code{pkg-config}.  A
missing one is one sentence naming every program that is missing and what each
is for, rather than the shell's `command not found' at whichever step happened
to reach it first (issue #28).

This is the check the GitHub Gates job's log needs when its image is missing a
toolchain: the job's own comment in `.github/workflows/ci.yml' names the same
list."
  (let* ((interpreter (core-interpreter))
         (missing (filter (lambda (entry) (not (program-on-path? (car entry))))
                          %toolchain-requirements)))
    (unless (null? missing)
      (task-error (string-append "the gate's toolchain is missing: "
                                 (string-join (map car missing) ", "))
                  #:hint (string-append
                          (string-join
                           (map (lambda (entry)
                                  (string-append "  " (car entry) " -- " (cadr entry) "\n"))
                                missing)
                           "")
                          "The gate runs in the toolchain `.github/workflows/ci.yml' names: a Rust toolchain (cargo, rustc), Guile with guile-json, sift, veritas, coreutils and GTK 4.18's development files.  Install what is missing, or name the image that has it.")))
    (unless (gtk-chrome-ok?)
      (task-error "the gate builds the GTK chrome crate, and GTK 4.18 or newer is not on this machine"
                  #:hint "Install the GTK 4 development files so `pkg-config --modversion gtk4' answers 4.18 or newer (`gtk4-devel' on Void and Fedora, `libgtk-4-dev' on Debian, `gtk4' on Arch)."))
    (log-info "toolchain: ~a (with json), cargo and rustc on PATH, sift, veritas, timeout, gtk4 >= 4.18"
              interpreter)))

(define (ci)
  "The gate a change passes: formatted, linted, documented, built, and green.

This is README.md, the roadmap's @emph{done when}: `maak ci' passes on a clean
checkout, and fails when a lint violation is introduced on purpose.  The list of
steps is the repository layout's: `maak ci' names its toolchain, formats, lints, checks the
docs, builds and tests.  It is also the task every later milestone adds its own
gate to -- the portability lint (M0-04), the docs gate (M1-02), the routing table
(M1-03), the capability tests (M1-05), the performance budgets (M0-10) and the
tier seam (M8-02) -- so
it stays a sequence of named tasks rather than a list of commands repeated here.

The toolchain preflight is first because a missing program is the cheapest thing
to name (issue #28): the GitHub Gates job's image once failed at `cargo fmt'
with `cargo: command not found', which named a shell rather than the gate's
expectation."
  (toolchain)
  (fmt-check)
  (lint)
  (siblings)
  (engines-check)
  (docs)
  (docs-consistency)
  (build)
  (tiers)
  (install-smoke)
  (unit)
  (emacs)
  (siblings-test))
