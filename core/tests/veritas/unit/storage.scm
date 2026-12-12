;; anansi -- clearing one origin's site data, spec for `clear-storage' (M5-05)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The command's own half: the origin it names, the wire request it sends, the
;; sentence it leaves behind, and the three refusals that happen before an engine
;; is asked.  The host's half -- the engine it reaches, the counts it answers and
;; the capability it names -- is `anansi-host/tests/m5_05.rs'.
;;
;; The fixture is the download spec's: a fake host that records every request and
;; answers from a script, so the clear is observed as the `view.command` message
;; it is, with no socket and no engine.

(define-module (veritas unit storage)
  #:use-module (veritas veritas)
  #:use-module (anansi api)
  #:use-module (anansi core)
  #:use-module ((anansi session) #:select (session-messages))
  #:use-module ((anansi failures) #:select (make-ipc-error))
  #:use-module (anansi window)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; The sentence of the `command-error' THUNK raised, or #f.
(define (refusal-message thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; The counts a host answers by default.
(define %report
  '(("cookies" . 3) ("localStorage" . 1) ("cache" . 0) ("serviceWorkers" . 2)))

;; A session over a host that records every request and answers REPORT for a
;; clear, or raises REFUSAL instead.  It mints one view per `view.create`.
(define* (storage-session #:key (report %report) (refusal #f))
  (let ((requests '())
        (views 0))
    (let ((session
           (make-session
            #:request
            (lambda (method parameters)
              (set! requests (append requests (list (cons method parameters))))
              (cond
                [(equal? "view.create" method)
                 (set! views (+ views 1))
                 (list (cons "view" (format #f "v~a" views)))]
                [(and refusal
                   (equal? "clear-storage" (assoc-ref parameters "command")))
                 (throw 'ipc-error refusal)]
                [(equal? "clear-storage" (assoc-ref parameters "command"))
                 report]
                [else '()]))
            #:close (lambda () #t)
            #:send (lambda (message) #t))))
      (cons session (lambda () requests)))))

;; The clear commands a session sent, oldest first.
(define (clear-requests pair)
  (filter (lambda (request)
            (and (equal? "view.command" (car request))
              (equal? "clear-storage" (assoc-ref (cdr request) "command"))))
          ((cdr pair))))

(define storage-suite
  (suite "clearing site data is one origin, the view's engine, and a count"
    (test "clear-storage names the page's canonical origin and says what the engine removed"
      (let* ((pair (storage-session))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://Example.COM/login?next=1"))
        (let ((said (session-dispatch session 'clear-storage '())))
          (assert-equal
            #:expect (string-append "cleared 3 cookies, 1 local storage entry, "
                                    "2 service workers for https://example.com")
            #:got said
            #:name "the sentence names every non-zero store and the canonical origin")
          (assert-true
            (and (any (lambda (message)
                        (string-contains message "cleared 3 cookies"))
                      (session-messages session))
              #t)
            #:name "and the same sentence is left in *Messages*")
          (let ((sent (clear-requests pair)))
            (assert-length #:expect 1 #:got sent
              #:name "one clear is one request")
            (let ((parameters (cdr (car sent))))
              (assert-equal #:expect "v1"
                #:got (assoc-ref parameters "view")
                #:name "addressed to the focused window's view")
              (assert-equal #:expect "view.command"
                #:got (car (car sent))
                #:name "through the command method the host already has")
              (assert-equal
                #:expect '(("origin" . "https://example.com"))
                #:got (assoc-ref parameters "arguments")
                #:name "with the origin as its one argument and nothing else"))))))

    (test "a clear that removed nothing says so, rather than showing zeroes"
      (let* ((pair (storage-session
                    #:report '(("cookies" . 0) ("localStorage" . 0)
                               ("cache" . 0) ("serviceWorkers" . 0))))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (assert-equal
          #:expect
          (string-append "cleared nothing for https://example.org: the engine had no "
                         "cookies, local storage, cache or service workers for it")
          #:got (session-dispatch session 'clear-storage '())
          #:name "an empty store is a fact, not a failure")))

    (test "a page with no origin refuses before any engine is asked"
      (let* ((pair (storage-session))
             (session (car pair)))
        (assert-matches #:pattern (make-regexp "not on an http or https page")
          #:got (refusal-message (lambda () (session-dispatch session 'clear-storage '())))
          #:name "the start page has no site data to clear")
        (assert-equal #:expect '()
          #:got (clear-requests pair)
          #:name "and the refusal sent nothing")))

    (test "a window with no view has no engine to ask"
      (let* ((pair (storage-session))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (set-window-view! (session-window session) #f)
        (assert-matches #:pattern (make-regexp "no page view")
          #:got (refusal-message (lambda () (session-dispatch session 'clear-storage '())))
          #:name "the window has a page but no engine surface")
        (assert-equal #:expect '()
          #:got (clear-requests pair)
          #:name "and no clear was sent")))

    (test "an engine that cannot clear is refused by name, not answered with a report"
      (let* ((pair (storage-session
                    #:refusal
                    (make-ipc-error
                     'capability-missing
                     (string-append "the engine does not support storage: this adapter "
                                    "cannot clear site data (M6-01)")
                     "storage")))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (let ((sentence (refusal-message
                         (lambda () (session-dispatch session 'clear-storage '())))))
          (assert-matches #:pattern (make-regexp "could not clear https://example.org")
            #:got sentence
            #:name "the command names the origin it could not clear")
          (assert-matches #:pattern (make-regexp "does not support storage")
            #:got sentence
            #:name "and repeats the engine's own sentence"))))

    (test "a report the core cannot read is refused, not printed as nothing"
      (let* ((pair (storage-session #:report '()))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (assert-matches #:pattern (make-regexp "not a site-data report with a cookies count")
          #:got (refusal-message
                 (lambda () (session-dispatch session 'clear-storage '())))
          #:name "a missing count is not zero")))))

(define (spec)
  (veritas-run storage-suite))
