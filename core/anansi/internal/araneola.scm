;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The one wrapper over the araneola modules anansi consumes (README.org,
;; Sections 4.5 and 18; task M4-01).
;;
;; Section 18's first rule: one wrapper per library, and the rest of the core
;; talks in anansi's own words.  `araneola' is the sibling that owns URL
;; canonicalisation -- the key M4-04 merges a repeated navigation by -- so this
;; module exposes exactly the questions the core asks and nothing else.
;;
;; *Why the delegate has a fallback.*  A checkout is a pin (`siblings/pins.scm',
;; `maak siblings-fetch'), not a vendored copy, so a checker without one still has
;; to run the gate, and the fallback is what keeps `maak ci' honest offline.  The
;; fallback is not a second opinion: it implements the documented rule -- drop
;; the fragment, lower-case the scheme and host, drop the scheme's default port,
;; turn an empty path into `/`, drop an empty query -- and a test asserts the two
;; answer the same for the whole corpus when the sibling is on the load path.
;;
;; *What it never does.*  No engine, no network, no file: canonicalisation is a
;; string question, and a wrapper that fetched or resolved anything would put I/O
;; on the navigation path the core must keep cheap.

(define-module (anansi internal araneola)
  #:declarative? #f
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (web uri)
  #:export (araneola-available?
            canonical-url
            url-host
            same-site?))

;; The sibling's URL module, when this image can load it.  `resolve-interface'
;; answers #f for a module no load path holds; the checkout is put on the load
;; path by the launcher and by `maak siblings', so a pinned run and a packaged run
;; reach the same code.
(define %araneola-url
  (false-if-exception (resolve-interface '(araneola url))))

(define (araneola-available?)
  "Return @code{#t} when this image loaded araneola's URL module.

A test and @code{--version} ask this: a run without the sibling uses the
documented fallback, and saying so is better than a canonical form that silently
came from somewhere else.

@example
(araneola-available?)
@result{} #t
@end example"
  (and %araneola-url #t))

(define (sibling-ref name)
  (and %araneola-url (module-ref %araneola-url name)))

;; ====== The fallback, which is the documented rule in code ======

(define %default-ports
  '(("http" . 80) ("https" . 443)))

(define (parse-uri value)
  "Return VALUE as a URI record, or #f when it is not one.

@code{string->uri-reference} is used rather than @code{string->uri} because a
relative reference is still a string this module may be asked about; the caller
decides whether a scheme is required."
  (and (string? value)
    (not (string-null? (string-trim value)))
    (false-if-exception (string->uri-reference (string-trim value)))))

;; RFC 3986's dot-segment removal, because araneola applies it and the merge key
;; must be the same string on both paths.  A path is absolute or relative, `..'
;; cannot climb above a root, and a trailing slash survives.
(define (remove-dot-segments path)
  (if (string-null? path)
    path
    (let* ((absolute? (char=? (string-ref path 0) #\/))
           (trailing? (or (string-suffix? "/" path)
                        (string-suffix? "/." path)
                        (string-suffix? "/.." path)))
           (kept (fold (lambda (segment kept)
                         (cond
                           [(or (string-null? segment) (string=? segment ".")) kept]
                           [(string=? segment "..") (if (null? kept) kept (cdr kept))]
                           [else (cons segment kept)]))
                       '()
                       (string-split path #\/)))
           (body (string-join (reverse kept) "/")))
      (cond
        [(and absolute? (string-null? body)) "/"]
        [absolute? (string-append "/" body (if trailing? "/" ""))]
        [(string-null? body) ""]
        [else (string-append body (if trailing? "/" ""))]))))

(define (fallback-canonical-url value)
  "The canonical identity of VALUE, by araneola's documented rule.

@code{#f} when VALUE is not an http or https URL: canonicalisation is the
identity of something a server can return, and a @code{mailto:} address has no
page behind it.  The fragment is dropped because it never changes the response;
the scheme and host are lower-cased; a default port disappears; dot segments are
resolved as araneola's URI reader resolves them; an empty path becomes @code{/};
an empty query is dropped."
  (let ((uri (parse-uri value)))
    (and uri
      (let ((scheme (and (uri-scheme uri)
                      (string-downcase (symbol->string (uri-scheme uri)))))
            (host (and (uri-host uri) (string-downcase (uri-host uri)))))
        (and scheme
          (and (member scheme '("http" "https")) host)
          (let* ((port (uri-port uri))
                 (default (assoc-ref %default-ports scheme))
                 (path (remove-dot-segments (or (uri-path uri) "")))
                 (query (uri-query uri)))
            (string-append
             scheme
             "://"
             host
             (if (and port (not (equal? port default)))
               (string-append ":" (number->string port))
               "")
             (if (or (not path) (string-null? path)) "/" path)
             (if (and query (not (string-null? query)))
               (string-append "?" query)
               ""))))))))

(define (fallback-url-host value)
  (let ((uri (parse-uri value)))
    (and uri
      (let ((host (uri-host uri)))
        (and host (string-downcase host))))))

;; ====== What the core asks ======

(define* (canonical-url value #:key (sibling? #t))
  "Return the canonical identity of the URL @var{value}, or @code{#f}.

The answer is the string two navigations to the same page share, which is what
M4-04 merges a sibling by: scheme and host lower-cased, the fragment gone, the
default port gone, an empty path @code{/}, an empty query dropped.  A value that
is not an http or https URL -- a @code{mailto:} address, a bare word -- answers
@code{#f}, because a merge needs an identity a server can return.

When the pinned araneola is on the load path this delegates to it, so the browser
and the crawler agree by construction; otherwise the documented rule above is the
answer, and a test asserts the two agree.  @var{sibling?} exists for that
comparison -- a test asks for the fallback in the same image -- and no command
passes @code{#f} for any other reason.

@example
(canonical-url \"HTTP://Example.ORG:80/a?b=1#top\")
@result{} \"http://example.org/a?b=1\"
@end example"
  (if (and sibling? %araneola-url)
    ((sibling-ref 'canonical-url) value)
    (fallback-canonical-url value)))

(define (url-host value)
  "Return the lower-case host of the URL @var{value}, or @code{#f}.

It is the host a prompt shows and the part @code{same-site?} compares; a string
that is not a URL answers @code{#f} rather than a guess."
  (if %araneola-url
    ((sibling-ref 'url-host) value)
    (fallback-url-host value)))

(define (same-site? left right)
  "Return @code{#t} when @var{left} and @var{right} are URLs on one host.

The comparison is by host and not by string prefix, so
@code{https://example.com.evil.test/} is not the same site as
@code{https://example.com/}.  Araneola's own @code{same-site?} takes an origin
URL and a host name, so this wrapper takes the two URLs a browser has and asks
the sibling the question they answer.  A value without a host is not the same
site as anything, including itself: there is nothing to compare."
  (let ((origin (url-host left))
        (candidate (url-host right)))
    (if %araneola-url
      ((sibling-ref 'same-site?) left candidate)
      (and origin candidate (string=? origin candidate)))))
