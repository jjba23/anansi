;; anansi -- the policy bundle, spec for `(anansi policy)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M3-06's second half until the host's decoder is "the core compiles one
;; bundle".  The claims here are the ones a person can check by reading a dump:
;; the seven sections are the spec's and in its order, a section that is not
;; wire-ready is refused by name, a diff names exactly what changed, and the
;; session's bundle says the same keys it publishes and the same chrome its
;; faces render to.
;;
;; The bundle is asserted as values and as the report's text, because those are
;; the two things a reader has: `scripts/policy-bundle.scm' prints the JSON and
;; `M-x describe-policy' prints the rows, and both read the same value this spec
;; pins down.

(define-module (veritas unit policy)
  #:use-module (veritas veritas)
  #:use-module (anansi policy)
  #:use-module (anansi buffer)
  #:use-module (anansi download)
  #:use-module (anansi session)
  #:use-module (anansi mode)
  #:use-module (anansi prompt)
  #:use-module (anansi config)
  #:use-module (ice-9 rdelim)
  #:use-module (json)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  ;; `dynamic-wind*', for the script fixture's temp-file bracket.
  #:use-module (fibers scheduler)
  #:export (spec))

;; The refusal a thunk raises, as its message sentence, or `#f` when it raises
;; nothing.  A bundle mistake is a `policy-error', so the test can say which
;; layer refused without matching the whole error object.
(define (refusal-message thunk)
  (catch 'policy-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; A minimal keymap snapshot, the value `keymap-snapshot' would return for a
;; normal-mode map with one binding, one prefix and one passthrough chord.
(define* (snapshot #:key (mode "normal"))
  (list (cons "mode" mode)
        (cons "bindings" (list (cons "q" "quit")))
        (cons "prefixes" (vector "C-x"))
        (cons "passthrough" (vector "C-z"))
        (cons "leader" "ESC")
        (cons "which-key"
              '(("enabled" . #t)
                ("delay-ms" . 600)
                ("max-chars" . 72)
                ("max-rows" . 12)
                ("max-lines" . 14)))))

(define* (chrome-section #:key (theme "system"))
  (list (cons "theme" theme)
        (cons "light" ".anansi-url { color: #0b57d0; }\n")
        (cons "dark" ".anansi-url { color: #8ab4f8; }\n")))

;; A bundle from the fixtures above, with every optional section filled by its
;; default so a test names only the section it is about.
(define* (bundle #:key (keys (snapshot)) (events '#()) (prompt #f)
                 (intercept '#()) (chrome (chrome-section)) (content '#())
                 (capabilities '#())
                 (downloads (list (cons "unsafe-extensions" (vector "exe")))))
  (make-policy #:keys keys #:events events #:prompt prompt
               #:intercept intercept #:chrome chrome #:content content
               #:capabilities capabilities #:downloads downloads))

(define (quiet-session)
  (make-session #:request (lambda (method parameters)
                            (error "the quiet session was asked to talk: ~a" method))
                #:close (lambda () #t)))

;; A session whose host can place a view and receive events: the reports that
;; open a buffer of their own need a host to tell, and this is the smallest one
;; that answers `view.create' with a view handle.
(define (page-session)
  (make-session #:request (lambda (method parameters)
                            (if (equal? "view.create" method)
                              (list (cons "view" "v1"))
                              '()))
                #:close (lambda () #t)
                #:send (lambda (message) #t)))

;; The directory the script fixture writes in: the environment's temporary
;; directory when it names one, and `/tmp' otherwise.
(define (temporary-directory)
  (let ((from-environment (getenv "TMPDIR")))
    (if (and from-environment (> (string-length from-environment) 0))
      from-environment
      "/tmp")))

(define policy-suite
  (suite "policy"

    (test "the bundle is versioned and lists the eight sections in the spec's order"
      (let ((policy (bundle)))
        (assert-equal #:expect 3
          #:got (policy-version)
          #:name "the bundle's version is 3")
        (assert-equal #:expect '(keys events prompt intercept chrome content
                                      capabilities downloads)
          #:got (policy-sections)
          #:name "the sections are compiled policy's table, in its order")
        (assert-equal
          #:expect '("version" "keys" "events" "prompt" "intercept" "chrome"
                     "content" "capabilities" "downloads")
          #:got (map car (policy->alist policy))
          #:name "a dump writes the version first, then the sections in order")))

    (test "a section that is not wire-ready is refused by name"
      (assert-matches #:pattern (make-regexp "keys are a keymap snapshot")
        #:got (refusal-message
               (lambda () (make-policy #:keys '() #:chrome (chrome-section))))
        #:name "keys that are not a snapshot are refused")
      (assert-matches #:pattern (make-regexp "events are a vector of names")
        #:got (refusal-message
               (lambda () (make-policy #:keys (snapshot)
                                       #:events '("command")
                                       #:chrome (chrome-section))))
        #:name "a list of events is refused: the wire carries an array")
      (assert-matches #:pattern (make-regexp "prompt is a descriptor or #f")
        #:got (refusal-message
               (lambda () (make-policy #:keys (snapshot)
                                       #:prompt '()
                                       #:chrome (chrome-section))))
        #:name "a prompt that is neither a descriptor nor #f is refused")
      (assert-matches #:pattern (make-regexp "chrome is a theme and two stylesheets")
        #:got (refusal-message
               (lambda () (make-policy #:keys (snapshot)
                                       #:chrome (chrome-section #:theme "fog"))))
        #:name "a theme outside light, dark and system is refused")
      (assert-matches #:pattern (make-regexp "capabilities are a vector of names")
        #:got (refusal-message
               (lambda () (make-policy #:keys (snapshot)
                                       #:chrome (chrome-section)
                                       #:capabilities (vector 'network))))
        #:name "a capability that is a symbol is refused: the bundle is data")
      (assert-matches #:pattern (make-regexp "downloads are the unsafe extension list")
        #:got (refusal-message
               (lambda () (make-policy #:keys (snapshot)
                                       #:chrome (chrome-section)
                                       #:downloads '((unsafe-extensions . ("exe"))))))
        #:name
        (string-append "a downloads section that is a list rather than the"
                       " wire's vector is refused")))

    (test "a diff names exactly the sections that differ, in the spec's order"
      (let ((base (bundle)))
        (assert-equal #:expect '()
          #:got (policy-diff base (bundle))
          #:name "two bundles from the same facts are equal")
        (assert-false (policy-changed? base (bundle))
          #:name "and a changed? test says no")
        (assert-equal #:expect '(chrome)
          #:got (policy-diff base (bundle #:chrome (chrome-section #:theme "dark")))
          #:name "a new theme is the chrome section")
        (assert-equal #:expect '(capabilities)
          #:got (policy-diff base (bundle #:capabilities (vector "network")))
          #:name "a new declaration is the capabilities section")
        (assert-equal #:expect '(chrome capabilities)
          #:got (policy-diff
                 base
                 (bundle #:chrome (chrome-section #:theme "dark")
                         #:capabilities (vector "network")))
          #:name "and two changes are named in the order a dump prints them")
        (assert-true (policy-changed? base
                                      (bundle #:keys (snapshot #:mode "insert")))
          #:name "a changed keymap is a change")))

    (test "the session compiles the keys and chrome it publishes"
      (let* ((session (quiet-session))
             (policy (session-policy session)))
        (assert-equal #:expect (session-keymap-snapshot session)
          #:got (policy-keys policy)
          #:name "the keys are the snapshot `keymap.changed' carries")
        (assert-equal #:expect "system"
          #:got (assoc-ref (policy-chrome policy) "theme")
          #:name "the chrome carries the theme the config row chose")
        (assert-matches #:pattern (make-regexp "anansi-url")
          #:got (assoc-ref (policy-chrome policy) "light")
          #:name "and the stylesheet the faces render to")
        (assert-equal #:expect 10
          #:got (vector-length (policy-events policy))
          #:name "with no mode declaring one, the protocol's ten events are forwarded")
        (assert-equal #:expect #f
          #:got (policy-prompt policy)
          #:name "a session with no prompt open carries #f")
        (assert-equal #:expect 0
          #:got (vector-length (policy-capabilities policy))
          #:name "and no mode has declared a capability")
        (assert-equal #:expect '()
          #:got (policy-diff policy (session-policy session))
          #:name "so a second compile of the same session is the same bundle")))

    (test "the downloads section is the core's own extension list (ADR-095)"
      (let* ((session (quiet-session))
             (section (policy-downloads (session-policy session))))
        (assert-equal #:expect (list->vector (download-unsafe-extensions))
          #:got (assoc-ref section "unsafe-extensions")
          #:name
          (string-append "the host is handed the list `(anansi download)' refuses"
                         " to open, so it keeps no copy of its own"))
        (assert-true (and (member "exe" (vector->list
                                         (assoc-ref section "unsafe-extensions")))
                       #t)
          #:name "which names the executable formats")
        (assert-equal #:expect '(downloads)
          #:got (policy-diff (session-policy session)
                             (bundle #:keys (session-keymap-snapshot session)
                                     #:events (policy-forwarded-events '())
                                     #:chrome (policy-chrome (session-policy session))
                                     #:downloads (list (cons "unsafe-extensions"
                                                             (vector "exe")))))
          #:name "and it is the section a different list changes")))

    (test "a mode's declarations are checked against the forwarding set"
      (let* ((session (quiet-session))
             (registry (session-modes session)))
        (define-mode registry 'watcher
                     "Watch an event the protocol already forwards."
                     #:events '(view.load-changed)
                     #:capabilities '(clipboard network))
        (enable-mode session 'watcher #:grant #t)
        (let ((policy (session-policy session)))
          (assert-equal #:expect 10
            #:got (vector-length (policy-events policy))
            #:name "a declaration that names a forwarded event changes no byte")
          (assert-equal #:expect '("clipboard" "network")
            #:got (vector->list (policy-capabilities policy))
            #:name "and its capabilities are sorted and named"))
        (define-mode registry 'bad-watcher
                     "Declares an event the host does not forward."
                     #:events '(view.focus))
        (enable-mode session 'bad-watcher #:grant #t)
        (assert-matches #:pattern (make-regexp "not an event the host forwards")
          #:got (refusal-message (lambda () (session-policy session)))
          #:name "a name the host cannot route is refused, not promised")))

    ;; `scripts/policy-bundle.scm' refuses a named file with any finding, because
    ;; a bundle of defaults would be a wrong answer a script cannot tell from a
    ;; right one.  The script exits 1 on such a file (checked by hand for a typo
    ;; and for a missing path); the rule it reads is the one tested here.
    (test "a file the bundle program refuses has a finding"
      (let ((good (format #f "~a/anansi-policy-good-~a.scm"
                          (temporary-directory) (getpid)))
            (bad (format #f "~a/anansi-policy-bad-~a.scm"
                         (temporary-directory) (getpid))))
        (call-with-output-file good
                               (lambda (port) (display "(anansi! 'theme 'dark)\n" port)))
        (call-with-output-file bad
                               (lambda (port) (display "(anansi! 'no-such-row 1)\n" port)))
        (dynamic-wind*
         (lambda () #t)
         (lambda ()
           (assert-equal #:expect ""
             #:got (config-diagnostics-text (load-config-file good))
             #:name "a good file has no finding, so the program prints its bundle")
           (assert-true
             (and (string-contains
                   (config-diagnostics-text (load-config-file bad))
                   "no-such-row")
               #t)
             #:name "a typo'd row is a finding the program prints and exits 1 on"))
         (lambda ()
           (when (file-exists? good) (delete-file good))
           (when (file-exists? bad) (delete-file bad))))))

    (test "the open prompt is the bundle's prompt section"
      (let* ((session (quiet-session))
             (prompt (call-interactively session 'describe-key))
             (descriptor (policy-prompt (session-policy session))))
        (assert-true (prompt? prompt)
          #:name "describe-key opened a prompt to describe")
        (assert-equal #:expect (prompt-title prompt)
          #:got (assoc-ref descriptor "title")
          #:name "the section's title is the prompt's question")
        (assert-equal #:expect (prompt-input prompt)
          #:got (assoc-ref descriptor "input")
          #:name "its input is what the person typed")
        (assert-equal #:expect (prompt-selected-index prompt)
          #:got (assoc-ref descriptor "selected")
          #:name "and its selected row is the index the prompt holds")))

    (test "describe-policy shows one row per section in the *Policy* buffer"
      (let* ((session (page-session))
             (rows (session-dispatch session 'describe-policy '())))
        (assert-length #:expect 9
          #:got rows
          #:name "the version and one row per section")
        (assert-equal #:expect "Policy version 3"
          #:got (car rows)
          #:name "the first row names the version")
        (assert-matches #:pattern (make-regexp "^keys: normal; bindings ")
          #:got (list-ref rows 1)
          #:name "the keys row has the mode and the counts")
        (assert-matches #:pattern (make-regexp "^events: 10 forwarded -- command")
          #:got (list-ref rows 2)
          #:name "the events row lists the protocol's set")
        (assert-equal #:expect "prompt: none"
          #:got (list-ref rows 3)
          #:name "an open prompt is named, and none says so")
        (assert-equal #:expect "intercept: no rules"
          #:got (list-ref rows 4)
          #:name "the core compiles no intercept rules yet, and says so")
        (assert-equal #:expect "content: no scripts"
          #:got (list-ref rows 6)
          #:name "nor content scripts")
        (assert-equal #:expect "capabilities: none"
          #:got (list-ref rows 7)
          #:name "and no mode has declared one")
        (assert-equal #:expect "downloads: 16 extensions never opened"
          #:got (list-ref rows 8)
          #:name "and the download rule is the core's list, counted")
        (let ((buffer (find (lambda (candidate)
                              (equal? (buffer-url candidate) "anansi:policy"))
                            (session-buffers session))))
          (assert-true (and buffer #t)
            #:name "the report opens in a buffer of its own, not the echo area")
          (when buffer
            (assert-equal #:expect "*Policy*"
              #:got (buffer-title buffer)
              #:name "named *Policy* on the mode line")
            (assert-equal #:expect 'transcript
              #:got (buffer-page buffer)
              #:name "with the core's rows page as its document")))
        (assert-equal #:expect '()
          #:got (session-echo session)
          #:name "and the echo area stays clear for messages")))

    (test "the default session's bundle is the golden fixture, byte for byte"
      (let ((session (make-session #:request (lambda (method parameters) '())
                                   #:close (lambda () #t))))
        (assert-equal #:expect (fixture-text)
          #:got (scm->json-string (policy->alist (session-policy session)))
          #:name
          (string-append
           %fixture
           " is what a session on the table's defaults compiles to; regenerate it"
           " with `guile scripts/policy-bundle.scm`"))))))

;; ====== The golden bundle (M3-06) ======

;; The file the host's decoder reads, relative to the repository root: the suite
;; runs with the checkout as its working directory, as the version-drift gate in
;; `api.scm` relies on.  It is written by `guile scripts/policy-bundle.scm' and
;; compared byte for byte, so the core cannot print a shape the host refuses
;; without a red test on one side or the other.
(define %fixture
  "protocol/fixtures/policy.json")

;; The fixture's text, without its trailing newline: the script prints one and the
;; comparison drops it.
(define (fixture-text)
  (call-with-input-file %fixture
                        (lambda (port)
                          (let ((line (read-line port)))
                            (if (eof-object? line) "" line)))))

(define (spec)
  (veritas-run policy-suite))
