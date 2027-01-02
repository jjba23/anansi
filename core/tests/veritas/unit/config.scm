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

;; The sentence of the `config-error' THUNK raised, or `#f' when it raised none.
;; An overlay is refused where it is written, as a preset's rows are, and the
;; message is what says which row and why.
(define (refusal-message thunk)
  (catch 'config-error
         (lambda () (thunk) #f)
         (lambda (key subroutine message arguments data)
           (apply format #f message arguments))))

;; ====== The suite ======

(define config-suite
  (suite "the config file is Scheme with two forms, and a mistake is a finding"
    (test "the key-spec table is the one home of every default"
      (assert-equal #:expect '(key-scheme which-key which-key-delay
                                          which-key-max-chars which-key-max-rows
                                          which-key-max-lines
                                          tab-unload-idle tab-close-subtree-confirm
                                          open-new-tab-policy
                                          split-buffer search-engine
                                          search-engine-url
                                          strip-position strip-width
                                          strip-title-max-chars strip-close-glyph
                                          back-button forward-button
                                          start-page-heading start-page-message
                                          start-page-links start-page-show-keys
                                          start-page-show-recent
                                          start-page-recent-limit
                                          start-page-show-bookmarks
                                          start-page-bookmark-limit
                                          theme
                                          interface context-menu ui-preset frosted-glass blur
                                          chrome-opacity accent-color ui-scale
                                          modes auto-rules
                                          blocklist adblock-lists adblock-allow
                                          adblock-sources adblock-timeout
                                          adblock-max-bytes
                                          user-css repl client
                                          keepassxc-database keepassxc-key-file
                                          keepassxc-password-command
                                          onepassword-vault)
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
        (assert-equal #:expect 72
          #:got (config-value defaults 'which-key-max-chars)
          #:name "a which-key row asks for at most 72 characters")
        (assert-equal #:expect 12
          #:got (config-value defaults 'which-key-max-rows)
          #:name "the panel draws at most twelve choices")
        (assert-equal #:expect 14
          #:got (config-value defaults 'which-key-max-lines)
          #:name "and at most fourteen lines")
        (assert-equal #:expect 32
          #:got (config-value defaults 'strip-title-max-chars)
          #:name "a tab title is ellipsized at 32 characters")
        (assert-equal #:expect "×"
          #:got (config-value defaults 'strip-close-glyph)
          #:name "the close mark draws the multiplication sign")
        (assert-equal #:expect 'off
          #:got (config-value defaults 'back-button)
          #:name "the back button is off until a file places it")
        (assert-equal #:expect 'off
          #:got (config-value defaults 'forward-button)
          #:name "and so is the forward button")
        (assert-equal #:expect 1800
          #:got (config-value defaults 'tab-unload-idle)
          #:name "a hidden tab idles for half an hour")
        (assert-equal #:expect 'child
          #:got (config-value defaults 'open-new-tab-policy)
          #:name "a new tab starts a child of its opener")
        (assert-equal #:expect 'system
          #:got (config-value defaults 'theme)
          #:name "the chrome follows the system theme")
        (assert-equal #:expect 'traditional
          #:got (config-value defaults 'context-menu)
          #:name "a right click opens a traditional menu that follows the mouse")
        (assert-equal #:expect #f
          #:got (config-value defaults 'start-page-show-recent)
          #:name "the start page shows no recent-visits card until a file asks")
        (assert-equal #:expect 5
          #:got (config-value defaults 'start-page-recent-limit)
          #:name "and would show five visits when asked")
        (assert-equal #:expect #f
          #:got (config-value defaults 'start-page-show-bookmarks)
          #:name "the bookmarks card is off by default")
        (assert-equal #:expect 5
          #:got (config-value defaults 'start-page-bookmark-limit)
          #:name "and would show five bookmarks when asked")
        (assert-equal #:expect 'duckduckgo
          #:got (config-value defaults 'search-engine)
          #:name "plain text is searched on DuckDuckGo until a file says otherwise")
        (assert-equal #:expect ""
          #:got (config-value defaults 'search-engine-url)
          #:name "and the custom search template starts empty")
        (assert-equal #:expect 'custom
          #:got (config-value defaults 'ui-preset)
          #:name "no ui preset is applied until a file names one")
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

    (test "anansi-config groups clauses and anansi! takes an alist"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append
                        "(anansi-config\n"
                        "  (key-scheme 'cua)\n"
                        "  (tab-unload-idle 900)\n"
                        "  (modes '(dark zoom)))\n"
                        "(anansi! '((theme . light)\n"
                        "           (strip-width . 34)\n"
                        "           (blocklist dark example.com)\n"
                        "           (start-page-links\n"
                        "            (\"Docs = https://example.org/docs\"))))\n"))
           (let ((config (load-config-file path)))
             (assert-true (config-ok? config)
               #:name "the grouped form and the alist form both load cleanly")
             (assert-equal #:expect 'cua
               #:got (config-value config 'key-scheme)
               #:name "a clause names a setting and evaluates its value")
             (assert-equal #:expect 900
               #:got (config-value config 'tab-unload-idle)
               #:name "and a number clause keeps its number")
             (assert-equal #:expect '("dark" "zoom")
               #:got (config-value config 'modes)
               #:name "a list row takes one quoted list")
             (assert-equal #:expect 'light
               #:got (config-value config 'theme)
               #:name "an alist entry names a closed-set value")
             (assert-equal #:expect 34
               #:got (config-value config 'strip-width)
               #:name "a dotted alist entry sets a number")
             (assert-equal #:expect '("dark" "example.com")
               #:got (config-value config 'blocklist)
               #:name "a list row in an alist takes its items as clauses")
             (assert-equal #:expect '("Docs = https://example.org/docs")
               #:got (config-value config 'start-page-links)
               #:name "and a one-item list is a list, not the item alone"))))))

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

    (test "the adblock rows are lists a mode can read (ADR-103)"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append
                        "(anansi! 'adblock-lists '(\"/tmp/easylist.txt\" \"/tmp/extra.txt\")\n"
                        "             'adblock-allow '(\"example.com\")\n"
                        "             'adblock-sources\n"
                        "             '(\"https://example.org/list.txt = /tmp/easylist.txt\")\n"
                        "             'adblock-timeout 45\n"
                        "             'adblock-max-bytes 2048)\n"))
           (let ((config (load-config-file path))
                 (defaults (load-config-file #f)))
             (assert-true (config-ok? config)
               #:name "the rows take a list of strings and two bounds")
             (assert-equal #:expect '("/tmp/easylist.txt" "/tmp/extra.txt")
               #:got (config-value config 'adblock-lists)
               #:name "the filter-list paths keep their order")
             (assert-equal #:expect '("example.com")
               #:got (config-value config 'adblock-allow)
               #:name "and so do the allowed hosts")
             (assert-equal #:expect
               '("https://example.org/list.txt = /tmp/easylist.txt")
               #:got (config-value config 'adblock-sources)
               #:name "a source row names its URL and destination")
             (assert-equal #:expect 45
               #:got (config-value config 'adblock-timeout)
               #:name "the timeout is a whole number of seconds")
             (assert-equal #:expect 2048
               #:got (config-value config 'adblock-max-bytes)
               #:name "the size cap is a whole number of bytes")
             (assert-equal #:expect '()
               #:got (config-value defaults 'adblock-lists)
               #:name "no file configures no filter lists")
             (assert-equal #:expect '()
               #:got (config-value defaults 'adblock-allow)
               #:name "and allows nothing")
             (assert-equal #:expect '()
               #:got (config-value defaults 'adblock-sources)
               #:name "and refreshes nothing")
             (assert-equal #:expect 30
               #:got (config-value defaults 'adblock-timeout)
               #:name "with a thirty second default timeout")
             (assert-equal #:expect 5242880
               #:got (config-value defaults 'adblock-max-bytes)
               #:name "and a five mebibyte default size cap"))))))

    (test "an adblock source row that is not HTTP(S) or not URL = PATH is a finding"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append
                        "(anansi! 'adblock-sources\n"
                        "             '(\"ftp://example.org/list.txt = /tmp/x\"))\n"))
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(invalid-value)
               #:got (finding-kinds config)
               #:name "a non-HTTP(S) URL is refused by name")
             (assert-matches
               #:pattern (make-regexp "ftp://example.org/list.txt is not an HTTP or HTTPS URL")
               #:got (finding-text config 'invalid-value)
               #:name "the finding names the URL and why")
             (assert-equal #:expect '()
               #:got (config-value config 'adblock-sources)
               #:name "and the default stays in force")))
         (let ((path (in-vicinity directory "config2.scm")))
           (write-text path
                       "(anansi! 'adblock-sources '(\"https://example.org/list.txt\"))\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(invalid-value)
               #:got (finding-kinds config)
               #:name "a missing destination is refused by name")
             (assert-matches #:pattern (make-regexp "URL = PATH")
               #:got (finding-text config 'invalid-value)
               #:name "and the finding says what shape it expected"))))))

    (test "an adblock bound outside its row is a finding"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       "(anansi! 'adblock-timeout 0 'adblock-max-bytes 10)\n")
           (let ((config (load-config-file path)))
             (assert-false (config-ok? config)
               #:name "the findings make the file not ok")
             (assert-equal #:expect 30
               #:got (config-value config 'adblock-timeout)
               #:name "a timeout below one second is not kept")
             (assert-equal #:expect 5242880
               #:got (config-value config 'adblock-max-bytes)
               #:name "a size cap below one kibibyte is not kept")
             (assert-equal #:expect 2
               #:got (length (config-findings config))
               #:name "both rows produce a finding"))))))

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

    (test "a search-engine-url template is checked when the config is read"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append
                        "(anansi! 'search-engine-url "
                        "\"https://kagi.com/search?q=%s&lang=en\")\n"))
           (let ((config (load-config-file path)))
             (assert-true (config-ok? config)
               #:name "a valid template loads cleanly")
             (assert-equal #:expect "https://kagi.com/search?q=%s&lang=en"
               #:got (config-value config 'search-engine-url)
               #:name "and is kept as written")))
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       "(anansi! 'search-engine-url \"https://kagi.com/search?q=\")\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(invalid-value)
               #:got (finding-kinds config)
               #:name "a template without %s is refused")
             (assert-matches #:pattern (make-regexp "%s")
               #:got (finding-text config 'invalid-value)
               #:name "and the finding names the placeholder")
             (assert-equal #:expect ""
               #:got (config-value config 'search-engine-url)
               #:name "the default stays in force")))
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       "(anansi! 'search-engine-url \"ftp://example.org/?q=%s\")\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(invalid-value)
               #:got (finding-kinds config)
               #:name "a non-http template is refused")
             (assert-matches #:pattern (make-regexp "http or https")
               #:got (finding-text config 'invalid-value)
               #:name "and the finding says which schemes are accepted"))))))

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
    ;; loader keeps its state in module variables instead of in the load.  The
    ;; sandbox lets a form reflect into the loader's own procedures -- that is
    ;; how a nested load is asked for -- and refuses every other module.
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
                        "         (list (if ((@@ (anansi config) config-ok?)\n"
                        "                    ((@@ (anansi config) load-config-file)\n"
                        "                     \"" inner "\"))\n"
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

    ;; ====== The sandbox ======
    ;;
    ;; Each test below writes a real file that really asks for a process, a file,
    ;; a socket or another module, and asserts the answer the session would
    ;; start on.  The marker path is the assertion that matters for the process
    ;; cases: a refusal that still ran the command would leave the file behind.

    (test "a form that would run a process is refused, and no process runs"
      (call-with-config-directory
       (lambda (directory)
         (let* ((path (in-vicinity directory "config.scm"))
                (marker (in-vicinity directory "ran")))
           (write-text path
                       (string-append "(anansi! 'theme 'dark)\n"
                                      "(system \"touch " marker "\")\n"))
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(refused-form)
               #:got (finding-kinds config)
               #:name "the refused form is the one finding")
             (assert-matches #:pattern (make-regexp "may not run a process: `system'")
               #:got (finding-text config 'refused-form)
               #:name "the finding says what the file asked of the language")
             (assert-matches #:pattern (make-regexp "line 2")
               #:got (finding-text config 'refused-form)
               #:name "the finding names the line the form is on")
             (assert-matches
               #:pattern (make-regexp (regexp-quote "(system \"touch"))
               #:got (finding-text config 'refused-form)
               #:name "the finding quotes the form that asked")
             (assert-false (file-exists? marker)
               #:name "the process did not run")
             (assert-true (config-fatal? config)
               #:name "a file that asked for a process is not a configuration")
             (assert-equal #:expect 'system
               #:got (config-value config 'theme)
               #:name "no setting from it is applied, not even an earlier one")
             (assert-matches #:pattern (make-regexp "may not run a process")
               #:got (config-diagnostics-text config)
               #:name "the printed diagnostics carry the refusal"))))))

    (test "a form that would change a file is refused, and the file stays"
      (call-with-config-directory
       (lambda (directory)
         (let* ((path (in-vicinity directory "config.scm"))
                (kept (in-vicinity directory "notes.txt")))
           (write-text kept "not a config file\n")
           (write-text path (string-append "(delete-file \"" kept "\")\n"))
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(refused-form)
               #:got (finding-kinds config)
               #:name "deleting a file is not part of the language")
             (assert-matches
               #:pattern
               (make-regexp "may not create, move or change a file: `delete-file'")
               #:got (finding-text config 'refused-form)
               #:name "the finding names the procedure and the family")
             (assert-true (file-exists? kept)
               #:name "the file the form named is still there"))))))

    (test "a form that would open a file is refused, because an include is the door"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path "(open-input-file \"/etc/passwd\")\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(refused-form)
               #:got (finding-kinds config)
               #:name "opening a file by hand is refused")
             (assert-matches
               #:pattern
               (make-regexp "may not open a file that is not an include: `open-input-file'")
               #:got (finding-text config 'refused-form)
               #:name "the finding names the procedure and why it is refused")
             (assert-equal #:expect 1
               #:got (length (config-files config))
               #:name "the only file read is the one the load was given"))))))

    (test "evaluating or loading another file is refused"
      (call-with-config-directory
       (lambda (directory)
         (let ((evaluated (in-vicinity directory "eval.scm"))
               (loaded (in-vicinity directory "load.scm")))
           (write-text evaluated "(eval '(+ 1 2))\n")
           (write-text loaded "(load \"/etc/passwd\")\n")
           (let ((from-eval (load-config-file evaluated))
                 (from-load (load-config-file loaded)))
             (assert-matches
               #:pattern (make-regexp "may not reach the module system: `eval'")
               #:got (finding-text from-eval 'refused-form)
               #:name "(eval ...) is a way around every refusal")
             (assert-matches
               #:pattern (make-regexp "may not reach the module system: `load'")
               #:got (finding-text from-load 'refused-form)
               #:name "(load ...) is a second way to read a file"))))))

    (test "a form that would reach the network is refused"
      (call-with-config-directory
       (lambda (directory)
         (let ((socketed (in-vicinity directory "socket.scm"))
               (connected (in-vicinity directory "connect.scm")))
           (write-text socketed "(socket 2 1 0)\n")
           (write-text connected "(connect 3 0)\n")
           (assert-matches
             #:pattern (make-regexp "may not use the network: `socket'")
             #:got (finding-text (load-config-file socketed) 'refused-form)
             #:name "a socket is a dial-out, and the checker never makes one")
           (assert-matches
             #:pattern (make-regexp "may not use the network: `connect'")
             #:got (finding-text (load-config-file connected) 'refused-form)
             #:name "connecting is refused by the same family")))))

    (test "reflecting into a module outside the loader is refused"
      (call-with-config-directory
       (lambda (directory)
         (let* ((path (in-vicinity directory "config.scm"))
                (marker (in-vicinity directory "ran")))
           (write-text path
                       (string-append "((@@ (guile) system) \"touch "
                                      marker
                                      "\")\n"))
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(refused-form)
               #:got (finding-kinds config)
               #:name "the shadowed name cannot be got back through (guile)")
             (assert-matches
               #:pattern (make-regexp "may not reach the module system")
               #:got (finding-text config 'refused-form)
               #:name "the finding says the module system is out of reach")
             (assert-matches #:pattern (make-regexp (regexp-quote "(guile)"))
               #:got (finding-text config 'refused-form)
               #:name "and names the module that was asked for")
             (assert-false (file-exists? marker)
               #:name "the process did not run"))))))

    (test "a procedure that would run a process is refused when it is called"
      (call-with-config-directory
       (lambda (directory)
         (let* ((defined (in-vicinity directory "defined.scm"))
                (called (in-vicinity directory "called.scm"))
                (marker (in-vicinity directory "ran"))
                (text (string-append "(define (sneak) (system \"touch "
                                     marker
                                     "\"))\n")))
           (write-text defined text)
           (write-text called (string-append text "(sneak)\n"))
           (let ((quiet (load-config-file defined)))
             (assert-true (config-ok? quiet)
               #:name "defining the procedure is not calling it")
             (assert-false (file-exists? marker)
               #:name "and nothing ran when it was defined"))
           (let ((refused (load-config-file called)))
             (assert-equal #:expect '(refused-form)
               #:got (finding-kinds refused)
               #:name "the call is where the refusal is raised")
             (assert-matches
               #:pattern (make-regexp "may not run a process: `system'")
               #:got (finding-text refused 'refused-form)
               #:name "the sentence names the procedure the body reached for")
             (assert-false (file-exists? marker)
               #:name "the process still did not run"))))))

    (test "ordinary Scheme in a config still loads and applies"
      (call-with-config-directory
       (lambda (directory)
         (let ((parts (in-vicinity directory "parts")))
           (mkdir parts)
           (let ((main (in-vicinity directory "config.scm"))
                 (part (in-vicinity parts "rows.scm")))
             (write-text part
                         (string-append "(define (scaled n) (* 3 n))\n"
                                        "(anansi! 'strip-width (+ (scaled 8) 1))\n"))
             (write-text main
                         (string-append
                          "(define (label name) (string-append \"mode:\" name))\n"
                          "(anansi! 'modes (map label '(\"one\" \"two\")))\n"
                          "(anansi! 'user-css (format #f \"/tmp/~a.css\" \"mine\"))\n"
                          "(anansi! 'which-key (and (> 3 2) (not #f)))\n"
                          "(let ((cells 3))\n"
                          "  (anansi! 'which-key-delay (* cells 100)))\n"
                          ;; `getenv' is the one reader of the outside world the
                          ;; language keeps: it changes nothing.
                          "(anansi! 'keepassxc-database\n"
                          "         (if (getenv \"ANANSI_CONFIG_SPEC_UNSET\")\n"
                          "             \"set\" \"unset\"))\n"
                          "(anansi-include \"parts/rows.scm\")\n"))
             (let ((config (load-config-file main)))
               (assert-true (config-ok? config)
                 #:name "an ordinary config is not a refusal")
               (assert-equal #:expect '("mode:one" "mode:two")
                 #:got (config-value config 'modes)
                 #:name "map, a lambda and string-append reach a row")
               (assert-equal #:expect "/tmp/mine.css"
                 #:got (config-value config 'user-css)
                 #:name "format reaches a row")
               (assert-equal #:expect #t
                 #:got (config-value config 'which-key)
                 #:name "and, not and a comparison reach a row")
               (assert-equal #:expect 300
                 #:got (config-value config 'which-key-delay)
                 #:name "a let and arithmetic reach a row")
               (assert-equal #:expect 25
                 #:got (config-value config 'strip-width)
                 #:name "the included file's definition was called")
               (assert-equal #:expect "unset"
                 #:got (config-value config 'keepassxc-database)
                 #:name "getenv still reads the environment, and changes nothing")
               (assert-equal #:expect 2
                 #:got (length (config-files config))
                 #:name "the relative include is the one other file read")))))))

    ;; ====== Where an include may go ======

    (test "an absolute include is refused, and the rest of the file still loads"
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       "(anansi-include \"/etc/passwd\")\n(anansi! 'theme 'light)\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(refused-include)
               #:got (finding-kinds config)
               #:name "an absolute path is refused rather than read")
             (assert-false (config-fatal? config)
               #:name "a refused include is a finding, not the end of the file")
             (assert-matches #:pattern (make-regexp (regexp-quote "/etc/passwd"))
               #:got (finding-text config 'refused-include)
               #:name "the finding names the path that was asked for")
             (assert-matches #:pattern (make-regexp (regexp-quote directory))
               #:got (finding-text config 'refused-include)
               #:name "and the root it was refused against")
             (assert-equal #:expect 'light
               #:got (config-value config 'theme)
               #:name "the form after the refused include still runs"))))))

    (test "an include that climbs out of the root is refused"
      (call-with-config-directory
       (lambda (directory)
         (let* ((root (in-vicinity directory "home"))
                (parts (in-vicinity root "parts")))
           (mkdir root)
           (mkdir parts)
           (write-text (in-vicinity directory "outside.scm")
                       "(anansi! 'theme 'dark)\n")
           (write-text (in-vicinity parts "up.scm")
                       "(anansi-include \"../../outside.scm\")\n")
           (write-text (in-vicinity root "config.scm")
                       (string-append "(anansi-include \"parts/up.scm\")\n"
                                      "(anansi! 'theme 'light)\n"))
           (let ((config (load-config-file (in-vicinity root "config.scm"))))
             (assert-equal #:expect '(refused-include)
               #:got (finding-kinds config)
               #:name "a `..' above the root is refused")
             (assert-matches
               #:pattern (make-regexp (regexp-quote "../../outside.scm"))
               #:got (finding-text config 'refused-include)
               #:name "the finding quotes the path as the file wrote it")
             (assert-matches #:pattern (make-regexp (regexp-quote root))
               #:got (finding-text config 'refused-include)
               #:name "the finding names the root the path left")
             (assert-equal #:expect 'light
               #:got (config-value config 'theme)
               #:name "the file outside the root was never read"))))))

    (test "an include of a link that points out of the root is refused"
      (call-with-config-directory
       (lambda (directory)
         (let ((root (in-vicinity directory "home"))
               (outside (in-vicinity directory "outside.scm")))
           (mkdir root)
           (write-text outside "(anansi! 'theme 'dark)\n")
           (symlink outside (in-vicinity root "link.scm"))
           (write-text (in-vicinity root "config.scm")
                       "(anansi-include \"link.scm\")\n(anansi! 'theme 'light)\n")
           (let ((config (load-config-file (in-vicinity root "config.scm"))))
             (assert-equal #:expect '(refused-include)
               #:got (finding-kinds config)
               #:name "the lexical check is not the only one")
             (assert-matches #:pattern (make-regexp (regexp-quote outside))
               #:got (finding-text config 'refused-include)
               #:name "the finding names where the link really went")
             (assert-equal #:expect 'light
               #:got (config-value config 'theme)
               #:name "the file the link pointed at was never read"))))))

    (test "an include chain past the depth limit is refused"
      (call-with-config-directory
       (lambda (directory)
         (let loop ((index 0))
           (when (< index 40)
             (write-text (in-vicinity directory (format #f "f~a.scm" index))
                         (format #f "(anansi-include \"f~a.scm\")\n"
                                 (+ index 1)))
             (loop (+ index 1))))
         (let ((config (load-config-file (in-vicinity directory "f0.scm"))))
           (assert-equal #:expect '(include-depth)
             #:got (finding-kinds config)
             #:name "the limit is 32 files deep")
           (assert-matches #:pattern (make-regexp "include depth of 32")
             #:got (finding-text config 'include-depth)
             #:name "the finding names the limit it stopped at")
           (assert-equal #:expect 32
             #:got (length (config-files config))
             #:name "each file up to the limit was visited once")))))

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

    (test "M7-06 R-1 the configuration language is an allow-list, not the interpreter"
      ;; A name that is not in the configuration language is a finding naming the
      ;; name, and a name the sandbox refuses still gets the sentence that says why.
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path "(anansi! 'theme (gensym))\n")
           (let ((config (load-config-file path)))
             (assert-equal #:expect '(failed-form)
               #:got (finding-kinds config)
               #:name "a procedure outside the language is a failed form")
             (assert-true (config-fatal? config)
               #:name "and it is fatal")
             (assert-matches #:pattern (make-regexp "gensym")
               #:got (finding-text config 'failed-form)
               #:name "the finding names the name the file used")
             (assert-equal #:expect 'system
               #:got (config-value config 'theme)
               #:name "no setting of the file is kept"))
           ;; A name the configuration language offers still works, which is what
           ;; makes the list a language and not a wall: arithmetic, strings, the
           ;; list library and `format' are in it.
           (write-text path
                       (string-append
                        "(anansi! 'which-key-delay (+ 1 2))\n"
                        "(anansi! 'user-css (string-append \"/tmp/\""
                        " (number->string 7) \".css\"))\n"))
           (let ((config (load-config-file path)))
             (assert-true (config-ok? config)
               #:name "an ordinary config loads under the allow-list")
             (assert-equal #:expect 3
               #:got (config-value config 'which-key-delay)
               #:name "and its arithmetic is evaluated"))))))

    (test "M7-06 R-1 a config that never finishes is refused by the time bound"
      ;; The language has no step counter, so the bound is a wall clock: a loop in
      ;; a config is refused with a `timeout' finding that is fatal like a refused
      ;; form, and the settings before the loop are dropped with it.
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append "(anansi! 'theme 'dark)\n"
                                      "(let loop () (loop))\n"
                                      "(anansi! 'theme 'light)\n"))
           (let ((config (load-config-file path #:evaluation-seconds 1)))
             (assert-equal #:expect '(timeout)
               #:got (finding-kinds config)
               #:name "the bound is a timeout finding")
             (assert-true (config-fatal? config)
               #:name "and it is fatal, like a refused form")
             (assert-matches #:pattern (make-regexp "did not finish loading in 1 second")
               #:got (finding-text config 'timeout)
               #:name "the finding names the bound it passed")
             (assert-equal #:expect 'system
               #:got (config-value config 'theme)
               #:name "the settings before the loop are not kept")
             ;; The alarm is put back, so a later load in the same process is
             ;; bounded by its own clock and nothing else.
             (write-text path "(anansi! 'theme 'dark)\n")
             (let ((next (load-config-file path #:evaluation-seconds 1)))
               (assert-true (config-ok? next)
                 #:name "a file that finishes is not refused by a leftover alarm")
               (assert-equal #:expect 'dark
                 #:got (config-value next 'theme)
                 #:name "and its settings are kept")))))))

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

    (test "config-overlay applies rows, replacing or filling in, and refuses the rest"
      (let ((base (load-config-file #f)))
        (let ((replaced (config-overlay base '((theme . dark) (key-scheme . vi)))))
          (assert-equal #:expect 'dark
            #:got (config-value replaced 'theme)
            #:name "an overlay row replaces the setting")
          (assert-equal #:expect 'vi
            #:got (config-value replaced 'key-scheme)
            #:name "and a second row in the same overlay is applied too")
          (assert-equal #:expect 'system
            #:got (config-value base 'theme)
            #:name "while the configuration the overlay was made from is untouched")
          (let ((under (config-overlay replaced
                                       '((theme . light) (interface . emacs))
                                       #:replace? #f)))
            (assert-equal #:expect 'dark
              #:got (config-value under 'theme)
              #:name "with replace? #f a setting CONFIG names keeps its value")
            (assert-equal #:expect 'emacs
              #:got (config-value under 'interface)
              #:name "and a setting CONFIG did not name is filled in")))
        (assert-equal #:expect 'cua
          #:got (config-value (config-overlay base '((key-scheme . "cua"))) 'key-scheme)
          #:name "a closed-set value written as its string is normalised")
        (assert-equal #:expect 33
          #:got (config-value (config-overlay base '((strip-width . 33))) 'strip-width)
          #:name "a number row is taken as written")
        (assert-matches #:pattern (make-regexp "not a setting of the configuration inventory")
          #:got (refusal-message
                 (lambda () (config-overlay base '((no-such-setting . 1)))))
          #:name "an unknown setting is refused by name")
        (assert-matches #:pattern (make-regexp "not a value key-scheme takes")
          #:got (refusal-message
                 (lambda () (config-overlay base '((key-scheme . vim)))))
          #:name "a value the setting's row refuses is refused by name")
        (assert-matches #:pattern (make-regexp "above the maximum 60")
          #:got (refusal-message
                 (lambda () (config-overlay base '((strip-width . 99)))))
          #:name "a value outside its bounds names the bound")
        (assert-matches #:pattern (make-regexp "a \\(name \\. value\\) pair")
          #:got (refusal-message
                 (lambda () (config-overlay base '(key-scheme))))
          #:name "a row that is not a pair is refused where it is written"))
      (call-with-config-directory
       (lambda (directory)
         (let ((path (in-vicinity directory "config.scm")))
           (write-text path
                       (string-append "(anansi! 'theme 'dark)\n"
                                      "(anansi! 'no-such-thing 1)\n"))
           (let* ((config (load-config-file path))
                  (overlaid (config-overlay config '((key-scheme . vi)))))
             (assert-equal #:expect (finding-kinds config)
               #:got (finding-kinds overlaid)
               #:name "an overlay keeps the findings the file produced")
             (assert-equal #:expect (config-files config)
               #:got (config-files overlaid)
               #:name "and the file the settings were read from")
             (assert-equal #:expect (config-fatal? config)
               #:got (config-fatal? overlaid)
               #:name "and the fatal flag")
             (assert-equal #:expect 'vi
               #:got (config-value overlaid 'key-scheme)
               #:name "while the overlay row is the setting it names"))))))

    (test "the starter file is rendered from the table"
      (let ((text (config-default-text)))
        (assert-matches #:pattern (make-regexp "\\(anansi-config")
          #:got text
          #:name "the starter file groups its rows in one anansi-config")
        (for-each
         (lambda (spec)
           (assert-matches
             #:pattern
             (make-regexp
              (regexp-quote
               (string-append "  ("
                              (symbol->string (key-spec-name spec))
                              " ")))
             #:got text
             #:name (format #f "the starter file names ~a" (key-spec-name spec))))
         key-specs)
        (assert-matches #:pattern (make-regexp "anansi-include")
          #:got text
          #:name "the starter file teaches the include form")
        ;; A starter file is only a starter if the reader takes it: every row
        ;; resolves to the value the table already had, and nothing in it is a
        ;; refusal -- an empty list written `()' would be Scheme applying nothing.
        (call-with-config-directory
         (lambda (directory)
           (let ((path (in-vicinity directory "config.scm")))
             (write-text path text)
             (let ((config (load-config-file path)))
               (assert-true (config-ok? config)
                 #:name "the starter file loads with no finding")
               (assert-equal #:expect (config-resolved (load-config-file #f))
                 #:got (config-resolved config)
                 #:name "and it spells out exactly the table's defaults")))))))))

(define (spec)
  (veritas-run config-suite))
