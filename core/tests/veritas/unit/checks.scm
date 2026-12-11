;; anansi -- what a link check found, spec for `(anansi checks)' and the
;; wrapper's reading (README.org, Section 11, task M4-07)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M4-07's *done when* is a fixture site that yields exactly one failure of each
;; kind and no false failure for `mailto:'.  The site here is a probe: the
;; reading is the wrapper's, and what a server says is exactly what a probe
;; answers, so the statuses, the moved-to address and the `mailto:' rule are
;; proven without a network and without a port that a busy machine may have
;; taken.  `http-answer' is the real probe and is exercised by the job child; what
;; this suite is about is the meaning of the answer, which is the part that could
;; regress.
;;
;; The file is the second half: a reading that is written, killed half way and
;; read again must be the previous reading or refused -- never a shorter list that
;; looks like "no broken links".

(define-module (veritas unit checks)
  #:use-module (veritas veritas)
  #:use-module (anansi checks)
  #:use-module (anansi internal lenkesamler)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-60)
  #:export (spec))

;; The environment's temporary directory when it names one, else /tmp.
(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

;; A directory nothing else is using, removed with everything in it afterwards.
;; Cleanup is a `catch', not a `dynamic-wind': Veritas runs suite children as
;; fibers, and a fiber suspends by unwinding, which would run a wind's guard in
;; the middle of a test.
(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-checks-"
                             (symbol->string (gensym "checks-"))
                             "-"
                             (number->string (getpid)))))
    (mkdir path)
    (define (cleanup)
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (let ((entry (string-append path "/" name)))
                      (when (file-exists? entry) (delete-file entry)))))
                (scandir path)))
    (catch #t
           (lambda ()
             (let ((result (thunk path)))
               (cleanup)
               result))
           (lambda (key . arguments)
             (cleanup)
             (apply throw key arguments)))))

;; The fixture site, as a probe: one address per answer a server can give.
(define (fixture-site url)
  (cond
    [(string-contains url "gone.example") (list (cons 'code 404) (cons 'location #f)
                                                (cons 'type "text/html"))]
    [(string-contains url "moved.example") (list (cons 'code 301)
                                                 (cons 'location "https://new.example/")
                                                 (cons 'type #f))]
    [(string-contains url "bytes.example") (list (cons 'code 200) (cons 'location #f)
                                                 (cons 'type "application/octet-stream"))]
    [(string-contains url "down.example") (error "the host did not answer")]
    [else (list (cons 'code 200) (cons 'location #f)
                (cons 'type "text/html; charset=utf-8"))]))

(define (status-of checks url)
  (assoc-ref (find (lambda (check) (equal? (assoc-ref check 'url) url)) checks)
             'status))

(define checks-suite
  ;; Sequential: the child test sets the process environment, which a fiber's
  ;; interleaving must not share with another test.
  (suite "a link check reads a site's answers and writes them down"
    #:concurrent? #f
    (test "the fixture site yields one of each kind, and mailto is skipped"
      (let* ((bookmarks (list (list 'url "https://ok.example/")
                              (list 'url "https://gone.example/")
                              (list 'url "https://moved.example/")
                              (list 'url "https://bytes.example/")
                              (list 'url "https://down.example/")
                              (list 'url "mailto:someone@example.org")))
             (checks (check-links bookmarks #:probe fixture-site)))
        (assert-equal #:expect 'ok
          #:got (status-of checks "https://ok.example/")
          #:name "a page that answers is ok")
        (assert-equal #:expect 'gone
          #:got (status-of checks "https://gone.example/")
          #:name "a refusal is gone")
        (assert-equal #:expect 'gone
          #:got (status-of checks "https://down.example/")
          #:name "no answer at all is gone too")
        (assert-equal #:expect 'moved
          #:got (status-of checks "https://moved.example/")
          #:name "a redirect is moved")
        (assert-equal #:expect "https://new.example/"
          #:got (assoc-ref (find (lambda (check)
                                   (equal? (assoc-ref check 'url)
                                           "https://moved.example/"))
                                 checks)
                           'moved-to)
          #:name "and it says where it leads")
        (assert-equal #:expect 'not-a-page
          #:got (status-of checks "https://bytes.example/")
          #:name "an answer that is not a document is not a page")
        (assert-equal #:expect 'skipped
          #:got (status-of checks "mailto:someone@example.org")
          #:name "a mailto address is never asked, and never a failure")
        (assert-equal #:expect 3
          #:got (length (checks-failing checks))
          #:name "gone (refused or silent) and not-a-page fail; moved and skipped do not")))

    (test "an address is asked about once, however many folders hold it"
      (let* ((bookmarks (list (list 'dir "One" (list 'url "https://ok.example/"))
                              (list 'dir "Two" (list 'url "https://ok.example/"))))
             (asked '())
             (checks (check-links
                      bookmarks
                      #:probe (lambda (url)
                                (set! asked (cons url asked))
                                (fixture-site url)))))
        (assert-equal #:expect 1
          #:got (length checks)
          #:name "one reading for one address")
        (assert-equal #:expect 1
          #:got (length asked)
          #:name "and the server was asked once")))

    (test "a link written without a scheme is asked about as https"
      (assert-equal #:expect '("https://codeberg.org/jjba23")
        #:got (link-addresses (list (list 'url "codeberg.org/jjba23")))
        #:name "the file's shorthand is a page"))

    (test "a reading round-trips through its file"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/bookmarks.scm.checks.scm"))
                (checks (check-links
                         (list (list 'url "https://ok.example/")
                               (list 'url "https://gone.example/"))
                         #:probe fixture-site)))
           (write-checks! path checks)
           (assert-equal #:expect checks
             #:got (read-checks path)
             #:name "the reading that comes back is the reading that went in")
           (assert-equal #:expect #o600
             #:got (bitwise-and (stat:mode (stat path)) #o777)
             #:name "a reading is readable only by its owner")))))

    (test "a torn or foreign reading is ignored, not loaded"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/bookmarks.scm.checks.scm"))
                (checks (check-links (list (list 'url "https://ok.example/"))
                                     #:probe fixture-site))
                (text (call-with-output-string
                        (lambda (port) (write (checks->sexp checks) port))))
                (torn (substring text 0 (- (string-length text) 20))))
           (write-checks! path checks)
           ;; A truncated file is the shape a killed child leaves.
           (call-with-output-file path (lambda (port) (display torn port)))
           (assert-equal #:expect '()
             #:got (load-checks path)
             #:name "a session loads no reading rather than half of one")
           (write-checks! path '())
           (assert-equal #:expect '()
             #:got (read-checks path)
             #:name "an empty reading is a reading")
           (assert-true
             (and (catch 'checks-error
                         (lambda ()
                           (sexp->checks '(anansi-checks (version 99)))
                           #f)
                         (lambda (key . arguments) #t))
               #t)
             #:name "another version is refused by name")))))

    (test "the job child checks a file, writes its reading and answers the shell"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((bookmarks (string-append directory "/bookmarks.scm"))
                (results (string-append bookmarks ".checks.scm"))
                (guile (or (getenv "ANANSI_GUILE") "guile"))
                (core (string-append (getcwd) "/core"))
                (root (getcwd))
                (before (getenv "ANANSI_CONFIG_ACTION")))
           ;; A mailto address (skipped) and an address nothing listens on
           ;; (gone): the two rules that must hold without a network or a port
           ;; a busy machine may have taken.
           (call-with-output-file bookmarks
                                  (lambda (port)
                                    (display (bookmarks-source
                                              (list (list 'url "mailto:someone@example.org")
                                                    (list 'url "http://127.0.0.1:1/gone")))
                                             port)))
           (dynamic-wind
             (lambda () (setenv "ANANSI_CONFIG_ACTION" "check-bookmarks"))
             (lambda ()
               (setenv "ANANSI_CHECK_FILE" bookmarks)
               (setenv "ANANSI_CHECK_RESULTS" results)
               (let ((code (status:exit-val
                            (system* guile "-L" core "-L" root
                                     "-c" "(use-modules (anansi core)) (exit (main))"))))
                 (assert-equal #:expect 1
                   #:got code
                   #:name "a gone link makes the child's status non-zero")
                 (let ((checks (read-checks results)))
                   (assert-equal #:expect 2
                     #:got (length checks)
                     #:name "the reading holds both addresses")
                   (assert-equal #:expect 'gone
                     #:got (status-of checks "http://127.0.0.1:1/gone")
                     #:name "nothing listening is gone")
                   (assert-equal #:expect 'skipped
                     #:got (status-of checks "mailto:someone@example.org")
                     #:name "the mailto address is skipped, not failed"))))
             (lambda ()
               (if before
                 (setenv "ANANSI_CONFIG_ACTION" before)
                 (unsetenv "ANANSI_CONFIG_ACTION"))
               (unsetenv "ANANSI_CHECK_FILE")
               (unsetenv "ANANSI_CHECK_RESULTS")))))))

    (test "the summary counts each status and the rows put the status first"
      (let* ((checks (check-links
                      (list (list 'url "https://ok.example/")
                            (list 'url "https://gone.example/")
                            (list 'url "https://moved.example/")
                            (list 'url "https://bytes.example/")
                            (list 'url "mailto:someone@example.org"))
                      #:probe fixture-site)))
        (assert-equal #:expect
          "checked 5 links: 1 ok, 1 moved, 1 gone, 1 not a page, 1 skipped"
          #:got (checks-summary checks)
          #:name "the sentence names every count")
        (let ((rows (checks-rows checks)))
          (assert-equal #:expect 6
            #:got (length rows)
            #:name "one summary row and one row per reading")
          (assert-true (and (find (lambda (row) (string-prefix? "gone" row)) rows) #t)
            #:name "a row starts with the status a person scans for")))
      (assert-equal #:expect 1
        #:got (length (checks-rows '()))
        #:name "no check yet is one row saying so"))))

(define (spec)
  (veritas-run checks-suite))
