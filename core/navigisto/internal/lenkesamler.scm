;; navigisto -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; URL-versus-search for the prompt commands (README.org, Section 4.5; task
;; M2-03).
;;
;; The sibling `lenkesamler' library owns this question for the browser as a
;; whole.  This checkout does not vendor the sibling, so this module keeps the
;; small, documented subset M2-03 needs: the scheme list, the predicate that
;; says whether text already carries one, and the one search template.  When the
;; sibling is packaged for this Guile, the names here stay the same and its
;; implementation can replace this file without touching a command.
;;
;; The rule is deliberately data, not a chain of special cases: a known scheme
;; is a URL, a host-shaped token (a dot, no whitespace) is a URL, and everything
;; else is a search.  `codeberg.org/x', `mailto:...' and `magnet:...' therefore
;; need no arm each, and a bare word never becomes a URL by accident.
;;
;; Nothing here does I/O or reads configuration.

(define-module (navigisto internal lenkesamler)
  #:declarative? #t
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-13)
  #:export (url-schemes
            url-string-with-protocol
            absolute-url?
            search-url
            url-or-search))

;; The schemes a browser command may open without treating the text as a
;; search.  It is a list and not a predicate so a settings file or a test can
;; read the same vocabulary the command uses.
(define %url-schemes
  '("http" "https" "ftp" "file" "data" "about" "mailto" "magnet"
    "view-source"))

(define (url-schemes)
  "Return the URL schemes this browser recognizes, in a stable order.

The list is the one `absolute-url?' reads, so a caller that adds a scheme adds
it here and in no command.  @code{http}, @code{https}, @code{ftp}, @code{file},
@code{data}, @code{about}, @code{mailto}, @code{magnet} and @code{view-source}
are enough for M2-03; a future scheme is a line, not a branch.

@example
(url-schemes)
@result{} (\"http\" \"https\" ...)
@end example"
  %url-schemes)

;; The scheme a string starts with, lower-cased and without its colon, or `#f'.
;; A scheme is ASCII letters followed by letters, digits, `+', `-' or `.'; the
;; question mark in `magnet:?xt=...' belongs to the location, not the scheme.
(define (url-string-with-protocol value)
  "Return the lower-case scheme VALUE starts with, or #f.

The answer is the text before the first colon when that text is a URL scheme and
is one of `url-schemes'.  A string with no colon, or with a scheme this browser
does not recognize, is #f: `codeberg.org/x' is a host-shaped URL, not a scheme,
and `magnet:?xt=...' names the known `magnet' scheme.

@example
(url-string-with-protocol \"HTTPS://example.org/\")
@result{} \"https\"
@end example"
  (and (string? value)
    (let ((colon (string-index value #\:)))
      (and colon
        (> colon 0)
        (let ((candidate (string-downcase (substring value 0 colon))))
          (and (string-every (lambda (character)
                               (or (char-alphabetic? character)
                                 (char-numeric? character)
                                 (memv character '(#\+ #\- #\.))))
                             candidate)
            (member candidate %url-schemes)
            candidate))))))

;; Whether VALUE is host-shaped: a dot, no whitespace, and not starting or
;; ending with a dot.  This is the one heuristic beside the scheme list; it is
;; what lets a person type `codeberg.org/x' without a prefix and still searches
;; for a sentence.
(define (host-shaped? value)
  (and (string? value)
    (> (string-length value) 0)
    (not (string-any char-whitespace? value))
    (string-contains value ".")
    (not (char=? (string-ref value 0) #\.))
    (not (char=? (string-ref value (- (string-length value) 1)) #\.))))

;; A host with a port but no dot (`localhost:8080/x') is URL-shaped too: the
;; colon is followed by digits and then the end or a slash.  `mailto:' and
;; `magnet:' never reach this because the scheme list answers first.
(define (host-with-port? value)
  (and (string? value)
    (not (string-any char-whitespace? value))
    (let* ((colon (string-index value #\:))
           (slash (and colon (string-index value #\/ (+ colon 1))))
           (port (and colon
                   (substring value (+ colon 1) (or slash (string-length value))))))
      (and colon
        (> colon 0)
        (not (string-null? port))
        (string-every char-numeric? port)))))

(define (absolute-url? value)
  "Answer whether VALUE is a URL rather than text to search for.

It is true when VALUE names one of `url-schemes' or is host-shaped
(`codeberg.org/x').  A sentence with spaces, a bare word and an empty string are
false, which is what sends them to the search template.

@example
(absolute-url? \"mailto:someone@example.org\")
@result{} #t
(absolute-url? \"guile scheme\")
@result{} #f
@end example"
  (and (or (url-string-with-protocol value)
         (host-shaped? value)
         (host-with-port? value))
    #t))

;; Percent-encode QUERY as UTF-8, leaving only RFC 3986's unreserved bytes.  The
;; search template is a data choice, but encoding is not: a space is `%20', not
;; a `+' that a different search engine would read differently.
(define (percent-encode value)
  (let ((bytes (string->utf8 value)))
    (let loop ((index 0) (out '()))
      (if (= index (bytevector-length bytes))
        (apply string-append (reverse out))
        (let* ((byte (bytevector-u8-ref bytes index))
               (plain? (or (and (>= byte 48) (<= byte 57))
                         (and (>= byte 65) (<= byte 90))
                         (and (>= byte 97) (<= byte 122))
                         (memv byte '(45 46 95 126)))))
          (loop (+ index 1)
                (cons (if plain?
                        (string (integer->char byte))
                        (let ((hex (string-upcase (number->string byte 16))))
                          (string-append "%"
                                         (if (= (string-length hex) 1)
                                           (string-append "0" hex)
                                           hex))))
                      out)))))))

;; The search endpoint.  One prefix because a command is not the place to choose
;; a search engine; a settings file can replace it in M3.
(define %search-prefix
  "https://duckduckgo.com/?q=")

(define (search-url query)
  "Return the search URL for QUERY, or #f when QUERY is empty or whitespace.

The endpoint is `https://duckduckgo.com/?q=' and QUERY is UTF-8
percent-encoded.  A blank query has no search to make and answers #f rather than
a page of nothing.

@example
(search-url \"guile scheme\")
@result{} \"https://duckduckgo.com/?q=guile%20scheme\"
@end example"
  (unless (string? query)
    (scm-error 'lenkesamler-error 'search-url
               "a search query is a string, not ~s" (list query) #f))
  (let ((trimmed (string-trim-both query)))
    (and (not (string-null? trimmed))
      (string-append %search-prefix (percent-encode trimmed)))))

(define (url-or-search value)
  "Return the URL to open for VALUE: VALUE itself when it is a URL, otherwise
the `search-url' of it.

A blank VALUE is refused: a command that opened an empty page would be a command
that did nothing and said it had.

@example
(url-or-search \"codeberg.org/x\")
@result{} \"codeberg.org/x\"
(url-or-search \"guile scheme\")
@result{} \"https://duckduckgo.com/?q=guile%20scheme\"
@end example"
  (unless (string? value)
    (scm-error 'lenkesamler-error 'url-or-search
               "a location is a string, not ~s" (list value) #f))
  (let ((trimmed (string-trim-both value)))
    (if (absolute-url? trimmed)
      trimmed
      (or (search-url trimmed)
        (scm-error 'lenkesamler-error 'url-or-search
                   "there is nothing to open in ~s" (list value) #f)))))
