;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The one wrapper over the araneola modules anansi consumes (README.md,
;; The trees and the sibling rules; task M4-01).
;;
;; The sibling rules' first rule: one wrapper per library, and the rest of the core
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
            araneola-crawl-available?
            canonical-url
            url-host
            url-path+query
            same-site?
            crawl-fetch
            crawl-html?
            crawl-robots
            crawl-allowed?
            crawl-crawl-delay
            crawl-robots-sitemaps
            crawl-analyze
            crawl-in-scope?
            crawl-sitemap-open
            crawl-sitemap-add!
            crawl-sitemap-finish!
            crawl-sitemap-abort!
            crawl-sitemap-count
            crawl-sleep))

;; A module interface that actually holds `binding', or #f.
;;
;; Guile registers a module before it loads its dependencies, so an import that
;; failed on a missing dependency (araneola's scriba, htmlprag) leaves an empty
;; module behind that a second `resolve-interface' still finds.  A presence check
;; that only asked for the module would call that a working araneola and let a
;; crawl fail later; asking for one of the procedures we call is the honest
;; question.
(define (interface-with module-name binding)
  (let ((interface (false-if-exception (resolve-interface module-name))))
    (and interface (module-variable interface binding) interface)))

;; The sibling's URL module, when this image can load it.  `resolve-interface'
;; answers #f for a module no load path holds; the checkout is put on the load
;; path by the launcher and by `maak siblings', so a pinned run and a packaged run
;; reach the same code.
(define %araneola-url
  (interface-with '(araneola url) 'canonical-url))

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

(define (url-path+query value)
  "Return the path (and query, when present) of the URL @var{value}, or @code{#f}.

It is the string a robots.txt rule is matched against: a rule names a path, not
a scheme or a host, so the crawler drops everything before the first slash.  An
empty path is @code{/}, because that is the resource the origin serves; a value
that is not a URL is @code{#f} rather than a guess."
  (let ((uri (parse-uri value)))
    (and uri
      (let ((path (let ((given (uri-path uri)))
                    (if (or (not given) (string-null? given)) "/" given)))
            (query (uri-query uri)))
        (if (and query (not (string-null? query)))
          (string-append path "?" query)
          path)))))

;; ====== The crawl's parts, each behind this module ======
;;
;; M6-06 needs the fetch, robots, HTML and sitemap modules, not the sibling's
;; breadth-first queue: that queue reports a page to its writer as one URL and a
;; last-modified date, and an outline node also needs a title, a depth and the
;; page that discovered it.  The wrapper still owns every sibling call, so the
;; crawler in `(anansi crawl)' talks in anansi's words and a pinned araneola
;; change is felt here first.
;;
;; A module that is absent makes only the crawl refuse: a browser without the
;; sibling still canonicalises URLs and reads history with the fallback above.

(define %araneola-http
  (interface-with '(araneola http) 'fetch-url))

(define %araneola-html
  (interface-with '(araneola html) 'html->sxml-safe))

(define %araneola-robots
  (interface-with '(araneola robots) 'fetch-robots))

(define %araneola-sitemap
  (interface-with '(araneola sitemap) 'open-sitemap-writer))

(define (araneola-crawl-available?)
  "Return @code{#t} when the modules a crawl needs loaded from the pinned araneola.

A crawl needs HTTP, HTML, robots.txt and the sitemap writer; the URL module is
already what @code{araneola-available?} asks about.  A run without them can still
browse, but `crawl-site' refuses by name instead of fetching with an
approximation nobody wrote.

@example
(araneola-crawl-available?)
@result{} #t
@end example"
  (and %araneola-http %araneola-html %araneola-robots %araneola-sitemap #t))

(define (crawl-ref module name)
  (and module (module-ref module name)))

(define (crawl-refuse procedure message . arguments)
  (apply scm-error 'crawl-error procedure message arguments (list #f)))

(define (require-crawl-module procedure module name)
  (or module
    (crawl-refuse procedure
                  "the pinned araneola is not on the load path, so ~a is unavailable"
                  name)))

(define %default-crawl-user-agent
  "Anansi (+https://github.com/jjba23/anansi)")

(define* (crawl-fetch url #:key
                      (user-agent %default-crawl-user-agent)
                      (timeout 30)
                      (limit #f))
  "Fetch @var{url} once and return araneola's result alist.

The alist is the sibling's: @code{url} (after redirects), @code{status},
@code{body}, @code{content-type}, @code{last-modified}, @code{robots-tag},
@code{redirects}, @code{truncated?} and @code{error}.  This wrapper adds
@code{noindex}, true when the response's @code{X-Robots-Tag} says not to index
the page, because the crawler's sitemap decision reads one field and not two
spellings of it.  It never raises for a server: an error is a value the
crawler counts.

@var{limit}, when given, is the most body bytes araneola reads and sets
@code{truncated?} when the response had more, which is how a filter-list
refresh refuses an oversized list instead of reading without bound.

@example
(assq-ref (crawl-fetch \"https://example.org/\") 'status)
@result{} 200
@end example"
  (require-crawl-module 'crawl-fetch %araneola-http "fetch")
  (let* ((fetch (crawl-ref %araneola-http 'fetch-url))
         (arguments (append (list #:user-agent user-agent #:timeout timeout)
                            (if limit (list #:limit limit) '())))
         (result (apply fetch url arguments))
         (tag (assq-ref result 'robots-tag))
         (noindex (and tag
                    (crawl-ref %araneola-html 'noindex-content?)
                    ((crawl-ref %araneola-html 'noindex-content?) tag))))
    (append result (list (cons 'noindex (and noindex #t))))))

(define (crawl-html? content-type)
  "Return @code{#t} when @var{content-type} names an HTML document."
  (and %araneola-http content-type
    ((crawl-ref %araneola-http 'html-content-type?) content-type)
    #t))

(define* (crawl-robots url #:key
                       (user-agent %default-crawl-user-agent)
                       (timeout 30))
  "Return the robots.txt rules that apply to @var{user-agent} for @var{url}'s host.

The answer is araneola's rules alist: @code{allow}, @code{disallow} and
@code{crawl-delay}.  A site without a usable robots.txt answers the sibling's
documented policy rather than raising, so a crawl can say what it did.

@example
(assq-ref (crawl-robots \"https://example.org/\") 'crawl-delay)
@result{} 2
@end example"
  (require-crawl-module 'crawl-robots %araneola-robots "robots.txt")
  (let* ((fetch (crawl-ref %araneola-robots 'fetch-robots))
         (for (crawl-ref %araneola-robots 'robots-for))
         (robots (fetch url #:user-agent user-agent #:timeout timeout)))
    (for robots user-agent)))

(define (crawl-allowed? rules path)
  "Return @code{#t} when @var{path} is allowed by the robots.txt @var{rules}."
  (require-crawl-module 'crawl-allowed? %araneola-robots "robots.txt")
  ((crawl-ref %araneola-robots 'robots-allowed?) rules path))

(define (crawl-crawl-delay rules)
  "Return the @code{Crawl-delay} in @var{rules}, in seconds, or @code{#f}."
  (require-crawl-module 'crawl-crawl-delay %araneola-robots "robots.txt")
  ((crawl-ref %araneola-robots 'robots-crawl-delay) rules))

(define* (crawl-robots-sitemaps url #:key
                                (user-agent %default-crawl-user-agent)
                                (timeout 30))
  "Return the sitemap URLs @var{url}'s robots.txt names, in order.

The answer is the @code{Sitemap} lines of the site's robots.txt, as the file wrote
them: a site may name several, an index among them, and the order is the file's
because that is the order the site published.  A site with no robots.txt, a
robots.txt that names no sitemap, and a robots.txt that could not be read all
answer the empty list rather than raising -- the same policy
@code{crawl-robots} applies to the rules -- so a caller can say \"this site
publishes no sitemap\" without catching anything.

Nothing but robots.txt is fetched: this is the first of the two reads a sitemap
job makes, and the documents it names are the caller's next question.

@example
(crawl-robots-sitemaps \"https://example.org/\")
@result{} (\"https://example.org/sitemap.xml\")
@end example"
  (require-crawl-module 'crawl-robots-sitemaps %araneola-robots "robots.txt")
  (let* ((fetch (crawl-ref %araneola-robots 'fetch-robots))
         (sitemaps (crawl-ref %araneola-robots 'robots-sitemaps))
         (robots (fetch url #:user-agent user-agent #:timeout timeout)))
    (or (sitemaps robots) '())))

;; The text of an SXML node, with the attributes skipped and the words joined by
;; one space.  A title element may carry nested elements, so this walks instead of
;; taking the second element; a document too broken to parse has no title and the
;; crawler falls back to the URL.
(define (sxml-tag? tree tag)
  (and (pair? tree) (eq? (car tree) tag)))

(define (sxml-find tree tag)
  (cond
    [(sxml-tag? tree tag) tree]
    [(pair? tree) (any (lambda (child) (sxml-find child tag)) (cdr tree))]
    [else #f]))

(define (sxml-text tree)
  (cond
    [(string? tree) tree]
    [(and (pair? tree) (eq? (car tree) '@)) ""]
    [(pair? tree)
     (string-join (filter (lambda (part) (not (string-null? part)))
                          (map sxml-text (cdr tree)))
                  " ")]
    [else ""]))

(define (html-title html)
  (let* ((sxml (and %araneola-html
                 (false-if-exception
                  ((crawl-ref %araneola-html 'html->sxml-safe) html))))
         (node (and sxml (or (sxml-find sxml 'title)
                           (sxml-find sxml 'h1))))
         (text (and node (string-join (string-tokenize (sxml-text node)) " "))))
    (if (and text (not (string-null? text))) text "")))

(define* (crawl-analyze url html #:key (subdomains? #f))
  "Return what a crawl wants from @var{html}, the document served at @var{url}.

The answer is an alist of @code{links} (absolute URLs to follow), @code{title}
(the document's title, else its first heading, else the empty string),
@code{noindex} and @code{canonical}.  Links and the canonical hint stay on the
seed's site; the sibling does that comparison, so a link to
@code{example.com.evil.test} is not mistaken for one on @code{example.com}.

@example
(assq-ref (crawl-analyze \"https://example.org/\" html) 'title)
@result{} \"Example\"
@end example"
  (require-crawl-module 'crawl-analyze %araneola-html "HTML")
  (let ((analysis
         ((crawl-ref %araneola-html 'page-analysis)
          #:url url #:html html #:allow-subdomains? subdomains?)))
    (list (cons 'links (or (assq-ref analysis 'links) '()))
          (cons 'title (html-title html))
          (cons 'noindex (and (assq-ref analysis 'noindex) #t))
          (cons 'canonical (assq-ref analysis 'canonical)))))

(define* (crawl-in-scope? seed url #:key (subdomains? #f))
  "Return @code{#t} when @var{url} is a crawlable page on @var{seed}'s site.

With @var{subdomains?} a host below the seed's host also matches; a host that
merely starts with the seed's host never does.  The scheme and effective port
have to agree too, because @code{http://example.org/} and
@code{https://example.org/} are two origins a politeness budget cannot share."
  (require-crawl-module 'crawl-in-scope? %araneola-url "URL")
  (and ((crawl-ref %araneola-url 'is-interesting-url?)
        #:parent-domain seed #:url url #:allow-subdomains? subdomains?)
    #t))

(define* (crawl-sitemap-open path #:key (split? #f) (base-url #f))
  "Open a sitemap writer at @var{path} and return it.

With @var{split?} a large crawl is spread over numbered files and @var{path} is
the index; without it the crawl is one file.  The writer streams into a
@code{.tmp} file, so a cancelled crawl still publishes either the old sitemap or
the finished prefix, never a half-written XML document."
  (require-crawl-module 'crawl-sitemap-open %araneola-sitemap "sitemap")
  ((crawl-ref %araneola-sitemap 'open-sitemap-writer)
   #:path path #:split? split? #:base-url base-url))

(define* (crawl-sitemap-add! writer url #:optional lastmod)
  "Append @var{url} to @var{writer}, and return @code{#t} when it was written."
  (require-crawl-module 'crawl-sitemap-add! %araneola-sitemap "sitemap")
  ((crawl-ref %araneola-sitemap 'sitemap-add!) writer url lastmod))

(define (crawl-sitemap-finish! writer)
  "Close @var{writer}, publish its files, and return the document's path."
  (require-crawl-module 'crawl-sitemap-finish! %araneola-sitemap "sitemap")
  ((crawl-ref %araneola-sitemap 'sitemap-finish!) writer))

(define (crawl-sitemap-count writer)
  "Return how many URLs @var{writer} has written."
  (require-crawl-module 'crawl-sitemap-count %araneola-sitemap "sitemap")
  ((crawl-ref %araneola-sitemap 'sitemap-count) writer))

(define (crawl-sleep seconds)
  "Wait @var{seconds}, a real number of seconds, before the next request."
  (when (and seconds (> seconds 0))
    (usleep (inexact->exact (round (* seconds 1000000))))))
