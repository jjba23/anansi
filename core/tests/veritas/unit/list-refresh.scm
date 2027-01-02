;; anansi -- the supervised filter-list refresh, spec for `(anansi list-refresh)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Issue #60's unit proof: a source row's shape, an atomic write, the old file
;; kept on a failed or oversized download, refusal of a non-HTTP(S) URL by name,
;; progress and cancellation.  The fetch is a double here so the rules can be
;; proven without a network; the job child test below uses a local HTTP server
;; when the pinned araneola checkout is present and skips by name otherwise.

(define-module (veritas unit list-refresh)
  #:use-module (veritas veritas)
  #:use-module (anansi list-refresh)
  #:use-module (anansi list-source)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 rdelim)
  #:use-module (ice-9 textual-ports)
  #:use-module (ice-9 threads)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-60)
  #:export (spec))

(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-list-refresh-"
                             (symbol->string (gensym "refresh-"))
                             "-"
                             (number->string (getpid)))))
    (mkdir path)
    (define (cleanup)
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (let ((entry (string-append path "/" name)))
                      (when (file-exists? entry) (delete-file entry)))))
                (scandir path))
      (when (file-exists? path) (rmdir path)))
    (catch #t
           (lambda ()
             (let ((result (thunk path)))
               (cleanup)
               result))
           (lambda (key . arguments)
             (cleanup)
             (apply throw key arguments)))))

(define (read-text path)
  (call-with-input-file path get-string-all))

(define (write-text path text)
  (call-with-output-file path (lambda (port) (display text port))))

;; A probe fetch that answers one result and records the arguments it was
;; called with in the vector at index 0.
(define (probe-fetch calls response)
  (lambda (url timeout max-bytes)
    (vector-set! calls 0
                 (cons (list url timeout max-bytes) (vector-ref calls 0)))
    (response url)))

(define (result-response body)
  (lambda (url)
    (list (cons 'url url)
          (cons 'status 200)
          (cons 'body body)
          (cons 'truncated? #f)
          (cons 'error #f))))

(define (status-of result)
  (assq-ref result 'status))

(define (detail-of result)
  (assq-ref result 'detail))

;; ====== A local HTTP server for the job-child test ======

(define (shell-quote value)
  (string-append "'" (string-join (string-split value #\') "\"'\"") "'"))

(define (request-path line)
  (let ((parts (string-tokenize (string-trim-both line))))
    (if (and (>= (length parts) 2) (string-prefix? "/" (cadr parts)))
      (car (string-split (cadr parts) #\?))
      "/")))

(define (drain-headers port)
  (let loop ((line (read-line port)))
    (when (and line (not (string-null? (string-trim-both line))))
      (loop (read-line port)))))

(define (http-response body)
  (format #f
          (string-append
           "HTTP/1.1 200 OK\r\n"
           "Content-Type: text/plain\r\n"
           "Content-Length: ~a\r\n"
           "Connection: close\r\n\r\n~a")
          (bytevector-length (string->utf8 body))
          body))

;; Serve EXPECT requests from a loopback socket, answering each path in ROUTES,
;; and call PROC with the port.  The socket and thread are gone on the way out.
(define (call-with-http-server routes expect proc)
  (let* ((sock (socket PF_INET SOCK_STREAM 0)))
    (setsockopt sock SOL_SOCKET SO_REUSEADDR 1)
    (bind sock AF_INET INADDR_LOOPBACK 0)
    (listen sock 8)
    (let* ((port (sockaddr:port (getsockname sock)))
           (thread
            (call-with-new-thread
             (lambda ()
               (let loop ((left expect))
                 (when (> left 0)
                   (let* ((client (accept sock))
                          (connection (car client))
                          (line (read-line connection))
                          (path (request-path (or line "")))
                          (body (or (assoc-ref routes path) "not found")))
                     (drain-headers connection)
                     (display (http-response body) connection)
                     (force-output connection)
                     (close-port connection)
                     (loop (- left 1)))))))))
      (dynamic-wind
        (lambda () #t)
        (lambda () (proc port))
        (lambda ()
          (cancel-thread thread)
          (close-port sock))))))

;; Run THUNK with the environment NAME -> VALUE pairs set; a #f value unsets the
;; variable.  Every name is restored afterwards.
(define (call-with-variables bindings thunk)
  (let ((saved (map (lambda (entry)
                      (cons (car entry) (getenv (car entry))))
                    bindings)))
    (dynamic-wind
      (lambda ()
        (for-each (lambda (entry)
                    (if (cdr entry)
                      (setenv (car entry) (cdr entry))
                      (unsetenv (car entry))))
                  bindings))
      thunk
      (lambda ()
        (for-each (lambda (entry)
                    (if (cdr entry)
                      (setenv (car entry) (cdr entry))
                      (unsetenv (car entry))))
                  saved)))))

;; Run the core's `fetch-list' action in a child interpreter and answer
;; (EXIT-CODE . COMBINED-OUTPUT).  EXTRA-LOAD-PATH is an optional -L directory.
(define (run-fetch-list-action guile core root extra-load-path bindings)
  (call-with-variables
   bindings
   (lambda ()
     (let* ((load-argument (if extra-load-path
                             (format #f " -L ~a" (shell-quote extra-load-path))
                             ""))
            (command
             (format #f "exec ~a -L ~a -L ~a~a -c ~a 2>&1"
                     (shell-quote guile)
                     (shell-quote core)
                     (shell-quote root)
                     load-argument
                     (shell-quote
                      "(use-modules (anansi core)) (exit (main))")))
            (port (open-input-pipe command))
            (text (get-string-all port))
            (status (close-pipe port)))
       (cons (status:exit-val status) text)))))

(define list-refresh-suite
  ;; Sequential: the job-child tests set process environment variables, which a
  ;; fibre's interleaving must not share with another test.
  (suite "a filter-list refresh writes atomically and names every refusal"
    #:concurrent? #f
    (test "a source row parses URL and path, and non-HTTP or malformed rows are named"
      (assert-equal #:expect
        '("https://example.org/easylist.txt" . "/tmp/easylist.txt")
        #:got (list-source-row
               "https://example.org/easylist.txt = /tmp/easylist.txt")
        #:name "URL and path come back in one pair")
      (assert-equal #:expect
        '("https://example.org/easylist.txt" . "/tmp/easylist.txt")
        #:got (list-source-row
               "  https://example.org/easylist.txt   =   /tmp/easylist.txt  ")
        #:name "surrounding whitespace is trimmed")
      (assert-equal #:expect #f
        #:got (list-source-row "https://example.org/easylist.txt")
        #:name "a row with no destination is not a source row")
      (assert-equal #:expect #f
        #:got (list-source-row "ftp://example.org/easylist.txt = /tmp/easylist.txt")
        #:name "a non-HTTP(S) URL is not a source row")
      (assert-matches
        #:pattern (make-regexp "ftp://example.org/easylist.txt is not an HTTP or HTTPS URL")
        #:got (list-source-finding
               "ftp://example.org/easylist.txt = /tmp/easylist.txt")
        #:name "the finding names the URL")
      (assert-matches
        #:pattern (make-regexp "URL = PATH")
        #:got (list-source-finding "https://example.org/easylist.txt")
        #:name "a malformed row says what shape it expected")
      (assert-equal #:expect #f
        #:got (list-source-finding
               "https://example.org/easylist.txt = /tmp/easylist.txt")
        #:name "a valid row has no finding"))

    (test "a successful refresh writes the list atomically and reports its bytes"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/list.txt"))
                (calls (vector '()))
                (progress '())
                (body "! refreshed\n||ads.example.com^\n")
                (results (refresh-lists
                          (list (format #f "https://example.org/list.txt = ~a"
                                        path))
                          #:timeout 12
                          #:max-bytes 4096
                          #:fetch (probe-fetch calls (result-response body))
                          #:progress (lambda (done total result)
                                       (set! progress
                                             (append progress
                                                     (list (list done total
                                                                 (status-of result)))))))))
           (assert-equal #:expect '(ok)
             #:got (map status-of results)
             #:name "the row refreshed")
           (assert-equal #:expect body
             #:got (read-text path)
             #:name "the destination holds the response")
           (assert-equal #:expect #o600
             #:got (bitwise-and (stat:mode (stat path)) #o777)
             #:name "the file is mode 0600")
           (assert-equal #:expect (bytevector-length (string->utf8 body))
             #:got (assq-ref (car results) 'bytes)
             #:name "the result counts the bytes written")
           (assert-equal #:expect '(("https://example.org/list.txt" 12 4096))
             #:got (vector-ref calls 0)
             #:name "the fetch receives the URL, the timeout and the cap")
           (assert-equal #:expect '((1 1 ok))
             #:got progress
             #:name "progress reports one row of one")
           (assert-false (file-exists? (string-append path ".tmp"))
             #:name "the temporary file is gone after the rename")))))

    (test "a failed download names the URL and leaves the previous file untouched"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/list.txt"))
                (old "! old list\n")
                (calls (vector '()))
                (results
                 (begin
                   (write-text path old)
                   (refresh-lists
                    (list (format #f "https://example.org/list.txt = ~a" path))
                    #:timeout 7
                    #:fetch (probe-fetch
                             calls
                             (lambda (url)
                               (list (cons 'url url)
                                     (cons 'status 404)
                                     (cons 'body #f)
                                     (cons 'truncated? #f)
                                     (cons 'error 'http-error))))))))
           (assert-equal #:expect '(failed)
             #:got (map status-of results)
             #:name "the row failed")
           (assert-matches #:pattern (make-regexp "HTTP 404")
             #:got (detail-of (car results))
             #:name "the detail names the answer")
           (assert-matches #:pattern (make-regexp "https://example.org/list.txt")
             #:got (detail-of (car results))
             #:name "and the URL it was about")
           (assert-equal #:expect old
             #:got (read-text path)
             #:name "the previous list is still there")
           (assert-false (file-exists? (string-append path ".tmp"))
             #:name "no temporary file is left behind")))))

    (test "a timed-out and an oversized response are refused by name"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/list.txt"))
                (old "! old list\n")
                (calls (vector '())))
           (write-text path old)
           (let ((timed-out
                  (refresh-lists
                   (list (format #f "https://example.org/list.txt = ~a" path))
                   #:timeout 7
                   #:fetch (probe-fetch
                            calls
                            (lambda (url)
                              (list (cons 'url url)
                                    (cons 'status #f)
                                    (cons 'body #f)
                                    (cons 'truncated? #f)
                                    (cons 'error 'timeout)))))))
             (assert-equal #:expect '(failed)
               #:got (map status-of timed-out)
               #:name "a timeout is a failed row")
             (assert-matches #:pattern (make-regexp "timed out after 7 seconds")
               #:got (detail-of (car timed-out))
               #:name "and the detail names the timeout")
             (assert-equal #:expect old
               #:got (read-text path)
               #:name "the old list is kept"))
           (let ((oversized
                  (refresh-lists
                   (list (format #f "https://example.org/list.txt = ~a" path))
                   #:max-bytes 16
                   #:fetch (probe-fetch
                            calls
                            (result-response "0123456789abcdef-more")))))
             (assert-equal #:expect '(failed)
               #:got (map status-of oversized)
               #:name "an oversized response is a failed row")
             (assert-matches #:pattern (make-regexp "larger than 16 bytes")
               #:got (detail-of (car oversized))
               #:name "and the detail names the cap")
             (assert-equal #:expect old
               #:got (read-text path)
               #:name "the old list is kept after an oversized response"))))))

    (test "a non-HTTP row and a malformed row are refused before any request"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((calls (vector '()))
                (good (string-append directory "/good.txt"))
                (results (refresh-lists
                          (list "ftp://example.org/list.txt = /tmp/never.txt"
                                "https://example.org/no-destination"
                                (format #f "https://example.org/good.txt = ~a" good))
                          #:fetch (probe-fetch
                                   calls
                                   (result-response "||ads.example.com^\n")))))
           (assert-equal #:expect '(failed failed ok)
             #:got (map status-of results)
             #:name "the two bad rows fail and the good row still refreshes")
           (assert-matches
             #:pattern (make-regexp
                        (string-append "ftp://example.org/list.txt "
                                       "is not an HTTP or HTTPS URL"))
             #:got (detail-of (first results))
             #:name "the non-HTTP URL is refused by name")
           (assert-matches #:pattern (make-regexp "URL = PATH")
             #:got (detail-of (second results))
             #:name "the malformed row is refused by name")
           (assert-equal #:expect 1
             #:got (length (vector-ref calls 0))
             #:name "only the valid row was fetched")
           (assert-true (file-exists? good)
             #:name "the valid destination was written")))))

    (test "cancellation between rows keeps what finished and starts no new fetch"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((first (string-append directory "/first.txt"))
                (second (string-append directory "/second.txt"))
                (calls (vector '()))
                (cancelled? #f)
                (progress '())
                (results (refresh-lists
                          (list (format #f "https://example.org/first.txt = ~a" first)
                                (format #f "https://example.org/second.txt = ~a" second))
                          #:fetch (probe-fetch calls
                                               (result-response "! refreshed\n"))
                          #:progress (lambda (done total result)
                                       (set! progress (append progress (list done)))
                                       (set! cancelled? #t))
                          #:cancelled? (lambda () cancelled?))))
           (assert-equal #:expect '(ok)
             #:got (map status-of results)
             #:name "only the row finished before the stop is reported")
           (assert-equal #:expect '(1)
             #:got progress
             #:name "progress moved once")
           (assert-equal #:expect 1
             #:got (length (vector-ref calls 0))
             #:name "the second row was never fetched")
           (assert-true (file-exists? first)
             #:name "the first destination was written")
           (assert-false (file-exists? second)
             #:name "and the second was not touched")))))

    (test "the summary counts successes and names every failure"
      (assert-equal #:expect "1 filter list refreshed"
        #:got (refresh-summary '(((status . ok) (detail . "12 bytes"))))
        #:name "one success is one sentence")
      (assert-equal #:expect "no filter lists were refreshed"
        #:got (refresh-summary '())
        #:name "nothing attempted says so")
      (let ((summary
             (refresh-summary
              '(((status . ok) (detail . "12 bytes"))
                ((status . failed)
                 (detail . "https://example.org/a is not an HTTP or HTTPS URL"))
                ((status . failed)
                 (detail . "the download of https://example.org/b timed out"))))))
        (assert-matches #:pattern (make-regexp "2 of 3 filter lists failed")
          #:got summary
          #:name "the counts name what failed")
        (assert-matches #:pattern (make-regexp "https://example.org/a")
          #:got summary
          #:name "the first failure is named")
        (assert-matches #:pattern (make-regexp "https://example.org/b")
          #:got summary
          #:name "and the second failure is named")))

    (test "the fetch-list child refuses a bad row or bound by name and keeps the old file"
      (let ((guile (or (getenv "ANANSI_GUILE") "guile"))
            (root (getcwd))
            (core (string-append (getcwd) "/core")))
        (call-with-temporary-directory
         (lambda (directory)
           (let ((destination (string-append directory "/list.txt"))
                 (old "! old list\n"))
             (write-text destination old)
             (let* ((base-bindings
                     (list (cons "ANANSI_CONFIG_ACTION" "fetch-list")
                           (cons "ANANSI_CONFIG" #f)
                           (cons "ANANSI_CONFIG_DIR" #f)
                           (cons "XDG_STATE_HOME" (string-append directory "/state"))
                           (cons "XDG_DATA_HOME" (string-append directory "/data"))
                           (cons "XDG_CONFIG_HOME" (string-append directory "/config"))
                           (cons "ANANSI_FETCH_LIST_TIMEOUT" "5")
                           (cons "ANANSI_FETCH_LIST_MAX_BYTES" "1024")))
                    (run (lambda (bindings)
                           (run-fetch-list-action guile core root #f
                                                  (append base-bindings bindings)))))
               (let ((absent (run (list (cons "ANANSI_FETCH_LIST_SOURCES" #f)))))
                 (assert-equal #:expect 1
                   #:got (car absent)
                   #:name "no sources is a non-zero status")
                 (assert-matches
                   #:pattern (make-regexp
                              (string-append "ANANSI_FETCH_LIST_SOURCES "
                                             "names no filter-list sources"))
                   #:got (cdr absent)
                   #:name "and the sentence names the variable"))
               (let ((bad-url
                      (run (list (cons "ANANSI_FETCH_LIST_SOURCES"
                                       (format #f "ftp://example.org/list.txt = ~a"
                                               destination))))))
                 (assert-equal #:expect 1
                   #:got (car bad-url)
                   #:name "a non-HTTP(S) URL is a non-zero status")
                 (assert-matches
                   #:pattern (make-regexp
                              (string-append "ftp://example.org/list.txt "
                                             "is not an HTTP or HTTPS URL"))
                   #:got (cdr bad-url)
                   #:name "the child refuses it by name")
                 (assert-equal #:expect old
                   #:got (read-text destination)
                   #:name "and the old destination is untouched"))
               (let ((bad-row
                      (run (list (cons "ANANSI_FETCH_LIST_SOURCES"
                                       "https://example.org/no-destination")))))
                 (assert-equal #:expect 1
                   #:got (car bad-row)
                   #:name "a malformed row is a non-zero status")
                 (assert-matches #:pattern (make-regexp "URL = PATH")
                   #:got (cdr bad-row)
                   #:name "the child names the expected shape"))
               (let ((bad-timeout
                      (run (list (cons "ANANSI_FETCH_LIST_SOURCES"
                                       (format #f "https://example.org/list.txt = ~a"
                                               destination))
                                 (cons "ANANSI_FETCH_LIST_TIMEOUT" "0")))))
                 (assert-equal #:expect 1
                   #:got (car bad-timeout)
                   #:name "a timeout outside its bounds is a non-zero status")
                 (assert-matches
                   #:pattern (make-regexp "ANANSI_FETCH_LIST_TIMEOUT")
                   #:got (cdr bad-timeout)
                   #:name "the refusal names the variable"))
               (let ((bad-cap
                      (run (list (cons "ANANSI_FETCH_LIST_SOURCES"
                                       (format #f "https://example.org/list.txt = ~a"
                                               destination))
                                 (cons "ANANSI_FETCH_LIST_MAX_BYTES" "10")))))
                 (assert-equal #:expect 1
                   #:got (car bad-cap)
                   #:name "a size cap outside its bounds is a non-zero status")
                 (assert-matches
                   #:pattern (make-regexp "ANANSI_FETCH_LIST_MAX_BYTES")
                   #:got (cdr bad-cap)
                   #:name "the refusal names the variable"))))))))

    (test "the fetch-list child downloads locally and keeps the old file on failure"
      (let* ((guile (or (getenv "ANANSI_GUILE") "guile"))
             (root (getcwd))
             (core (string-append root "/core"))
             (sibling (string-append root "/siblings/checkouts/araneola/src")))
        (if (file-exists? (string-append sibling "/araneola/http.scm"))
          (call-with-temporary-directory
           (lambda (directory)
             (let ((good (string-append directory "/list.txt"))
                   (big (string-append directory "/big.txt"))
                   (body "! fetched\n||ads.example.com^\n")
                   (oversized (make-string 4096 #\a)))
               (write-text good "! old good\n")
               (write-text big "! old big\n")
               (call-with-http-server
                (list (cons "/list.txt" body)
                      (cons "/big.txt" oversized))
                3
                (lambda (port)
                  (let ((base (format #f "http://127.0.0.1:~a" port)))
                    (define (run rows max-bytes)
                      (run-fetch-list-action
                       guile core root sibling
                       (list (cons "ANANSI_CONFIG_ACTION" "fetch-list")
                             (cons "ANANSI_CONFIG" #f)
                             (cons "ANANSI_CONFIG_DIR" #f)
                             (cons "XDG_STATE_HOME" (string-append directory "/state"))
                             (cons "XDG_DATA_HOME" (string-append directory "/data"))
                             (cons "XDG_CONFIG_HOME" (string-append directory "/config"))
                             (cons "ANANSI_FETCH_LIST_SOURCES" rows)
                             (cons "ANANSI_FETCH_LIST_TIMEOUT" "5")
                             (cons "ANANSI_FETCH_LIST_MAX_BYTES" max-bytes))))
                    (let ((success (run (format #f "~a/list.txt = ~a" base good)
                                        "1024")))
                      (assert-equal #:expect 0
                        #:got (car success)
                        #:name "one reachable list exits zero")
                      (assert-equal #:expect body
                        #:got (read-text good)
                        #:name "the destination holds the downloaded list")
                      (assert-equal #:expect #o600
                        #:got (bitwise-and (stat:mode (stat good)) #o777)
                        #:name "the downloaded list is mode 0600")
                      (assert-matches #:pattern (make-regexp "\"fraction\"")
                        #:got (cdr success)
                        #:name "the child printed JSON progress lines")
                      (assert-matches #:pattern (make-regexp "1 filter list refreshed")
                        #:got (cdr success)
                        #:name "and a summary line"))
                    (write-text good "! old good two\n")
                    (let ((mixed
                           (run (format #f "~a/list.txt = ~a~%~a/big.txt = ~a"
                                        base good base big)
                                "1024")))
                      (assert-equal #:expect 1
                        #:got (car mixed)
                        #:name "an oversized response makes the run non-zero")
                      (assert-equal #:expect body
                        #:got (read-text good)
                        #:name "the good list in the same run still updated")
                      (assert-equal #:expect "! old big\n"
                        #:got (read-text big)
                        #:name "the oversized list's old file is kept")
                      (assert-matches #:pattern (make-regexp "larger than 1024 bytes")
                        #:got (cdr mixed)
                        #:name "the failure names the size cap")
                      (assert-true (and (string-contains (cdr mixed) base) #t)
                        #:name "and the URL it refused")
                      (assert-false (file-exists? (string-append big ".tmp"))
                        #:name "no temporary file is left behind"))))))))
          (begin
            (display "fetch-list: skip -- the pinned araneola is not checked out\n")
            #t))))))

(define (spec)
  (veritas-run list-refresh-suite))
