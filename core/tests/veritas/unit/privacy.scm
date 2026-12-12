;; anansi -- the privacy store, spec for `(anansi privacy)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M5-01 and M5-02's properties: a decision belongs to one origin and one kind,
;; `once` is consumed, `session` and `always` are not, a certificate exception
;; expires, and the file keeps only the decisions a run promised to remember.
;; The store is pure, so the clock is an argument and a test can name the second
;; an exception ends.

(define-module (veritas unit privacy)
  #:use-module (veritas veritas)
  #:use-module (anansi privacy)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; The sentence of a `privacy-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'privacy-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; A decision asked of a store, as the symbol a prompt draws.
(define (answer store origin kind)
  (permission-answer! store origin kind))

;; A path no other test uses, in the system temporary directory.
(define (temporary-privacy-path)
  (string-append "/tmp/anansi-privacy-"
                 (number->string (getpid))
                 "-"
                 (number->string (random 1000000))
                 ".scm"))

(define (call-with-privacy-file thunk)
  (let ((path (temporary-privacy-path)))
    (dynamic-wind
      (lambda () #t)
      (lambda () (thunk path))
      (lambda ()
        (when (file-exists? path) (delete-file path))))))

(define privacy-suite
  (suite "a privacy store remembers one answer per origin, kind and deadline"
    (test "an origin is lower-cased, keeps a non-default port and drops the path"
      (assert-equal #:expect "https://example.com"
        #:got (url-origin "https://Example.COM:443/a?q=1")
        #:name "the default https port and the rest of the URL are not the origin")
      (assert-equal #:expect "http://example.com:8080"
        #:got (url-origin "http://EXAMPLE.com:8080/x")
        #:name "a non-default port is part of the origin")
      (assert-equal #:expect "https://example.com"
        #:got (url-origin "https://example.com")
        #:name "a URL with no port has the scheme's default")
      (assert-false (url-origin "file:///tmp/page.html")
        #:name "a file URL has no site to ask")
      (assert-false (url-origin "anansi:start")
        #:name "an internal page has no origin")
      (assert-false (url-origin "not a URL")
        #:name "plain text is not an origin"))

    (test "a grant answers its origin and kind, not another one"
      (let ((store (make-privacy-store)))
        (permission-grant! store "https://example.org/" 'camera 'session)
        (assert-equal #:expect 'allow
          #:got (answer store "https://example.org/other" 'camera)
          #:name "a path on the same site shares the decision")
        (assert-false (answer store "https://other.example/" 'camera)
          #:name "another origin has no decision")
        (assert-false (answer store "https://example.org/" 'microphone)
          #:name "another kind has no decision")
        (assert-equal #:expect 'allow
          #:got (answer store "https://example.org/" 'camera)
          #:name "a session decision is not consumed")))

    (test "a once decision answers once and is gone"
      (let ((store (make-privacy-store)))
        (permission-grant! store "https://example.org/" 'geolocation 'once)
        (assert-equal #:expect 'allow
          #:got (answer store "https://example.org/" 'geolocation)
          #:name "the request in hand is allowed")
        (assert-false (answer store "https://example.org/" 'geolocation)
          #:name "the next request has to ask again")
        (assert-false (permission-entry store "https://example.org/" 'geolocation)
          #:name "and the consumed row is not in the store")))

    (test "a denial has the same durations as a grant"
      (let ((store (make-privacy-store)))
        (permission-deny! store "https://example.org/" 'notifications 'always)
        (assert-equal #:expect 'deny
          #:got (answer store "https://example.org/" 'notifications)
          #:name "an always denial answers deny")
        (assert-equal #:expect 'deny
          #:got (answer store "https://example.org/" 'notifications)
          #:name "and it is not consumed")
        (permission-grant! store "https://example.org/" 'notifications 'session)
        (assert-equal #:expect 'allow
          #:got (answer store "https://example.org/" 'notifications)
          #:name "a new grant replaces the denial")))

    (test "revoking one decision leaves the others, and revoking an origin counts"
      (let ((store (make-privacy-store)))
        (permission-grant! store "https://a.example/" 'camera 'session)
        (permission-grant! store "https://a.example/" 'microphone 'session)
        (permission-grant! store "https://b.example/" 'camera 'session)
        (assert-true (permission-revoke! store "https://a.example/" 'camera)
          #:name "the decision that was there is removed")
        (assert-false (permission-revoke! store "https://a.example/" 'camera)
          #:name "removing it again answers #f")
        (assert-false (answer store "https://a.example/" 'camera)
          #:name "the revoked kind asks again")
        (assert-equal #:expect 'allow
          #:got (answer store "https://a.example/" 'microphone)
          #:name "the other kind on the origin is untouched")
        (assert-equal #:expect 1
          #:got (permission-revoke-origin! store "https://a.example/")
          #:name "revoking an origin answers how many decisions went")
        (assert-false (answer store "https://a.example/" 'microphone)
          #:name "none of the origin's decisions survive")
        (assert-equal #:expect 'allow
          #:got (answer store "https://b.example/" 'camera)
          #:name "another origin is untouched")))

    (test "the entries are sorted by origin and then kind"
      (let ((store (make-privacy-store)))
        (permission-grant! store "https://b.example/" 'camera 'session)
        (permission-grant! store "https://a.example/" 'microphone 'session)
        (permission-grant! store "https://a.example/" 'camera 'session)
        (assert-equal #:expect '("https://a.example" "https://a.example"
                                 "https://b.example")
          #:got (map permission-origin (permission-entries store))
          #:name "origins sort first")
        (assert-equal #:expect '(camera microphone camera)
          #:got (map permission-kind (permission-entries store))
          #:name "kinds sort within one origin")))

    (test "a certificate exception is valid before its second and not at it"
      (let ((store (make-privacy-store)))
        (certificate-exception-add! store "https://self-signed.example/" 2000)
        (assert-true (certificate-exception-valid? store
                                                   "https://self-signed.example/path"
                                                   1999)
          #:name "the exception is valid before its deadline")
        (assert-false (certificate-exception-valid? store
                                                    "https://self-signed.example/"
                                                    2000)
          #:name "a deadline that arrived is over")
        (assert-false (certificate-exception-valid? store
                                                    "https://other.example/"
                                                    1999)
          #:name "an exception is for one origin, not every host")))

    (test "a certificate exception must be https and must expire"
      (assert-matches #:pattern (make-regexp "https origin")
        #:got (refusal-message
               (lambda ()
                 (certificate-exception-add! (make-privacy-store)
                                             "http://example.org/"
                                             2000)))
        #:name "an http origin cannot carry a certificate exception")
      (assert-matches #:pattern (make-regexp "positive whole number")
        #:got (refusal-message
               (lambda ()
                 (certificate-exception-add! (make-privacy-store)
                                             "https://example.org/"
                                             0)))
        #:name "an exception without a future second is refused"))

    (test "a second exception for one origin replaces the first"
      (let ((store (make-privacy-store)))
        (certificate-exception-add! store "https://example.org/" 2000)
        (certificate-exception-add! store "https://example.org/" 4000)
        (assert-equal #:expect 1
          #:got (length (certificate-exception-entries store))
          #:name "an origin has one exception, not two")
        (assert-true (certificate-exception-valid? store "https://example.org/" 3000)
          #:name "the second deadline is the one in force")
        (assert-true (certificate-exception-remove! store "https://example.org/")
          #:name "the exception can be removed")
        (assert-false (certificate-exception-valid? store "https://example.org/" 3000)
          #:name "and the origin is verified again")))

    (test "the file keeps always decisions and certificate exceptions"
      (call-with-privacy-file
       (lambda (path)
         (let ((store (make-privacy-store)))
           (permission-grant! store "https://example.org/" 'camera 'always)
           (permission-grant! store "https://example.org/" 'microphone 'session)
           (permission-deny! store "https://denied.example/" 'geolocation 'always)
           (certificate-exception-add! store "https://self-signed.example/" 3000)
           (write-privacy-file! path store)
           (let ((loaded (read-privacy-file path)))
             (assert-equal #:expect 'allow
               #:got (answer loaded "https://example.org/" 'camera)
               #:name "an always grant survives the file")
             (assert-false (answer loaded "https://example.org/" 'microphone)
               #:name "a session grant is not written")
             (assert-equal #:expect 'deny
               #:got (answer loaded "https://denied.example/" 'geolocation)
               #:name "an always denial survives the file")
             (assert-true (certificate-exception-valid? loaded
                                                        "https://self-signed.example/"
                                                        2999)
               #:name "the certificate exception survives with its deadline"))))))

    (test "a file whose digest does not match is refused"
      (call-with-privacy-file
       (lambda (path)
         (let ((store (make-privacy-store)))
           (permission-grant! store "https://example.org/" 'camera 'always)
           (write-privacy-file! path store)
           (let ((text (call-with-input-file path get-string-all)))
             (call-with-output-file path
                                    (lambda (port)
                                      (display
                                       (regexp-substitute/global #f "camera" text
                                                                 'pre "microphone" 'post)
                                       port))))
           (assert-matches #:pattern (make-regexp "digest does not match")
             #:got (refusal-message (lambda () (read-privacy-file path)))
             #:name "a hand-edited file is refused, not loaded")))))

    (test "a missing or torn file loads as an empty store"
      (assert-equal #:expect '()
        #:got (permission-entries
               (load-privacy-file "/tmp/anansi-privacy-no-such-file.scm"))
        #:name "a first run has no decisions")
      (call-with-privacy-file
       (lambda (path)
         (call-with-output-file path
                                (lambda (port) (display "not a privacy file" port)))
         (let ((messages '()))
           (let ((store (load-privacy-file path
                                           #:on-torn (lambda (message)
                                                       (set! messages
                                                             (cons message messages))))))
             (assert-equal #:expect '()
               #:got (permission-entries store)
               #:name "a torn file is ignored")
             (assert-equal #:expect 1
               #:got (length messages)
               #:name "the caller hears one sentence about it"))))))

    (test "the vocabulary refuses a kind, a duration and an answer it does not have"
      (assert-matches #:pattern (make-regexp "permission kind")
        #:got (refusal-message
               (lambda ()
                 (permission-grant! (make-privacy-store)
                                    "https://example.org/" 'teleport 'session)))
        #:name "an engine's own kind is not admitted by name")
      (assert-matches #:pattern (make-regexp "permission duration")
        #:got (refusal-message
               (lambda ()
                 (permission-deny! (make-privacy-store)
                                   "https://example.org/" 'camera 'forever)))
        #:name "an unknown duration is refused")
      (assert-matches #:pattern (make-regexp "privacy store")
        #:got (refusal-message (lambda () (permission-entries 42)))
        #:name "a store is asked of a store"))))

(define (spec)
  (veritas-run privacy-suite))
