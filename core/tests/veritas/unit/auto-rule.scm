;; anansi -- auto-rules, the modes a site turns on (ADR-109)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Two halves, one file, because a rule is only interesting through what it does
;; to a page.  The first half reads, refuses and matches rows with no session, no
;; host and no registry: `(anansi auto-rule)' is a value module and this is where
;; its sentences are asserted.  The second half starts a session with the shipped
;; modes and no display, the way the modes spec does, and asserts that a
;; committed page gets the modes its rules name, that a page which matches no
;; rule loses them again, and that a mode a person enabled by hand is never taken
;; away.
;;
;; Nothing here reads a network, starts a process or needs a display.

(define-module (veritas unit auto-rule)
  #:use-module (veritas veritas)
  #:use-module (anansi api)
  #:use-module (anansi auto-rule)
  #:use-module (anansi buffer)
  #:use-module (anansi config)
  #:use-module (anansi modes)
  #:use-module ((anansi session)
                #:select (session-messages
                          session-config-file
                          session-reload-config!
                          session-echo))
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  ;; `dynamic-wind*': Veritas runs a suite's tests as fibers, and a plain
  ;; `dynamic-wind' would remove the configuration directory while its fibre is
  ;; suspended.  See the note on the same helper in the config spec.
  #:use-module (fibers scheduler)
  #:export (spec))

;; ====== A temporary configuration directory ======

(define %config-files 0)

(define (temporary-directory)
  "The environment's temporary directory when it names one, else /tmp."
  (let ((from-environment (getenv "TMPDIR")))
    (if (and from-environment (> (string-length from-environment) 0))
      from-environment
      "/tmp")))

(define (remove-tree path)
  "Remove PATH and everything under it."
  (if (file-is-directory? path)
    (let ((names (scandir path)))
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (remove-tree (in-vicinity path name))))
                names)
      (rmdir path))
    (delete-file path)))

(define (write-text path text)
  "Write TEXT to PATH as UTF-8 text."
  (call-with-output-file path
                         (lambda (port)
                           (set-port-encoding! port "UTF-8")
                           (display text port))))

;; Run THUNK with a real configuration file holding TEXT, and remove it after.
(define (call-with-config-file text thunk)
  (set! %config-files (+ %config-files 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (root (format #f "~a/anansi-auto-rule-~a-~a-~a"
                       (temporary-directory)
                       (getpid)
                       nanoseconds
                       %config-files))
         (path (in-vicinity root "config.scm")))
    (mkdir root)
    (write-text path text)
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk path))
     (lambda () (remove-tree root)))))

;; Whether TEXT mentions FRAGMENT, as #t or #f: `string-contains' answers the
;; index it found it at, and an assertion asks a question.
(define (mentions text fragment)
  (and (string-contains text fragment) #t))

;; The sentence an `auto-rule-error' refusal carries, for a test that asserts
;; what a bad row is told.
(define (auto-rule-refusal thunk)
  (catch 'auto-rule-error
         (lambda () (thunk) "no refusal")
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; ====== A session with the shipped modes and no host ======

;; The host side: it mints a view per `view.create' and answers nothing else,
;; because no rule here asks the host for anything but a view.
(define* (rule-session #:key (config #f) (config-file #f))
  (let ((views 0))
    (make-session
     #:request (lambda (method parameters)
                 (if (equal? "view.create" method)
                   (begin
                     (set! views (+ views 1))
                     (list (cons "view" (format #f "v~a" views))))
                   '()))
     #:close (lambda () #t)
     #:send (lambda (message) #t)
     #:config config
     #:config-file config-file
     #:install-modes install-shipped-modes!)))

;; A session whose configuration's `auto-rules' row carries ROWS.
(define (call-with-session-rules rows thunk)
  (let ((text (string-append "(anansi! 'auto-rules '("
                             (string-join (map (lambda (row)
                                                 (format #f "~s" row))
                                               rows)
                                          " ")
                             "))\n")))
    (call-with-config-file
     text
     (lambda (path)
       (let ((config (load-config-file path)))
         (thunk (rule-session #:config config #:config-file path)))))))

;; Put the focused buffer on URL, as a committed load would, and let the rules
;; act on it.  The load itself is the core's; this is the state a finished load
;; leaves and the call `apply-event!' makes.
(define (commit-page! session url)
  (let ((buffer (session-buffer session)))
    (set-buffer-url! buffer url)
    (apply-auto-rules! session buffer)))

(define (focused-modes session)
  "The mode names the focused buffer has, in enable order."
  (buffer-modes (session-buffer session)))

;; Whether the focused buffer has the mode NAME on, as #t or #f: `memq' answers
;; the tail of the list, and an assertion asks a question.
(define (focused-has-mode? session name)
  (and (memq name (focused-modes session)) #t))

;; The echo area as one string, for a test that asserts what a command said.
(define (echo-text session)
  (string-join (session-echo session) "\n"))

;; Type TEXT into SESSION's open prompt and let the rows answer it.
(define (type-rule! session text)
  (prompt-set-input! (session-prompt-buffer session) text))

;; Press Return in SESSION's open prompt.
(define (press-ret! session)
  (session-prompt-input! session "key" "RET"))

(define (prompt-row-ids session)
  (map prompt-row-id (prompt-rows (session-prompt-buffer session))))

;; ====== The rules themselves ======

(define auto-rule-suite
  (suite "auto-rules: a rule is a pattern and the modes it enables"
    #:concurrent? #f
    (test "a row reads into a rule and back as the row it came from"
      (let ((rule (auto-rule-from-row "example.com reader dark")))
        (assert-equal #:expect "example.com"
          #:got (auto-rule-pattern rule)
          #:name "the pattern is the first token")
        (assert-equal #:expect '(reader dark)
          #:got (auto-rule-modes rule)
          #:name "the modes are the rest, as symbols")
        (assert-equal #:expect "example.com reader dark"
          #:got (auto-rule-row rule)
          #:name "and the rule prints as the row it came from"))
      (assert-equal #:expect "example.com reader"
        #:got (auto-rule-row (auto-rule-from-row "  example.com   reader  "))
        #:name "spaces around a row are not part of it"))

    (test "a host pattern covers its host and its subdomains, and nothing else"
      (let ((rule (auto-rule-from-row "example.com reader")))
        (assert-true (auto-rule-matches? rule "https://example.com/article")
                     #:name "the host itself matches")
        (assert-true (auto-rule-matches? rule "https://docs.example.com/x")
                     #:name "a subdomain matches")
        (assert-false (auto-rule-matches? rule "https://notexample.com/x")
                      #:name "a host that merely ends in the same letters does not")
        (assert-false (auto-rule-matches? rule "https://example.com.evil.test/")
                      #:name "a host the pattern is a prefix of does not")
        (assert-true (auto-rule-matches? rule "https://Example.COM/article")
                     #:name "the host is compared without regard to case")))

    (test "a URL prefix covers what is under it and nothing beside it"
      (let ((rule (auto-rule-from-row "https://example.com/docs dark")))
        (assert-true (auto-rule-matches? rule "https://example.com/docs/a/b")
                     #:name "a page under the prefix matches")
        (assert-false (auto-rule-matches? rule "https://example.com/other")
                      #:name "a page beside the prefix does not")
        (assert-false (auto-rule-matches? rule "http://example.com/docs")
                      #:name "the scheme is part of the prefix")))

    (test "a page with no host matches no host pattern"
      (let ((rule (auto-rule-from-row "example.com reader")))
        (assert-false (auto-rule-matches? rule "anansi:start")
                      #:name "an internal page matches nothing")
        (assert-false (auto-rule-matches? rule "about:blank")
                      #:name "a blank document matches nothing")
        (assert-false (auto-rule-matches? rule #f)
                      #:name "and no URL at all matches nothing")))

    (test "two rules for one page name their modes once, in rule order"
      (assert-equal #:expect '(reader dark zoom)
        #:got (auto-rule-mode-names
               (list (auto-rule-from-row "example.com reader dark")
                     (auto-rule-from-row "https://example.com/docs dark zoom"))
               "https://example.com/docs/1")
        #:name "the modes merge in the order the rules and their modes are written")
      (assert-equal #:expect '()
        #:got (auto-rule-mode-names
               (list (auto-rule-from-row "example.com reader"))
               "https://elsewhere.test/")
        #:name "a page no rule matches asks for no mode"))

    (test "a row that is not a rule is refused, and the sentence says why"
      (assert-equal
        #:expect "an auto-rule row is a host or URL prefix and the modes it enables, such as \"example.com reader\""
        #:got (auto-rule-refusal (lambda () (auto-rule-from-row "   ")))
        #:name "an empty row is refused with the shape of a good one")
      (assert-true
       (mentions (auto-rule-refusal
                  (lambda () (auto-rule-from-row "example.com")))
                 "names no mode")
       #:name "a row with no mode is refused for the mode it lacks")
      (assert-true
       (mentions (auto-rule-refusal
                  (lambda () (auto-rule-from-row "example.com/docs reader")))
                 "neither a host nor a URL prefix")
       #:name "a path with no scheme is refused for the prefix it is not")
      (assert-true
       (mentions (auto-rule-refusal
                  (lambda () (auto-rule-from-row "example.com reader,y")))
                 "not a mode name")
       #:name "a token that cannot be a mode name is refused")
      (assert-true
       (mentions (auto-rule-refusal
                  (lambda () (make-auto-rule #:pattern "example.com"
                                             #:modes '())))
                 "names the modes it enables")
       #:name "a rule with no modes at all is refused by the constructor too"))

    (test "a configuration row keeps the rules that read and names the ones that do not"
      (call-with-values
       (lambda ()
         (auto-rules-from-rows (list "example.com reader"
                                     "nonsense"
                                     "https://example.com/docs dark")))
       (lambda (rules findings)
         (assert-equal #:expect '("example.com reader" "https://example.com/docs dark")
           #:got (map auto-rule-row rules)
           #:name "the rules that read are answered, in row order")
         (assert-equal #:expect 1
           #:got (length findings)
           #:name "one bad row is one finding")
         (assert-true (mentions (car findings) "nonsense")
                      #:name "and the finding quotes the row"))))))

;; ====== What a rule does to a page ======

(define auto-rule-session-suite
  (suite "auto-rules in a session: a page gets the modes its rules name"
    #:concurrent? #f
    (test "the configuration's row is read at start-up"
      (call-with-session-rules
       (list "example.com reader" "https://example.com/docs dark")
       (lambda (session)
         (assert-equal
           #:expect '("example.com reader" "https://example.com/docs dark")
           #:got (map auto-rule-row (session-auto-rules session))
           #:name "both rows are in force, in the order the file wrote them")
         (assert-equal #:expect '(reader)
           #:got (auto-rule-modes (car (session-auto-rules session)))
           #:name "and each rule carries the modes it names"))))

    (test "a committed page gets the modes the matching rules name"
      (call-with-session-rules
       (list "example.com reader")
       (lambda (session)
         (commit-page! session "https://example.com/article")
         (assert-true (focused-has-mode? session 'reader)
                      #:name "the rule's mode is enabled on the buffer")
         (assert-equal #:expect '()
           #:got (apply-auto-rules! session (session-buffer session))
           #:name "applying it again changes nothing and says nothing"))))

    (test "a page that matches no rule turns the rule's modes off again"
      (call-with-session-rules
       (list "example.com reader")
       (lambda (session)
         (commit-page! session "https://example.com/article")
         (commit-page! session "https://elsewhere.test/page")
         (assert-false (focused-has-mode? session 'reader)
                       #:name "the mode a rule turned on goes when its page is left"))))

    (test "a mode the person enabled by hand is never turned off by a rule"
      (call-with-session-rules
       (list "example.com reader")
       (lambda (session)
         ;; `zoom' is the person's own: no rule names it, and a page that matches
         ;; no rule must leave it alone.
         (enable-mode session 'zoom #:grant #t)
         (commit-page! session "https://example.com/article")
         (assert-true (focused-has-mode? session 'reader)
                      #:name "the rule's mode is on beside it")
         (commit-page! session "https://elsewhere.test/page")
         (assert-true (focused-has-mode? session 'zoom)
                      #:name "the hand-enabled mode is still on")
         (assert-false (focused-has-mode? session 'reader)
                       #:name "and the rule's mode went with its page"))))

    (test "a mode the person already had on is not claimed by a rule"
      (call-with-session-rules
       (list "example.com reader")
       (lambda (session)
         (enable-mode session 'reader #:grant #t)
         (commit-page! session "https://example.com/article")
         (commit-page! session "https://elsewhere.test/page")
         (assert-true (focused-has-mode? session 'reader)
                      #:name "the mode the person turned on stays on"))))

    (test "a bad row is a finding and stops neither the other rows nor the start-up"
      (call-with-session-rules
       (list "example.com reader" "nonsense" "example.test zoom")
       (lambda (session)
         (assert-equal #:expect '("example.com reader" "example.test zoom")
           #:got (map auto-rule-row (session-auto-rules session))
           #:name "the rules that read are in force")
         (assert-true (and (find (lambda (row) (mentions row "nonsense"))
                                 (session-messages session)) #t)
                      #:name "and the row that did not is a message a person can read"))))

    (test "a rule naming a mode this core lacks is named, and enables nothing"
      (call-with-session-rules
       (list "example.com no-such-mode")
       (lambda (session)
         (assert-true (and (find (lambda (row) (mentions row "no-such-mode"))
                                 (session-messages session)) #t)
                      #:name "the missing mode is a message")
         (commit-page! session "https://example.com/article")
         (assert-equal #:expect '()
           #:got (focused-modes session)
           #:name "and a rule that names no mode this core has enables nothing"))))

    (test "a rule is the person's instruction, so a mode's capabilities are granted"
      (call-with-session-rules
       (list "example.com dark")
       (lambda (session)
         ;; `dark' declares the `network' capability, so a mode enabled by a rule
         ;; is granted it rather than opening a question the person already
         ;; answered by writing the row.
         (commit-page! session "https://example.com/x")
         (assert-true (focused-has-mode? session 'dark)
                      #:name "the mode is on the buffer")
         (assert-false (session-prompt-buffer session)
                       #:name "and no prompt was opened for its capability"))))))

;; ====== The commands ======

(define auto-rule-command-suite
  (suite "the auto-rule commands: add, delete and list"
    #:concurrent? #f
    (test "auto-rule-add reads a rule in its prompt and enables it on this page"
      (call-with-session-rules
       '()
       (lambda (session)
         (set-buffer-url! (session-buffer session) "https://example.com/article")
         (auto-rule-add session)
         (assert-equal #:expect '("auto-rule-empty")
           #:got (prompt-row-ids session)
           #:name "an empty query offers the instruction row")
         (assert-true
          (mentions
           (prompt-row-title (car (prompt-rows (session-prompt-buffer session))))
           "Type a rule")
          #:name "which says what to type")
         (type-rule! session "example.com reader")
         (assert-equal #:expect '("auto-rule")
           #:got (prompt-row-ids session)
           #:name "a good row is one row, ready to add")
         (press-ret! session)
         (assert-equal #:expect '("example.com reader")
           #:got (map auto-rule-row (session-auto-rules session))
           #:name "Return adds the rule to this session")
         (assert-true (focused-has-mode? session 'reader)
                      #:name "and the page in focus gets its mode at once")
         (assert-true (mentions (echo-text session) "auto-rule added")
                      #:name "the echo says what was added"))))

    (test "auto-rule-add refuses a mode this core does not have, by name"
      (call-with-session-rules
       '()
       (lambda (session)
         (auto-rule-add session)
         (type-rule! session "example.com reader no-such-mode")
         (press-ret! session)
         (assert-true (mentions (echo-text session) "no-such-mode")
                      #:name "the refusal names the mode")
         (assert-equal #:expect '()
           #:got (session-auto-rules session)
           #:name "and nothing is added"))))

    (test "a row that is not a rule says so before it is added"
      (call-with-session-rules
       '()
       (lambda (session)
         (auto-rule-add session)
         (type-rule! session "example.com/docs")
         (assert-equal #:expect '("auto-rule-invalid")
           #:got (prompt-row-ids session)
           #:name "the row is the refusal, not a rule")
         (assert-true
          (mentions
           (prompt-row-preview (car (prompt-rows (session-prompt-buffer session))))
           "neither a host nor a URL prefix")
          #:name "and its preview carries the sentence"))))

    (test "a rule the configuration row gave is neither added nor deleted by a command"
      (call-with-session-rules
       (list "example.com reader")
       (lambda (session)
         (auto-rule-add session)
         (type-rule! session "example.com dark")
         (press-ret! session)
         (assert-true (mentions (echo-text session) "already rules example.com")
                      #:name "the row's pattern is refused, naming the row")
         (auto-rule-delete session)
         (assert-equal #:expect '("auto-rule-config-example.com reader")
           #:got (prompt-row-ids session)
           #:name "the delete prompt lists the rule the file gave")
         (press-ret! session)
         (assert-true (mentions (echo-text session) "config.scm")
                      #:name "and deleting it is refused with the file named")
         (assert-equal #:expect '("example.com reader")
           #:got (map auto-rule-row (session-auto-rules session))
           #:name "the rule is still in force"))))

    (test "adding a mode to a pattern this session already rules updates the rule"
      (call-with-session-rules
       '()
       (lambda (session)
         (set-buffer-url! (session-buffer session) "https://example.com/article")
         (auto-rule-add session)
         (type-rule! session "example.com reader")
         (press-ret! session)
         (auto-rule-add session)
         (type-rule! session "example.com reader dark")
         (press-ret! session)
         (assert-equal #:expect '("example.com reader dark")
           #:got (map auto-rule-row (session-auto-rules session))
           #:name "one rule holds both modes")
         (assert-true (focused-has-mode? session 'dark)
                      #:name "and the new mode is on the page"))))

    (test "auto-rule-delete removes a rule this session added and turns its mode off"
      (call-with-session-rules
       '()
       (lambda (session)
         (set-buffer-url! (session-buffer session) "https://example.com/article")
         (auto-rule-add session)
         (type-rule! session "example.com reader")
         (press-ret! session)
         (assert-true (focused-has-mode? session 'reader)
                      #:name "the rule's mode is on the page")
         (auto-rule-delete session)
         (assert-equal #:expect '("auto-rule-session-example.com reader")
           #:got (prompt-row-ids session)
           #:name "the prompt lists the rule this session holds")
         (press-ret! session)
         (assert-equal #:expect '()
           #:got (session-auto-rules session)
           #:name "the rule is gone")
         (assert-false (focused-has-mode? session 'reader)
                       #:name "and the mode it turned on went with it"))))

    (test "auto-rule-delete with no rules says so and opens no prompt"
      (call-with-session-rules
       '()
       (lambda (session)
         (auto-rule-delete session)
         (assert-false (session-prompt-buffer session)
                       #:name "no prompt is opened")
         (assert-true (mentions (echo-text session) "no auto-rule is in force")
                      #:name "and the echo says there is nothing to delete"))))

    (test "list-auto-rules reports every rule and whether it matches the page"
      (call-with-session-rules
       (list "example.com reader" "https://other.test/docs dark")
       (lambda (session)
         (set-buffer-url! (session-buffer session) "https://docs.example.com/a")
         (let ((rows (list-auto-rules session)))
           (assert-true (and (find (lambda (row) (mentions row "example.com"))
                                   rows)
                          #t)
                        #:name "the rule is listed")
           (assert-true (and (find (lambda (row)
                                     (and (mentions row "example.com")
                                       (mentions row "matches this page")))
                                   rows)
                             #t)
                        #:name "a rule that matches this page says so")
           (assert-true (and (find (lambda (row)
                                     (and (mentions row "https://other.test/docs")
                                       (mentions row "does not match this page")))
                                   rows)
                             #t)
                        #:name "a rule that does not match this page says so"))
         (assert-equal #:expect "anansi:auto-rules"
           #:got (buffer-url (session-buffer session))
           #:name "the report opens in a buffer of its own"))))

    (test "a reload applies the row to the pages already showing"
      (call-with-session-rules
       (list "example.com reader")
       (lambda (session)
         (commit-page! session "https://example.com/article")
         (assert-true (focused-has-mode? session 'reader)
                      #:name "the row's page has its mode")
         ;; The same session, a different file: the row drops the rule.
         (write-text (session-config-file session) "(anansi! 'auto-rules '())\n")
         (session-reload-config! session)
         (assert-equal #:expect '()
           #:got (session-auto-rules session)
           #:name "the reloaded row holds no rule")
         (assert-false (focused-has-mode? session 'reader)
                       #:name "and the mode the dropped rule turned on is off"))))))

(define (spec)
  (veritas-run auto-rule-suite auto-rule-session-suite auto-rule-command-suite))
