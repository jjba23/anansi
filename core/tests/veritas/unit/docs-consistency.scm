;; anansi -- the docs consistency gate, spec for `scripts/docs-consistency.scm'
;; (README.md, Section 11; issue #46)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The gate reads the documents against the tree they describe.  Its fixture is a
;; copy of the real `docs/' beside symlinks to the rest of the checkout: the
;; manual, the key-specs and the adapters are the live ones, so a test changes
;; one sentence or one table cell and asks the gate whether it notices.  A clean
;; copy must pass first -- a gate that only ever fails proves nothing -- and
;; `docs/release-notes.md' must stay outside the scan because its old references
;; are history.

(define-module (veritas unit docs-consistency)
  #:use-module (veritas veritas)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

;; A fresh directory, removed with everything in it afterwards.  Cleanup is a
;; `catch', not a `dynamic-wind': Veritas runs suite children as fibers, and a
;; fiber suspends by unwinding, which would run a wind's guard mid-test.
(define (call-with-temporary-directory thunk)
  (let ((template (string-append (temporary-directory)
                                 "/anansi-docs-consistency-XXXXXX")))
    (let ((path (mkdtemp template)))
      (define (cleanup)
        (system* "rm" "-rf" path))
      (catch #t
             (lambda ()
               (let ((result (thunk path)))
                 (cleanup)
                 result))
             (lambda (key . arguments)
               (cleanup)
               (apply throw key arguments))))))

(define (guile)
  (or (getenv "ANANSI_GUILE") "guile"))

;; POSIX single-quoting for a path the test wrote.
(define (shell-quote text)
  (string-append "'" (string-join (string-split text #\') "'\\''") "'"))

(define (copy-file-text path)
  (call-with-input-file path
                        (lambda (port)
                          (set-port-encoding! port "UTF-8")
                          (get-string-all port))))

(define (write-file-text path text)
  (call-with-output-file path
                         (lambda (port)
                           (set-port-encoding! port "UTF-8")
                           (display text port))))

(define (replace-once text old new)
  (let ((at (string-contains text old)))
    (if at
      (string-append (substring text 0 at)
                     new
                     (substring text (+ at (string-length old))))
      (error "the fixture text was not found" old))))

(define (replace-in-file! path old new)
  (write-file-text path (replace-once (copy-file-text path) old new)))

(define (append-to-file! path text)
  (write-file-text path (string-append (copy-file-text path) text)))

;; Replace the fixture's symlink at RELATIVE with a writable copy, so a test can
;; edit a top-level file the fixture otherwise shares with the checkout it was
;; built from.
(define (localize! fixture relative)
  (let ((path (string-append fixture "/" relative))
        (text (copy-file-text (string-append fixture "/" relative))))
    (system* "rm" "-f" path)
    (write-file-text path text)))

(define (drop-lines-with text needle)
  (string-join
   (filter (lambda (line) (not (string-contains line needle)))
           (string-split text #\newline))
   "\n"))

(define (insert-before text needle line)
  (let ((at (string-contains text needle)))
    (if at
      (string-append (substring text 0 at) line "\n" (substring text at))
      (error "the fixture text was not found" needle))))

;; The fixture: docs/ is a writable copy, every other top-level entry of the
;; checkout is a symlink, so the live adapters and modules are the ones compared.
(define (make-fixture! root fixture)
  (let* ((template
          (string-append
           "set -e\n"
           "mkdir -p ~a\n"
           "for entry in ~a/* ~a/.[!.]*; do\n"
           "  name=${entry##*/}\n"
           "  case \"$name\" in docs|.git) continue;; esac\n"
           "  [ -e \"$entry\" ] || continue\n"
           "  ln -s \"$entry\" ~a/\"$name\"\n"
           "done\n"
           "cp -a ~a/docs ~a/docs"))
         (command
          (format #f template
                  (shell-quote fixture)
                  (shell-quote root)
                  (shell-quote root)
                  (shell-quote fixture)
                  (shell-quote root)
                  (shell-quote fixture))))
    (let ((status (system* "sh" "-c" command)))
      (unless (eqv? 0 (status:exit-val status))
        (error "the fixture could not be built")))))

;; Run the gate with the fixture as its root.  Returns (EXIT-CODE . OUTPUT).
(define (run-gate root fixture . extra-arguments)
  (let* ((script (string-append root "/scripts/docs-consistency.scm"))
         (command
          (format #f
                  (string-append
                   "cd ~a && LC_ALL=C.UTF-8 GUILE_AUTO_COMPILE=0 "
                   "GUILE_LOAD_PATH=./core:. ~a --no-auto-compile "
                   "-L core -L . ~a --root ~a ~a 2>&1")
                  (shell-quote root)
                  (shell-quote (guile))
                  (shell-quote script)
                  (shell-quote fixture)
                  (string-join (map shell-quote extra-arguments) " ")))
         (port (open-input-pipe command))
         (text (get-string-all port))
         (status (close-pipe port)))
    (cons (status:exit-val status) text)))

(define (assert-mentions text fragment name)
  (assert-true (and (string-contains text fragment) #t) #:name name))

(define (with-gate-fixture setup check)
  (let ((root (getcwd)))
    (call-with-temporary-directory
     (lambda (fixture)
       (make-fixture! root fixture)
       (setup fixture)
       (check (run-gate root fixture))))))

(define (docs-file fixture relative)
  (string-append fixture "/docs/" relative))

(define docs-consistency-suite
  (suite "the docs consistency gate reads the documents against the tree"
    #:concurrent? #f
    (test "a clean copy of the tree passes"
      (with-gate-fixture
        (lambda (fixture) #t)
        (lambda (result)
          (assert-equal #:expect 0 #:got (car result)
            #:name "no finding makes the gate exit 0")
          (assert-mentions (cdr result) "found nothing to report"
                           "the pass names what it read"))))

    (test "a historical release-notes reference is not a current-tree claim"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file!
           (docs-file fixture "release-notes.md")
           (string-append
            "\n[the old file](no-such-old-file.md) ADR-999 Section 99.9 "
            "maak no-such-task ANANSI_NO_SUCH_VARIABLE "
            "`host/crates/no-such/src/lib.rs'\n")))
        (lambda (result)
          (assert-equal #:expect 0 #:got (car result)
            #:name "the history file is outside the scan"))))

    (test "a broken file link is refused"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file! (docs-file fixture "glossary.md")
                           "\nSee [the missing page](no-such-file.md).\n"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a broken link fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/glossary.md: link (no-such-file.md) points at "
            "docs/no-such-file.md, which is not in the tree")
           "the finding names the file, the link and its resolved target"))))

    (test "a broken image link is refused"
      (with-gate-fixture
        (lambda (fixture)
          (localize! fixture "README.md")
          (append-to-file! (string-append fixture "/README.md")
                           "\n![a picture](resources/no-such-picture.png)\n"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a broken image in the README fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "README.md: link (resources/no-such-picture.png) points at "
            "resources/no-such-picture.png, which is not in the tree")
           "the finding names the file, the image and its resolved target"))))

    (test "an external Markdown link is somebody else's to keep"
      (with-gate-fixture
        (lambda (fixture)
          (localize! fixture "README.md")
          (append-to-file! (string-append fixture "/README.md")
                           (string-append
                            "\nSee [the site](https://example.org/nowhere) and"
                            " [an anchor](#status).\n")))
        (lambda (result)
          (assert-equal #:expect 0 #:got (car result)
            #:name "a URL and a bare anchor are not tree links"))))

    (test "an ADR number with no record and no documented gap is refused"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file! (docs-file fixture "design.md") "\nSee ADR-999.\n"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a dangling ADR reference fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/design.md: ADR-999 has no record in docs/adr/ "
            "and is not one of the documented gaps")
           "the finding names the ADR number"))))

    (test "a Section reference with no numbered heading is refused"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file! (docs-file fixture "design.md") "\nSee Section 99.9.\n"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a dangling Section reference fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/design.md: Section 99.9 has no numbered heading "
            "anywhere in docs/")
           "the finding names the section number"))))

    (test "an inline tree path that is not in the tree is refused"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file! (docs-file fixture "design.md")
                           "\nSee `host/crates/no-such/src/lib.rs`.\n"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a missing path fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/design.md: path host/crates/no-such/src/lib.rs "
            "is not in the tree")
           "the finding names the missing path"))))

    (test "a stale entry in the repository layout is refused"
      (with-gate-fixture
        (lambda (fixture)
          (let ((path (docs-file fixture "repository.md")))
            (write-file-text
             path
             (insert-before (copy-file-text path) "```\n\nTooling:"
                            "stale-top-level/           not in the tree"))))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a stale layout entry fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/repository.md: the layout names stale-top-level, "
            "which is not in the tree")
           "the finding names the stale directory"))))

    (test "a top-level entry omitted from the repository layout is refused"
      (with-gate-fixture
        (lambda (fixture)
          (let ((path (docs-file fixture "repository.md")))
            (write-file-text
             path
             (drop-lines-with (copy-file-text path)
                              "the configuration vocabulary"))))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "an omitted layout entry fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/repository.md: the layout omits top-level entry config, "
            "which is in the tree")
           "the finding names the omitted top-level entry"))))

    (test "a CLI flag no anansi binary accepts is refused"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file! (docs-file fixture "design.md")
                           "\nRun `anansi --data-dir`.\n"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "an unknown CLI flag fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/design.md: CLI flag --data-dir is named in the documents "
            "but no anansi binary accepts it")
           "the finding names the flag"))))

    (test "a maak task the task file does not export is refused"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file! (docs-file fixture "design.md")
                           "\nRun `maak definitely-not-a-task`.\n"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a missing task fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/design.md: maak definitely-not-a-task "
            "is not a task in maak.scm")
           "the finding names the task"))))

    (test "an ANANSI_* variable no file reads is refused"
      (let* ((variable (string-append "ANANSI_" "NOT_A_REAL_VARIABLE"))
             (sentence (string-append "docs/design.md: " variable
                                      " is named in the documents but "
                                      "no file in the tree reads it")))
        (with-gate-fixture
          (lambda (fixture)
            ;; The name is assembled so this spec's own source does not read it.
            (append-to-file! (docs-file fixture "design.md")
                             (string-append "\nSet `" variable "`.\n")))
          (lambda (result)
            (assert-equal #:expect 1 #:got (car result)
              #:name "an unread variable fails the gate")
            (assert-mentions (cdr result) sentence
                             "the finding names the variable")))))

    (test "a settings row missing from the manual is refused"
      (with-gate-fixture
        (lambda (fixture)
          (let ((path (docs-file fixture "manual.md")))
            (write-file-text
             path
             (drop-lines-with (copy-file-text path) "| `key-scheme` |"))))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a missing settings row fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/manual.md: the settings table has no row for key-scheme, "
            "which is in config/key-specs.scm")
           "the finding names the missing setting"))))

    (test "a settings row whose default disagrees with the key-specs is refused"
      (with-gate-fixture
        (lambda (fixture)
          (replace-in-file! (docs-file fixture "manual.md")
                            "| `key-scheme` | `emacs`, `cua`, `vi` | `emacs` |"
                            "| `key-scheme` | `emacs`, `cua`, `vi` | `vi` |"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a stale default fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "setting key-scheme says its default is vi; "
            "config/key-specs.scm says emacs")
           "the finding names the setting, the manual's value and the live value"))))

    (test "a key table row that binds a command to the wrong key is refused"
      (with-gate-fixture
        (lambda (fixture)
          (replace-in-file! (docs-file fixture "manual.md")
                            "| `C-x C-f` | `C-o` | `open` |"
                            "| `C-x C-Z` | `C-o` | `open` |"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a wrong key binding fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "the key table says C-x C-Z runs open in emacs, "
            "but core/anansi/keys.scm binds C-x C-Z to nothing")
           "the finding names the key, the command and the scheme"))))

    (test "a key table row that says a bound command has no binding is refused"
      (with-gate-fixture
        (lambda (fixture)
          (replace-in-file! (docs-file fixture "manual.md")
                            "| `g` | `F5` | `reload` |"
                            "| `—` | `F5` | `reload` |"))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a missing binding fails the gate")
          (assert-mentions (cdr result) "the key table says reload has no emacs binding"
                           "the finding names the command and the scheme"))))

    (test "a Section 3.6 cell that disagrees with the adapter audit is refused"
      (with-gate-fixture
        (lambda (fixture)
          (replace-in-file!
           (docs-file fixture "architecture.md")
           (string-append
            "| find with match count | yes | "
            "yes: native (`WebKitFindController`) | "
            "negotiated: libservo 0.9 has no native find; the host's content-script find "
            "counts through `evaluate` |")
           (string-append
            "| find with match count | yes | "
            "no: native (`WebKitFindController`) | "
            "negotiated: libservo 0.9 has no native find; the host's content-script find "
            "counts through `evaluate` |")))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a wrong matrix answer fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "Section 3.6 row `find with match count': the WebKit column "
            "says `no', but the WebKit adapter answers `yes'")
           "the finding names the row, the column and the adapter's answer"))))

    (test "a Section 3.6 row missing from the matrix is refused"
      (with-gate-fixture
        (lambda (fixture)
          (replace-in-file!
           (docs-file fixture "architecture.md")
           (string-append
            "| inject CSS | yes | yes | "
            "no: libservo 0.9 has no `document.adoptedStyleSheets`, which the host's "
            "content script needs |\n")
           ""))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a missing row fails the gate")
          (assert-mentions (cdr result)
                           "Section 3.6 has no row for `inject CSS'"
                           "the finding names the missing row"))))

    (test "an ADR missing from the index is refused"
      (with-gate-fixture
        (lambda (fixture)
          (let ((path (docs-file fixture "adr/README.md")))
            (write-file-text path
                             (drop-lines-with (copy-file-text path)
                                              "034-view-backend-default.md"))))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "an unindexed ADR fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/adr/README.md: the index has no row for "
            "034-view-backend-default.md")
           "the finding names the record"))))

    (test "an ADR without the standard heading is refused"
      (with-gate-fixture
        (lambda (fixture)
          (replace-in-file! (docs-file fixture "adr/034-view-backend-default.md")
                            "# ADR-034 — " "# ADR-034: "))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a malformed ADR heading fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/adr/034-view-backend-default.md: the heading is not the "
            "standard")
           "the finding names the record and the standard"))))

    (test "an ADR without its Status/Date/Milestone header is refused"
      (with-gate-fixture
        (lambda (fixture)
          (let ((path (docs-file fixture "adr/034-view-backend-default.md")))
            (write-file-text path (drop-lines-with (copy-file-text path) "- Status:"))))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "a missing ADR header fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/adr/034-view-backend-default.md: the standard header is "
            "missing Status")
           "the finding names the missing header field"))))

    (test "an index row naming a record that does not exist is refused"
      (with-gate-fixture
        (lambda (fixture)
          (append-to-file! (docs-file fixture "adr/README.md")
                           (string-append
                            "\n| [ADR-099](099-no-such-record.md) | a record that is"
                            " not there | accepted | 2026-12-18 | M0 |\n")))
        (lambda (result)
          (assert-equal #:expect 1 #:got (car result)
            #:name "an index row without a record fails the gate")
          (assert-mentions
           (cdr result)
           (string-append
            "docs/adr/README.md: the index names 099-no-such-record.md, "
            "which is not in docs/adr/")
           "the finding names the missing record"))))

    (test "a bad command line exits 2 and prints usage"
      (let* ((root (getcwd))
             (script (string-append root "/scripts/docs-consistency.scm"))
             (command
              (format #f
                      (string-append
                       "cd ~a && LC_ALL=C.UTF-8 GUILE_AUTO_COMPILE=0 "
                       "GUILE_LOAD_PATH=./core:. ~a --no-auto-compile "
                       "-L core -L . ~a --no-such-option 2>&1")
                      (shell-quote root)
                      (shell-quote (guile))
                      (shell-quote script)))
             (port (open-input-pipe command))
             (text (get-string-all port))
             (status (close-pipe port)))
        (assert-equal #:expect 2 #:got (status:exit-val status)
          #:name "an unusable command line is neither a pass nor a docs finding")
        (assert-mentions text "usage:"
                         "the error prints how to run the gate")))))

(define (spec)
  (veritas-run docs-consistency-suite))
