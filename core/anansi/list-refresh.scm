;; anansi -- the supervised refresh of a filter list
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Downloading the filter lists an `adblock-sources' row names (issue #60).
;;
;; The mode and its compiler never fetch anything: `adblock-compile' is pure and
;; the policy bundle is compiled from local files.  A refresh is therefore its
;; own work, run by a supervised job child: this module reads the rows the job is
;; handed, fetches each HTTP or HTTPS URL with a per-URL timeout and size cap,
;; writes each destination atomically only when its whole response arrived, and
;; answers a result per row.
;;
;; *The old list is the fallback.*  A failed fetch, an oversized response, a
;; malformed row and a write that cannot happen all leave the previous file
;; exactly as it was: the temporary file `write-atomic-file!' uses is removed and
;; the destination is never opened for writing directly.  A refresh that fails
;; halfway keeps every earlier success and names the row that failed.
;;
;; *Cancellation is a poll between rows.*  The child polls a cancelled predicate
;; before each row, so a job the person stopped keeps the lists it already
;; finished and starts no fetch mid-cancellation.  A fetch already in flight is
;; bounded by the per-URL timeout and, for a killed job, by `write-atomic-file!'s
;; rename-only-after-success rule.
;;
;; Nothing here runs a script or interprets a filter list: a response is bytes
;; written as data and the pure `(anansi adblock)' compiler reads the file on the
;; next policy compile.

(define-module (anansi list-refresh)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module (anansi list-source)
  #:use-module (anansi internal araneola)
  #:use-module (ice-9 format)
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (list-refresh-default-timeout
            list-refresh-default-max-bytes
            fetch-list-url
            refresh-lists
            refresh-result-ok?
            refresh-summary))

;; The defaults the configuration rows also name.  They are repeated here only as
;; the fallback for a caller that does not pass a bound; a session reads the rows
;; and passes their values explicitly.
(define %default-timeout
  30)

(define %default-max-bytes
  5242880)

(define (list-refresh-default-timeout)
  "Return the per-URL timeout, in seconds, a filter-list refresh uses by default.

It is the same thirty seconds `adblock-timeout' starts at, and a caller that
reads that row passes its value instead of relying on this fallback.

@example
(list-refresh-default-timeout)
@result{} 30
@end example"
  %default-timeout)

(define (list-refresh-default-max-bytes)
  "Return the size cap, in bytes, a filter-list refresh uses by default.

It is the same five mebibytes `adblock-max-bytes' starts at; a list larger than
this is refused by name and the previous file is kept.

@example
(list-refresh-default-max-bytes)
@result{} 5242880
@end example"
  %default-max-bytes)

;; A condition's sentence, as the result alist's `error' carries it.  A raised
;; error is flattened to a string rather than re-raised: a job child's failure is
;; a result a person reads, not a stack a caller has to catch.
(define (error-sentence key arguments)
  (let ((message (and (>= (length arguments) 2)
                   (string? (cadr arguments))
                   (cadr arguments)))
        (values (and (>= (length arguments) 3)
                  (list? (caddr arguments))
                  (caddr arguments))))
    (cond
      [(and message values)
       (catch #t
              (lambda () (apply format #f message values))
              (lambda _ message))]
      [message message]
      [(symbol? key) (symbol->string key)]
      [else "the request failed"])))

(define (string-byte-length value)
  (bytevector-length (string->utf8 value)))

(define (fetch-list-url url timeout max-bytes)
  "Fetch @var{url} for a filter-list refresh and return araneola's result alist.

The request is bounded by @var{timeout} seconds and by @var{max-bytes} bytes: one
byte beyond the cap is asked for, so a body of exactly the cap is complete and a
larger one is marked @code{truncated?}.  This is the default @var{fetch} of
@code{refresh-lists}; a test hands over its own and calls no network.

@example
(assq-ref (fetch-list-url \"https://example.org/list.txt\" 30 5242880) 'status)
@result{} 200
@end example"
  (crawl-fetch url #:timeout timeout #:limit (+ max-bytes 1)))

;; Run FETCH without letting a server or a missing sibling escape as an
;; exception: a fetch's failure is a result value, like araneola's own.
(define (call-fetch fetch url timeout max-bytes)
  (catch #t
         (lambda () (fetch url timeout max-bytes))
         (lambda (key . arguments)
           (list (cons 'url url)
                 (cons 'status #f)
                 (cons 'body #f)
                 (cons 'truncated? #f)
                 (cons 'error (error-sentence key arguments))))))

;; What one response means for a refresh: three values -- whether it can be
;; written, the body text or the refusal sentence, and the byte count or #f.
(define (refresh-outcome url timeout max-bytes result)
  (let ((error (assq-ref result 'error))
        (status (assq-ref result 'status))
        (body (assq-ref result 'body))
        (truncated (assq-ref result 'truncated?)))
    (cond
      [(eq? error 'timeout)
       (values #f
               (format #f "the download of ~a timed out after ~a seconds"
                       url timeout)
               #f)]
      [(and error status)
       (values #f
               (format #f
                       "the download of ~a failed: the server answered HTTP ~a (~a)"
                       url status error)
               #f)]
      [error
        (values #f
                (format #f "the download of ~a failed: ~a" url error)
                #f)]
      [(or (not (integer? status)) (< status 200) (>= status 300))
       (values #f
               (if (integer? status)
                 (format #f
                         "the download of ~a failed: the server answered HTTP ~a"
                         url status)
                 (format #f
                         "the download of ~a failed: the server gave no HTTP status"
                         url))
               #f)]
      [(or truncated
         (and (string? body) (> (string-byte-length body) max-bytes)))
       (values #f
               (format #f "the download of ~a is larger than ~a bytes"
                       url max-bytes)
               #f)]
      [else
        (let ((text (if (string? body) body "")))
          (values #t text (string-byte-length text)))])))

(define (refresh-result url path status detail bytes at)
  (list (cons 'url url)
        (cons 'path path)
        (cons 'status status)
        (cons 'detail detail)
        (cons 'bytes bytes)
        (cons 'at at)))

(define (refresh-result-ok? result)
  "Return @code{#t} when @var{result} names a successful filter-list refresh.

@var{result} is one entry of @code{refresh-lists}'s answer: an alist with
@code{url}, @code{path}, @code{status}, @code{detail}, @code{bytes} and
@code{at}.  A result that was written has status @code{ok}; a row that was
refused, failed or could not be written has status @code{failed} and a detail
sentence naming it.

@example
(refresh-result-ok? '((status . ok)))
@result{} #t
@end example"
  (eq? (assq-ref result 'status) 'ok))

(define (write-download path text)
  (catch #t
         (lambda ()
           (write-atomic-file! path text #:mode #o600)
           #f)
         (lambda (key . arguments)
           (error-sentence key arguments))))

(define (refresh-row fetch row timeout max-bytes at)
  "Refresh one row ROW and return its result alist."
  (let ((split (list-source-split row)))
    (cond
      [(not split)
       (refresh-result #f #f 'failed (list-source-finding row) #f at)]
      [(not (list-source-http-url? (car split)))
       (refresh-result (car split) (cdr split) 'failed
                       (format #f "~a is not an HTTP or HTTPS URL" (car split))
                       #f at)]
      [else
        (let* ((url (car split))
               (path (cdr split))
               (response (call-fetch fetch url timeout max-bytes)))
          (call-with-values
            (lambda ()
              (refresh-outcome url timeout max-bytes response))
            (lambda (writable? outcome bytes)
              (if writable?
                (let ((write-error (write-download path outcome)))
                  (if write-error
                    (refresh-result
                     url path 'failed
                     (format #f
                             "the download of ~a could not be written to ~a: ~a"
                             url path write-error)
                     #f at)
                    (refresh-result
                     url path 'ok
                     (format #f "~a bytes" bytes)
                     bytes at)))
                (refresh-result url path 'failed outcome #f at)))))])))

(define* (refresh-lists rows #:key
                        (timeout %default-timeout)
                        (max-bytes %default-max-bytes)
                        (fetch fetch-list-url)
                        (progress (lambda (done total result) #t))
                        (cancelled? (lambda () #f)))
  "Refresh each filter-list source in @var{rows} and return one result per row.

@var{rows} are the strings an @code{adblock-sources} row holds, each
@code{\"URL = PATH\"}.  Each row is parsed again here, so the child trusts its
own reading and a @code{ftp://} URL or a malformed row is refused by name before
any request.  @var{timeout} is the seconds one request may take and
@var{max-bytes} the most body bytes accepted; an oversized response is refused
without writing and the previous destination stays.  A successful response is
written with @code{write-atomic-file!} at mode 0600.

@var{fetch} is the request procedure called as @code{(fetch URL TIMEOUT
MAX-BYTES)}; it answers araneola's result alist and defaults to
@code{fetch-list-url}.  @var{progress} is called as @code{(progress DONE TOTAL
RESULT)} after each row, starting at one, and @var{cancelled?} is polled before
each row so a stopped job keeps the lists it already completed and starts no new
fetch.

The answer is one alist per attempted row in row order, each with @code{url},
@code{path}, @code{status} (@code{ok} or @code{failed}), @code{detail},
@code{bytes} and @code{at}.  A failure never removes the previous destination: a
failed fetch, a refused URL, an oversized response and a failed write all leave
the old file untouched.

@example
(map (lambda (result) (assq-ref result 'status))
     (refresh-lists (list \"https://example.org/list.txt = /tmp/list.txt\")))
@result{} (ok)
@end example"
  (let ((total (length rows)))
    (let loop ((rest rows) (done 0) (results '()))
      (if (or (null? rest) (cancelled?))
        (reverse results)
        (let* ((row (car rest))
               (result (refresh-row fetch row timeout max-bytes (current-time)))
               (next (+ done 1)))
          (progress next total result)
          (loop (cdr rest) next (cons result results)))))))

(define (refresh-summary results)
  "Return @var{results} as one sentence a person reads.

The sentence names the counts and, when a row failed, each failure's own detail
so the job's last message names every URL and row that needs attention.  A list
of no results says that nothing was attempted rather than claiming success.

@example
(refresh-summary '(((status . ok))))
@result{} \"1 filter list refreshed\"
@end example"
  (let* ((total (length results))
         (ok (count refresh-result-ok? results))
         (failed (- total ok))
         (details (filter-map (lambda (result)
                                (and (not (refresh-result-ok? result))
                                  (assq-ref result 'detail)))
                              results)))
    (cond
      [(zero? total) "no filter lists were refreshed"]
      [(zero? failed)
       (format #f "~a filter list~a refreshed"
               total
               (if (= total 1) "" "s"))]
      [else
        (format #f "~a of ~a filter list~a failed: ~a"
                failed total
                (if (= total 1) "" "s")
                (string-join details "; "))])))
