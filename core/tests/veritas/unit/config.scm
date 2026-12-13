;; anansi -- the configuration file, spec for `(anansi config)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M3-04's *done when* is four golden cases: an unknown key, a closed-set typo,
;; an include cycle, and `'dark` versus `"dark"`.  Each one is a claim about what
;; happens to a user's file, and each is asserted here through the same reader
;; the session starts with.
;;
;; The file is real Scheme evaluated with only two bindings, so the tests write
;; real files and evaluate them.  A test that faked the reader would prove the
;; fake agrees with itself; these prove the reader keeps the session startable
;; after a mistake, which is the property M3-04 asks for.
;;
;; The key-spec table is also asserted to be the only home of a default: the
;; starter file is rendered from it, and every row whose value is absent resolves
;; to the table's default rather than to a second copy in this module.

(define-module (veritas unit config)
  #:use-module (veritas veritas)
  #:use-module (anansi config)
  #:use-module (config key-specs)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 regex)
  #:use-module (fibers scheduler)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; ====== A directory of real configuration files ======

(define (temporary-directory)
  "The environment's temporary directory when it names one, else /tmp."
  (let ((from-environment (getenv "TMPDIR")))
    (if (and from-environment (> (string-length from-environment) 0))
      from-environment
      "/tmp")))

(define (fresh-directory)
  "Create a directory no other test in this process will use.

The name has no counter to read and write.  Veritas runs a suite's tests in
parallel fibers, so a `set!' and `+ 1' can interleave and hand two tests the
same name; `gensym' answers a name no other caller gets, in any fiber or
thread, and the process id keeps two processes apart."
  (let ((directory (format #f "~a/anansi-config-~a-~a"
                           (temporary-directory) (getpid) (gensym))))
    (mkdir directory)
    directory))

(define (remove-tree path)
  "Remove PATH, recursing into a directory."
  (if (file-is-directory? path)
    (begin
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (remove-tree (in-vicinity path name))))
                (scandir path))
      (rmdir path))
    (delete-file path)))

;; Run THUNK with a fresh directory, removing it afterwards.
(define (call-with-config-directory thunk)
  (let ((directory (fresh-directory)))
    ;; `dynamic-wind*' for the reason the session spec gives: Veritas runs tests
    ;; as fibers, and a plain `dynamic-wind' may run its cleanup while a fiber is
    ;; merely suspended, removing a directory the test is about to use again.
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk directory))
     (lambda () (remove-tree directory)))))

(define (write-text path text)
  "Write TEXT to PATH as UTF-8 text."
  (call-with-output-file path
                         (lambda (port) (display text port))))

;; ====== Reading findings ======

(define (finding-kinds config)
  (map config-finding-kind (config-findings config)))

(define (finding-with-kind config kind)
  (find (lambda (finding) (eq? (config-finding-kind finding) kind))
        (config-findings config)))

(define (finding-text config kind)
  (let ((finding (finding-with-kind config kind)))
    (and finding (config-finding-message finding))))

;; ====== The suite ======

(define config-suite
  (suite "the config file is Scheme with two forms, and a mistake is a finding"
    (test "the key-spec table is the one home of every default"
      (assert-equal #:expect '(key-scheme which-key which-key-delay
                                          tab-unload-idle open-new-tab-policy
                                          strip-position strip-width theme
                                          modes blocklist user-css repl
                                          keepassxc-database keepassxc-key-file
                                          keepassxc-password-command)
        #:got (map key-spec-name key-specs)
        #:name "the inventory is the documented row order")
      (assert-equal #:expect (length key-specs)
        #:got (length (delete-duplicates (map key-spec-name key-specs)))
        #:name "no setting is listed twice")
      (let ((defaults (load-config-file #f)))
        (assert-true (config-ok? defaults)
          #:name "no file is not a finding")
        (assert-equal #:expect 'emacs
          #:got (config-value defaults 'key-scheme)
          #:name "the key scheme starts as emacs")
        (assert-equal #:expect #t
          #:got (config-value defaults 'which-key)
          #:name "which-key is on until a file says otherwise")
        (assert-equal #:expect 600
          #:got (config-value defaults 'which-key-delay)
          #:name "the keys appear after three fifths of a second")
        (assert-equal #:expect 1800
          #:got (config-value defaults 'tab-unload-idle)
          #:name "a hidden tab idles for half an hour")
        (assert-equal #:expect 'child
          #:got (config-value defaults 'open-new-tab-policy)
          #:name "a new tab starts a child of its opener")
        (assert-equal #:expect 'system
          #:got (config-value defaults 'theme)
          #:name "the chrome follows the system theme")
        (assert-equal #:expect (length key-specs)
          #:got (length (config-resolved defaults))
          #:name "every row resolves, explicitly or by default")))

    (test "a file overlays the default, and the last write wins"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append
                        "(anansi! 'key-scheme 'vi\n"
                        "             'theme \"dark\"\n"
                        "             'tab-unload-idle 90)\n"
                        "(anansi! 'theme 'dark)\n"))
           (let ((config (load-config-file path)))
             (assert-true (config-ok? config)
               #:name "a valid file has no findings")
             (assert-equal #:expect 'vi
               #:got (config-value config 'key-scheme)
               #:name "a symbol value is accepted")
             (assert-equal #:expect 'dark
               #:got (config-value config 'theme)
               #:name "the later call wins over the earlier one")
             (assert-equal #:expect 90
               #:got (config-value config 'tab-unload-idle)
               #:name "an integer setting keeps its number")
             (assert-equal #:expect "key-scheme = vi"
               #:got (car (string-split (config-print-text config) #\newline))
               #:name "the printed form names the effective value"))))))

    (test "a list of names and a path are rows a mode can read (M3-08)"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append
                        "(anansi! 'modes '(\"blocklist\" zoom)\n"
                        "             'blocklist '(\"ads.example.com\" \"t.example\")\n"
                        "             'user-css \"/home/u/style.css\")\n"))
           (let ((config (load-config-file path)))
             (assert-true (config-ok? config)
               #:name "both new types accept what a person writes")
             (assert-equal #:expect '("blocklist" "zoom")
               #:got (config-value config 'modes)
               #:name "a symbol in a string-list is kept as its name")
             (assert-equal #:expect '("ads.example.com" "t.example")
               #:got (config-value config 'blocklist)
               #:name "the blocklist keeps its patterns in order")
             (assert-equal #:expect "/home/u/style.css"
               #:got (config-value config 'user-css)
               #:name "a string row keeps its text")
             (let ((defaults (load-config-file #f)))
               (assert-equal #:expect '()
                 #:got (config-value defaults 'modes)
                 #:name "no file enables no modes")
               (assert-equal #:expect ""
                 #:got (config-value defaults 'user-css)
                 #:name "and injects no stylesheet")))))))

    (test "a string-list of something that is not a name is a finding"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path "(anansi! 'modes '(\"dark\" 7))\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(invalid-value)
               #:got (finding-kinds config)
               #:name "the row is refused by name")
             (assert-matches #:pattern (make-regexp "expected a list of names")
               #:got (finding-text config 'invalid-value)
               #:name "the finding says what shape the row has")
             (assert-equal #:expect '()
               #:got (config-value config 'modes)
               #:name "the default stays in force"))))))

    (test "an unknown key is a finding, not a failure"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       "(anansi! 'no-such-setting 1 'tab-unload-idle 45)\n")
           (let ((config (load-config-file path)))
             (assert-false (config-ok? config)
               #:name "the checker has something to report")
             (assert-equal #:expect '(unknown-key)
               #:got (finding-kinds config)
               #:name "the diagnostic has its own kind")
             (assert-matches #:pattern (make-regexp "unknown setting no-such-setting")
               #:got (finding-text config 'unknown-key)
               #:name "the finding names the row this build does not know")
             (assert-equal #:expect 45
               #:got (config-value config 'tab-unload-idle)
               #:name "a neighbouring valid setting still takes effect")
             (assert-matches #:pattern (make-regexp "unknown setting no-such-setting")
               #:got (config-diagnostics-text config)
               #:name "the printed diagnostics carry the finding"))))))

    (test "a closed-set typo is a finding and leaves the default"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path "(anansi! 'key-scheme 'vim)\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(invalid-value)
               #:got (finding-kinds config)
               #:name "a value outside the closed set is refused")
             (assert-matches
               #:pattern (make-regexp "expected one of emacs, cua, vi")
               #:got (finding-text config 'invalid-value)
               #:name "the finding names the choices rather than only saying no")
             (assert-equal #:expect 'emacs
               #:got (config-value config 'key-scheme)
               #:name "the session starts with the table's default"))))))

    (test "an include cycle is named and does not recurse forever"
      (call-with-config-directory
       (lambda (directory)
         (let ((first (in-vicinity directory "a.scm"))
               (second (in-vicinity directory "b.scm")))
           (write-text first
                       "(anansi! 'key-scheme 'vi)\n(anansi-include \"b.scm\")\n")
           (write-text second "(anansi-include \"a.scm\")\n")
           (let ((config (load-config-file first)))
             (assert-equal #:expect '(include-cycle)
               #:got (finding-kinds config)
               #:name "the cycle is the one finding")
             (assert-matches #:pattern (make-regexp "include cycle")
               #:got (finding-text config 'include-cycle)
               #:name "the finding says what went wrong")
             (assert-matches #:pattern (make-regexp "a\\.scm -> .*b\\.scm -> .*a\\.scm")
               #:got (finding-text config 'include-cycle)
               #:name "the finding names the whole chain")
             (assert-equal #:expect 'vi
               #:got (config-value config 'key-scheme)
               #:name "the setting before the cycle still loaded")
             (assert-equal #:expect 2
               #:got (length (config-files config))
               #:name "each file in the chain is visited once"))))))

    ;; A load can be suspended while another one runs: Veritas runs a suite's
    ;; tests in parallel fibers, and the scheduler preempts a fiber at safe
    ;; points.  This starts the second load from a form, which is the same
    ;; overlap with a fixed order, so it fails the same way every time when the
    ;; loader keeps its state in module variables instead of in the load.
    (test "a load started inside a load keeps its own settings and findings"
      (call-with-config-directory
       (lambda (directory)
         (let ((inner (in-vicinity directory "inner.scm"))
               (outer (in-vicinity directory "outer.scm")))
           (write-text inner "(anansi! 'no-such-setting 1)\n")
           (write-text outer
                       (string-append
                        "(anansi! 'key-scheme 'vi)\n"
                        "(anansi! 'modes\n"
                        "         (list (if (null? ((@@ (anansi config) config-findings)\n"
                        "                           ((@@ (anansi config) load-config-file)\n"
                        "                            \"" inner "\")))\n"
                        "                     \"clean\" \"dirty\")))\n"))
           (let ((config (load-config-file outer)))
             (assert-equal #:expect #f
               #:got (find (lambda (finding)
                             (eq? (config-finding-kind finding) 'unknown-key))
                           (config-findings config))
               #:name "the nested file's finding stays with the nested load")
             (assert-equal #:expect 'vi
               #:got (config-value config 'key-scheme)
               #:name "the outer file's earlier setting survives the nested load")
             (assert-equal #:expect '("dirty")
               #:got (config-value config 'modes)
               #:name "the nested load's answer reaches the form that asked")
             (assert-equal #:expect '("outer.scm")
               #:got (map basename (config-files config))
               #:name "the file list names the files this load reached"))))))

    (test "'dark and \"dark\" name the same closed-set value"
      (call-with-config-directory
       (lambda (directory)
         (let ((quoted (in-vicinity directory "quoted.scm"))
               (string (in-vicinity directory "string.scm")))
           (write-text quoted "(anansi! 'theme 'dark)\n")
           (write-text string "(anansi! 'theme \"dark\")\n")
           (let ((left (load-config-file quoted))
                 (right (load-config-file string)))
             (assert-equal #:expect 'dark
               #:got (config-value left 'theme)
               #:name "a quoted symbol is a theme")
             (assert-equal #:expect 'dark
               #:got (config-value right 'theme)
               #:name "a string is the same theme")
             (assert-equal #:expect (config-print-text left)
               #:got (config-print-text right)
               #:name "both spellings resolve to the same printed configuration"))))))

    (test "an include resolves beside the including file"
      (call-with-config-directory
       (lambda (directory)
         (let ((subdirectory (in-vicinity directory "parts")))
           (mkdir subdirectory)
           (let ((main (in-vicinity directory "config.scm"))
                 (part (in-vicinity subdirectory "tabs.scm")))
             (write-text main
                         (string-append
                          "(anansi! 'key-scheme 'cua)\n"
                          "(anansi-include \"parts/tabs.scm\")\n"))
             (write-text part
                         "(anansi! 'strip-width 34)\n(anansi-include \"nested.scm\")\n")
             (write-text (in-vicinity subdirectory "nested.scm")
                         "(anansi! 'tab-unload-idle 'off)\n")
             (let ((config (load-config-file main)))
               (assert-true (config-ok? config)
                 #:name "relative includes resolve from the including file")
               (assert-equal #:expect 'cua
                 #:got (config-value config 'key-scheme)
                 #:name "the main file's setting survives")
               (assert-equal #:expect 34
                 #:got (config-value config 'strip-width)
                 #:name "the first include's setting takes effect")
               (assert-equal #:expect 'off
                 #:got (config-value config 'tab-unload-idle)
                 #:name "the nested include resolves from its own directory")
               (assert-equal #:expect 3
                 #:got (length (config-files config))
                 #:name "the file list records all three files")))))))

    (test "a missing include is a finding and the rest still loads"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       "(anansi-include \"gone.scm\")\n(anansi! 'theme 'light)\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(unreadable)
               #:got (finding-kinds config)
               #:name "the missing include is the finding")
             (assert-equal #:expect 'light
               #:got (config-value config 'theme)
               #:name "the form after the failed include still runs"))))))

    (test "keyword names and #:allow-other-keys read a newer file"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append
                        "(anansi! #:key-scheme 'cua #:allow-other-keys\n"
                        "             #:future-setting 1)\n"))
           (let ((config (load-config-file path)))
             (assert-equal #:expect 'cua
               #:got (config-value config 'key-scheme)
               #:name "a keyword is a setting name")
             (assert-equal #:expect '(unknown-key)
               #:got (finding-kinds config)
               #:name "an unknown keyword is still reported rather than dropped")
             (assert-equal #:expect 1
               #:got (length (config-findings config))
               #:name "the compatibility flag itself is not a finding"))))))

    (test "a value outside its bounds is refused with the bound"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path "(anansi! 'strip-width 99)\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(invalid-value)
               #:got (finding-kinds config)
               #:name "the bound is a value rule, not a crash")
             (assert-matches #:pattern (make-regexp "above the maximum 60")
               #:got (finding-text config 'invalid-value)
               #:name "the finding names the bound")
             (assert-equal #:expect 20
               #:got (config-value config 'strip-width)
               #:name "the tab strip keeps the table's default"))))))

    (test "a file that cannot be read is one finding and no settings"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path "(anansi! 'theme 'dark\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(failed-form)
               #:got (finding-kinds config)
               #:name "a syntax error does not escape the loader")
             (assert-true (config-fatal? config)
               #:name "an unclosed form makes the file fatal")
             (assert-equal #:expect 'system
               #:got (config-value config 'theme)
               #:name "the session still has every default"))))))

    (test "a form that raises is fatal, and the finding names the line and the form"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append "(anansi! 'key-scheme 'vi)\n"
                                      "(car 1)\n"
                                      "(anansi! 'theme 'dark)\n"))
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(failed-form)
               #:got (finding-kinds config)
               #:name "the raising form is the one finding")
             (assert-true (config-fatal? config)
               #:name "a form that raises makes the file fatal")
             (assert-matches #:pattern (make-regexp "line 2")
               #:got (finding-text config 'failed-form)
               #:name "the finding names the line the form is on")
             (assert-matches #:pattern (make-regexp (regexp-quote "(car 1)"))
               #:got (finding-text config 'failed-form)
               #:name "the finding quotes the form that raised")
             (assert-equal #:expect 'emacs
               #:got (config-value config 'key-scheme)
               #:name "no setting from a failed file is applied, not even an earlier one")
             (assert-equal #:expect 'system
               #:got (config-value config 'theme)
               #:name "and the form after the failure is not evaluated"))))))

    (test "the file stamp is what a monitor compares"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (assert-equal #:expect #f
             #:got (config-file-stamp path)
             #:name "a path that names no file has no stamp")
           (write-text path "(anansi! 'theme 'dark)\n")
           (let ((before (config-file-stamp path)))
             (assert-true (pair? before)
               #:name "a file has a stamp")
             (write-text path "(anansi! 'theme 'light)\n")
             (assert-true (not (equal? before (config-file-stamp path)))
               #:name "a rewrite changes the stamp")
             (assert-true (equal? (config-file-stamp path)
                                  (config-file-stamp path))
               #:name "an unchanged file stamps the same twice"))))))

    (test "the starter file is rendered from the table"
      (let ((text (config-default-text)))
        (for-each
         (lambda (spec)
           (assert-matches
             #:pattern
             (make-regexp
              (string-append "\\(anansi! '"
                             (regexp-quote (symbol->string (key-spec-name spec)))
                             " "))
             #:got text
             #:name (format #f "the starter file names ~a" (key-spec-name spec))))
         key-specs)
        (assert-matches #:pattern (make-regexp "anansi-include")
          #:got text
          #:name "the starter file teaches the include form")))))

(define (spec)
  (veritas-run config-suite))
