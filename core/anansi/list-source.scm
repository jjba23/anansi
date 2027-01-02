;; anansi -- one configured filter-list source row
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The text shape of an `adblock-sources' row: `"URL = PATH"', where the URL is
;; an HTTP or HTTPS address and the path names the file a refresh writes.
;;
;; It is a module of its own because two callers read the row: the configuration
;; validator refuses a malformed row before a session starts, and the refresh
;; job parses the rows it is handed again, because a job child trusts nothing it
;; did not parse itself.  Both use this one rule, so the checker's answer and
;; the child's answer cannot drift.  Nothing here opens a file, asks a server or
;; starts a process.

(define-module (anansi list-source)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-13)
  #:export (list-source-split
            list-source-http-url?
            list-source-row
            list-source-finding))

;; A source row split into `(URL . PATH)` by its first `" = "', or #f when the
;; row is not a string with both halves present on one line.  The scheme is not
;; checked here: `list-source-http-url?' is the separate question that lets a
;; `ftp://...' row be reported as a URL this refresh cannot fetch rather than as
;; a row with no shape at all.
(define (list-source-split row)
  "Return a filter-list source @var{row} split into @code{(URL . PATH)}, or #f.

The row is one string, @code{\"URL = PATH\"}: the first @code{\" = \"} separates
the URL from the destination file.  Both halves are trimmed and must be
non-empty, and the path must be one line so a newline-separated list of rows is
unambiguous.  The URL's scheme is not checked here; @code{list-source-http-url?}
asks that separately.

@example
(list-source-split \"https://example.org/easylist.txt = /tmp/easylist.txt\")
@result{} (\"https://example.org/easylist.txt\" . \"/tmp/easylist.txt\")
@end example"
  (and (string? row)
    (let ((separator (string-contains row " = ")))
      (and separator
        (let ((url (string-trim-both (substring row 0 separator)))
              (path (string-trim-both (substring row (+ separator 3)
                                                 (string-length row)))))
          (and (not (string-null? url))
            (not (string-null? path))
            (not (string-any (lambda (character)
                               (or (char=? character #\newline)
                                 (char=? character #\return)))
                             path))
            (cons url path)))))))

(define (list-source-http-url? value)
  "Return @code{#t} when @var{value} is an HTTP or HTTPS URL.

The check is the one a fetch needs and not a URL parser: the string starts with
@code{http://} or @code{https://}, has something after the scheme, and contains
no whitespace.  A @code{ftp://}, @code{file://} or bare-word value is refused
by name later; araneola is the authority on whether the address is fetchable.

@example
(list-source-http-url? \"https://example.org/easylist.txt\")
@result{} #t
@end example"
  (and (string? value)
    (not (string-any char-whitespace? value))
    (or (and (string-prefix? "http://" value)
          (> (string-length value) (string-length "http://")))
      (and (string-prefix? "https://" value)
        (> (string-length value) (string-length "https://"))))))

(define (list-source-row row)
  "Return @var{row} as an HTTP(S) source @code{(URL . PATH)}, or @code{#f}.

It is @code{list-source-split} after the scheme question: a row whose URL is
not HTTP or HTTPS answers @code{#f} so a caller cannot hand a @code{file://}
address to a refresh by mistake.

@example
(list-source-row \"https://example.org/easylist.txt = /tmp/easylist.txt\")
@result{} (\"https://example.org/easylist.txt\" . \"/tmp/easylist.txt\")
@end example"
  (let ((split (list-source-split row)))
    (and split (list-source-http-url? (car split)) split)))

(define (list-source-finding row)
  "Return the finding sentence for @var{row}, or @code{#f} when it is valid.

The sentence names the reason: a value that is not a @code{\"URL = PATH\"} row
says what shape was expected, and a URL that is not HTTP or HTTPS names the URL
it was given.

@example
(list-source-finding \"ftp://example.org/list.txt = /tmp/list.txt\")
@result{} \"ftp://example.org/list.txt is not an HTTP or HTTPS URL\"
@end example"
  (cond
    [(not (string? row))
     (format #f "expected a \"URL = PATH\" filter-list source, not ~s" row)]
    [else
      (let ((split (list-source-split row)))
        (cond
          [(not split)
           (format #f "expected a \"URL = PATH\" filter-list source, not ~s" row)]
          [(not (list-source-http-url? (car split)))
           (format #f "~a is not an HTTP or HTTPS URL" (car split))]
          [else #f]))]))
