;; anansi -- URL-versus-search, spec for `(anansi internal lenkesamler)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M2-03's done-when names `codeberg.org/x', `mailto:...' and `magnet:...' as
;; the cases a precedence list must get right.  These properties read the same
;; list the commands read, so a scheme added here makes the command learn it in
;; the same edit.

(define-module (veritas unit lenkesamler)
  #:use-module (veritas veritas)
  #:use-module (anansi internal lenkesamler)
  #:use-module (srfi srfi-1)
  #:export (spec))

(define lenkesamler-suite
  (suite "a location is a URL or a search, and one list decides which"
    (test "the scheme list is stable and has no duplicates"
      (assert-true (list? (url-schemes))
        #:name "url-schemes answers a list")
      (assert-true (> (length (url-schemes)) 0)
        #:name "the list is not empty")
      (assert-equal #:expect (length (url-schemes))
        #:got (length (delete-duplicates (url-schemes) string=?))
        #:name "no scheme appears twice")
      (assert-true (every string? (url-schemes))
        #:name "every scheme is a string"))

    (test "a known scheme is read, case-insensitively, and an unknown one is not"
      (assert-equal #:expect "https"
        #:got (url-string-with-protocol "HTTPS://example.org/")
        #:name "the scheme is lower-cased")
      (assert-equal #:expect "magnet"
        #:got (url-string-with-protocol "magnet:?xt=urn:btih:abc")
        #:name "a magnet link names its scheme before the question mark")
      (assert-equal #:expect "mailto"
        #:got (url-string-with-protocol "mailto:someone@example.org")
        #:name "mailto is a known scheme")
      (assert-false (url-string-with-protocol "example.org/x")
        #:name "a host with no colon is not a scheme")
      (assert-false (url-string-with-protocol "frobnicate:thing")
        #:name "a scheme this browser does not know is not a URL protocol")
      (assert-false (url-string-with-protocol "https//example.org")
        #:name "a missing colon is not a scheme"))

    (test "a URL is a known scheme or a host-shaped token"
      (assert-true (absolute-url? "https://example.org/")
        #:name "https is a URL")
      (assert-true (absolute-url? "mailto:someone@example.org")
        #:name "mailto is a URL")
      (assert-true (absolute-url? "magnet:?xt=urn:btih:abc")
        #:name "magnet is a URL")
      (assert-true (absolute-url? "codeberg.org/x")
        #:name "a host-shaped token is a URL without a prefix")
      (assert-true (absolute-url? "localhost:8080/x")
        #:name "a host with a port and no scheme is still URL-shaped")
      (assert-false (absolute-url? "guile scheme")
        #:name "a sentence is a search")
      (assert-false (absolute-url? "search")
        #:name "a bare word is a search")
      (assert-false (absolute-url? ".")
        #:name "a lone dot is not a host")
      (assert-false (absolute-url? "")
        #:name "empty text is not a URL"))

    (test "the search URL is percent-encoded UTF-8 under one template"
      (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
        #:got (search-url "guile scheme")
        #:name "a space becomes %20")
      (assert-equal #:expect "https://duckduckgo.com/?q=a%2Bb%26c"
        #:got (search-url "a+b&c")
        #:name "reserved punctuation is escaped")
      (assert-equal #:expect "https://duckduckgo.com/?q=caf%C3%A9"
        #:got (search-url "café")
        #:name "non-ASCII is UTF-8 bytes, not a locale guess")
      (assert-false (search-url "   ")
        #:name "a blank query has no search")
      (assert-false (search-url "")
        #:name "an empty query has no search"))

    (test "url-or-search opens a URL unchanged and searches everything else"
      (assert-equal #:expect "codeberg.org/x"
        #:got (url-or-search "codeberg.org/x")
        #:name "a URL is returned verbatim")
      (assert-equal #:expect "codeberg.org/x"
        #:got (url-or-search " codeberg.org/x ")
        #:name "surrounding whitespace is trimmed before it is classified")
      (assert-equal #:expect "https://duckduckgo.com/?q=guile%20scheme"
        #:got (url-or-search "guile scheme")
        #:name "a sentence becomes a search")
      (assert-matches #:pattern (make-regexp "nothing to open")
        #:got (catch 'lenkesamler-error
                     (lambda () (url-or-search "  "))
                     (lambda (key subr message arguments data)
                       (apply format #f message arguments)))
        #:name "a blank location refuses rather than opening an empty page"))

    (test "a search template puts the encoded query where %s is"
      (assert-equal
        #:expect "https://kagi.com/search?q=guile%20scheme&lang=en"
        #:got (search-url-template
               "https://kagi.com/search?q=%s&lang=en" "guile scheme")
        #:name "the encoded query replaces the placeholder in the middle")
      (assert-equal #:expect "https://example.org/find?term=caf%C3%A9"
        #:got (search-url-template "https://example.org/find?term=%s" "café")
        #:name "non-ASCII is still UTF-8 bytes")
      (assert-false (search-url-template "https://example.org/?q=%s" "   ")
        #:name "a blank query has no search under any template")
      (assert-matches #:pattern (make-regexp "%s")
        #:got (catch 'lenkesamler-error
                     (lambda ()
                       (search-url-template "https://example.org/?q=" "query"))
                     (lambda (key subr message arguments data)
                       (apply format #f message arguments)))
        #:name "a template without the placeholder is refused by name")
      (assert-matches #:pattern (make-regexp "http or https")
        #:got (catch 'lenkesamler-error
                     (lambda ()
                       (search-url-template "ftp://example.org/?q=%s" "query"))
                     (lambda (key subr message arguments data)
                       (apply format #f message arguments)))
        #:name "a template outside http and https is refused by name"))

    (test "the search prefix is a parameter, so the engine is a setting"
      ;; The search-engine row (M3-04) picks an endpoint; the classification and
      ;; the encoding are the same whatever it picks.
      (assert-equal
        #:expect "https://en.wikipedia.org/w/index.php?search=guile%20scheme"
        #:got (search-url-with "https://en.wikipedia.org/w/index.php?search="
                               "guile scheme")
        #:name "a prefix replaces the endpoint and the query is still encoded")
      (assert-false (search-url-with "https://example.org/?q=" "   ")
        #:name "a blank query has no search under any prefix")
      (assert-matches #:pattern (make-regexp "non-empty string")
        #:got (catch 'lenkesamler-error
                     (lambda () (search-url-with "" "query"))
                     (lambda (key subr message arguments data)
                       (apply format #f message arguments)))
        #:name "an empty prefix is refused by name")
      (assert-equal #:expect "codeberg.org/x"
        #:got (url-or-search-with "https://kagi.com/search?q=" "codeberg.org/x")
        #:name "a URL is still a URL under another engine")
      (assert-equal #:expect "https://kagi.com/search?q=guile%20scheme"
        #:got (url-or-search-with "https://kagi.com/search?q=" "guile scheme")
        #:name "and a sentence is a search under it")
      (assert-false (url-or-search-with "https://kagi.com/search?q=" "  ")
        #:name "a blank location answers #f rather than raising, as search-url does"))))

(define (spec)
  (veritas-run lenkesamler-suite))
