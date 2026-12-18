;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A site's sitemap read before its crawl: robots.txt names the sitemaps, a
;; sitemap names the pages, and the pages become the outline a crawl of the same
;; site would have written (README.md, the event loop and the roadmap, task M6-07).
;;
;; *The child reads, the core reads the file.*  Reading a site's sitemap is a
;; job like a crawl: the child process the host owns (invariant 14) reads
;; robots.txt and the sitemaps, and never fetches a page -- not the seed, not a
;; page a sitemap names, nothing that a browser would render.  This module is the
;; part inside that child.  The core only reads the outline the child writes: the
;; same `anansi-outline' tree `(anansi crawl)' produces and
;; `(anansi outline-file)' stores, so opening a site whose sitemap was read costs
;; the core one file.  No browser page is created and no frame loop is touched by
;; anything here; the outline is data the moment it is written.
;;
;; *A sitemap is a list of URLs, not a crawl.*  A `urlset' names pages; a
;; `sitemapindex' names other sitemaps.  Only one level of an index is followed,
;; because a chain of indexes is not a sitemap any more -- it is a crawl with the
;; politeness rules left out -- and because the document count is the only thing
;; that bounds a server that answers with itself.  Sixteen documents and the
;; caller's URL budget are the bounds, and both are named below.
;;
;; *Why a parser of our own.*  The pinned araneola writes sitemaps; it does not
;; read them, and `xml->sxml' from `(sxml simple)' already reads XML in this
;; tree.  A document that is not XML, a root that is neither a urlset nor a
;; sitemapindex, and a document with no location in it are `#f' rather than an
;; exception: a sitemap a site published badly is a site to crawl, not a reason
;; for the child to die.  A site with no sitemap at all is `#f' too, and the
;; caller falls back to the crawl it would have run anyway.
;;
;; *Namespaces.*  The sitemap schema puts every element in
;; `http://www.sitemaps.org/schemas/sitemap/0.9', and SSAX spells a namespaced
;; element as one symbol -- the URI, a colon and the local name.  So tags are
;; matched by the local name after the last colon, and a document written without
;; a namespace reads the same as one with it.
;;
;; *What it never does.*  No network of its own: the only I/O is behind
;; `sitemaps-of' and `fetch', which default to the wrapper's calls and are
;; injected by every test, so the module reaches a socket only through a function
;; its caller chose.  A fetch that raises is not swallowed either -- without the
;; pinned araneola that sentence is the truth, and reporting \"no sitemap\" would
;; hide it.

(define-module (anansi sitemap)
  #:declarative? #t
  #:use-module (anansi internal araneola)
  #:use-module (anansi tree)
  #:use-module (sxml simple)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:export (sitemap-document
            sitemap-document?
            sitemap-document-kind
            sitemap-document-locations
            sitemap-urls
            sitemap-outline
            sitemap-result?
            sitemap-result-outline
            sitemap-result-count))

;; The two kinds of sitemap document, and the element that names one location in
;; both of them: a urlset's `loc' is a page, an index's `loc' is another sitemap.
(define %kinds
  '(urlset sitemapindex))

(define %location-element
  'loc)

;; How many documents one reading fetches.  A site names its sitemaps in
;; robots.txt, an index names more of them, and that is the whole of a sitemap
;; reading; sixteen is the number of a large site's parts and small enough that a
;; server answering with a new index every time is bounded whatever the URL
;; budget says.
(define %max-documents
  16)

(define %default-max-urls
  1000)

(define %default-timeout
  30)

;; The same name a crawl sends, spelled here rather than reached through the
;; wrapper: `(anansi internal araneola)' exports the calls, not the constant, and
;; `(anansi crawl)' keeps its own copy for the same reason.
(define %default-user-agent
  "Anansi (+https://github.com/jjba23/anansi)")

(define (refuse procedure message . arguments)
  (apply scm-error 'sitemap-error procedure message arguments (list #f)))

(define (check-url procedure url)
  (unless (and (string? url) (not (string-null? url)))
    (refuse procedure "a site URL is a non-empty string, not ~s" url))
  url)

(define (check-count procedure name value)
  (unless (and (integer? value) (>= value 0))
    (refuse procedure "~a is a whole number, not ~s" name value))
  value)

;; ====== One parsed document ======

;; A sitemap document as the rest of the module reads it: which of the two kinds
;; it is, and the locations inside it in document order.  Nothing else about the
;; XML is kept -- a `lastmod', a `changefreq' and a `priority' are a search
;; engine's hints, and an outline node is a page and where it was found.
;;
;; The record's own accessors carry a `%' so that no export is an undocumented
;; procedure generated by `define-record-type'.
(define-record-type <sitemap-document>
  (%make-sitemap-document kind locations)
  %sitemap-document?
  (kind %document-kind)
  (locations %document-locations))

(define (sitemap-document? value)
  "Return @code{#t} when @var{value} is a parsed sitemap document."
  (%sitemap-document? value))

(define (check-document procedure value)
  (unless (sitemap-document? value)
    (refuse procedure "a parsed sitemap document is needed here, not ~s" value))
  value)

;; The local name of an SXML tag: SSAX writes a namespaced element as one symbol,
;; so `http://www.sitemaps.org/schemas/sitemap/0.9:loc' is `loc' here.  A value
;; that is not a symbol is `#f', which no element name compares equal to.
(define (local-name tag)
  (and (symbol? tag)
    (let* ((name (symbol->string tag))
           (colon (string-rindex name #\:)))
      (string->symbol (if colon (substring name (+ colon 1)) name)))))

;; An element is a pair whose car is a tag symbol; SSAX's own markers are the
;; symbols that begin with `*' (`*TOP*', `*COMMENT*', `*PI*') and the attribute
;; list is the symbol `@', so neither is descended into.
(define (element? value)
  (and (pair? value)
    (symbol? (car value))
    (let ((name (symbol->string (car value))))
      (and (not (string-null? name))
        (not (eqv? (string-ref name 0) #\*))
        (not (eq? (car value) '@))))))

;; The element children of TREE, in document order: the text between them is not
;; an element and an attribute list is not one either.
(define (element-children tree)
  (if (pair? tree) (filter element? (cdr tree)) '()))

;; The document's root element.  `xml->sxml' answers one `*TOP*' node holding the
;; comments, the processing instructions and the root, so the root is the first
;; element below it; a parser that answered the root (or something else) is read
;; as the node itself.
(define (root-element sxml)
  (let ((children (if (and (pair? sxml) (eq? (car sxml) '*TOP*))
                    (cdr sxml)
                    (list sxml))))
    (find element? children)))

;; The text of an element and everything below it.  A location is the element's
;; text, so a `loc' holding a child element still reads its words; an attribute
;; list contributes nothing, which is why it is skipped rather than joined.
(define (text-of tree)
  (cond
    [(string? tree) tree]
    [(and (pair? tree) (eq? (car tree) '@)) ""]
    [(pair? tree) (string-concatenate (map text-of (cdr tree)))]
    [else ""]))

;; One `loc' element's location, or `#f'.  The text is trimmed, because the
;; schema allows whitespace around it, and an empty `loc' is not a location: an
;; empty string is not a URL a reader could offer.
(define (location-of element)
  (let ((text (string-trim (text-of element))))
    (and (not (string-null? text)) text)))

;; Every location below TREE, in document order.  A `loc' element is not
;; descended into -- its content is its location and not a place another `loc'
;; could be -- and every other element is, which is what reaches the urls inside a
;; urlset and the sitemap entries inside an index.
(define (locations-in tree)
  (cond
    [(not (and (pair? tree) (symbol? (car tree)))) '()]
    [(eq? (local-name (car tree)) %location-element)
     (let ((location (location-of tree)))
       (if location (list location) '()))]
    [else (append-map locations-in (element-children tree))]))

(define (sitemap-document text)
  "Return @var{text} parsed as a sitemap document, or @code{#f}.

The answer is a record whose kind is @code{urlset} or @code{sitemapindex} and
whose locations are the @code{loc} elements' text, in document order and
namespace-insensitive: the schema's namespace is spelled into the tag names by
the parser and matches by its local name.

@code{#f} -- never an exception -- when @var{text} is not XML, when the root is
neither of the two kinds, and when the document holds no location at all: a
sitemap that names nothing and a page that is not a sitemap are the same answer
to the caller, which is that there is nothing here to read.

@example
(sitemap-document-kind
 (sitemap-document \"<urlset><url><loc>x</loc></url></urlset>\"))
@result{} urlset
@end example"
  (and (string? text)
    (false-if-exception
     (let* ((sxml (xml->sxml text #:trim-whitespace? #t))
            (root (root-element sxml))
            (kind (and root (local-name (car root)))))
       (and (memq kind %kinds)
         (let ((locations (locations-in root)))
           (and (pair? locations)
             (%make-sitemap-document kind locations))))))))

(define (sitemap-document-kind document)
  "Return @var{document}'s kind: @code{urlset} or @code{sitemapindex}.

The kind is what says whether a location is a page or another sitemap document,
which is the one decision the reader makes about a document it parsed.

@example
(sitemap-document-kind document)
@result{} sitemapindex
@end example"
  (check-document 'sitemap-document-kind document)
  (%document-kind document))

(define (sitemap-document-locations document)
  "Return @var{document}'s locations, as strings, in document order.

A urlset's locations are page URLs and an index's are sitemap URLs; the record
does not decide which, because it is the same element.  The list and its strings
are copies, so a caller may change what it got without changing the document.

@example
(sitemap-document-locations document)
@result{} (\"https://example.org/\" \"https://example.org/about\")
@end example"
  (check-document 'sitemap-document-locations document)
  (map string-copy (%document-locations document)))

;; ====== Reading a site's sitemaps ======

;; The response's document text, or `#f'.  A fetch answers the wrapper's alist; a
;; document that errored, that has no body, and whose body is not a string is not
;; something to parse, and asking the parser anyway would be a second way to say
;; what the response already said.
(define (response-text response)
  (and (pair? response)
    (not (assq-ref response 'error))
    (let ((body (assq-ref response 'body)))
      (and (string? body) (not (string-null? body)) body))))

;; The fallbacks a real reading uses.  They are built per call so that the user
;; agent and the timeout the caller named travel with every document, and they
;; are only built when the caller injected nothing.
(define (default-sitemaps-of user-agent timeout)
  (lambda (url)
    (crawl-robots-sitemaps url #:user-agent user-agent #:timeout timeout)))

(define (default-fetch user-agent timeout)
  (lambda (url) (crawl-fetch url #:user-agent user-agent #:timeout timeout)))

(define* (sitemap-urls url #:key
                       (max-urls %default-max-urls)
                       (timeout %default-timeout)
                       (user-agent %default-user-agent)
                       (sitemaps-of #f)
                       (fetch #f))
  "Return the canonical page URLs @var{url}'s sitemaps name, in document order.

The reading is: robots.txt names the sitemaps (@var{sitemaps-of}), each document
is fetched (@var{fetch}) and parsed, a urlset contributes its locations, and a
sitemapindex contributes its children -- fetched one level down and no further.
At most sixteen documents are fetched, so a server that answers an index with
itself is bounded; a document that errors, has no body or does not parse is
skipped rather than fatal; and the answer is deduped and in document order, so a
page an index lists twice is offered once and an index's first part comes before
its second.

Every location is canonicalised with the wrapper's @code{canonical-url} and a
location that is not an http or https URL is dropped, because it is not a page
this browser could load.  @var{max-urls} bounds how many URLs are offered, with
zero meaning no bound, and the reading stops as soon as the budget is met rather
than fetching documents nobody would be offered.

A page is never fetched: the only URLs @var{fetch} sees are sitemap documents.
The defaults are the pinned araneola's, so a real run needs no arguments, and a
test injects both and reaches no network.

@example
(sitemap-urls \"https://example.org/\")
@result{} (\"https://example.org/\" \"https://example.org/about\")
@end example"
  (check-url 'sitemap-urls url)
  (check-count 'sitemap-urls "the URL limit" max-urls)
  (let* ((fetch (or fetch (default-fetch user-agent timeout)))
         (sitemaps-of (or sitemaps-of (default-sitemaps-of user-agent timeout)))
         (budget %max-documents)
         (seen (make-hash-table))
         (offered 0)
         (urls '()))
    (define (full?)
      (and (> max-urls 0) (>= offered max-urls)))
    (define (offer! location)
      (unless (full?)
        (let ((canonical (canonical-url location)))
          (when (and canonical (not (hash-ref seen canonical)))
            (hash-set! seen canonical #t)
            (set! offered (+ offered 1))
            (set! urls (cons canonical urls))))))
    ;; An index's children are the next documents, but only from the sitemap
    ;; robots.txt named: a child of a child is refused here, before it costs a
    ;; fetch, which is what \"one level\" means in code.
    (define (children-of parsed level)
      (if (= level 0)
        (map (lambda (child) (cons child 1))
             (sitemap-document-locations parsed))
        '()))
    (let loop ((pending (map (lambda (document) (cons document 0))
                             (or (sitemaps-of url) '()))))
      (cond
        [(or (null? pending) (full?) (<= budget 0)) (reverse urls)]
        [else
          (let* ((entry (car pending))
                 (document (car entry))
                 (level (cdr entry)))
            (set! budget (- budget 1))
            (let ((parsed (sitemap-document
                           (or (response-text (fetch document)) ""))))
              (cond
                [(not parsed) (loop (cdr pending))]
                [(eq? (sitemap-document-kind parsed) 'urlset)
                 (for-each offer! (sitemap-document-locations parsed))
                 (loop (cdr pending))]
                [else (loop (append (cdr pending) (children-of parsed level)))])))]))))

;; ====== The outline a reading leaves ======

;; What a reading answers once it has an outline: the tree, already the kind
;; `(anansi outline-file)' writes, and how many pages it holds.  The count is the
;; number of children rather than `tree-node-count', because a report about a
;; site's sitemap counts pages.
(define-record-type <sitemap-result>
  (%make-sitemap-result outline count)
  %sitemap-result?
  (outline %result-outline)
  (count %result-count))

(define (sitemap-result? value)
  "Return @code{#t} when @var{value} is a sitemap reading's result."
  (%sitemap-result? value))

(define (check-result procedure value)
  (unless (sitemap-result? value)
    (refuse procedure "a sitemap result is needed here, not ~s" value))
  value)

(define* (sitemap-outline url #:key
                          (max-urls %default-max-urls)
                          (timeout %default-timeout)
                          (user-agent %default-user-agent)
                          (sitemaps-of #f)
                          (fetch #f))
  "Return @var{url}'s sitemap as an @code{anansi-outline} tree, or @code{#f}.

The tree is the one a crawl of the same site writes, built with `(anansi tree)':
a root node for the seed carrying @code{url}, @code{title}, @code{depth 0},
@code{discovered-from #f} and @code{source \"sitemap\"}, and one child per URL the
sitemaps name, carrying @code{url}, @code{title} (the URL itself, because a
sitemap has no title), @code{depth 1} and @code{discovered-from} the seed.  The
root's title is the seed's host, or the seed itself when it has no host, because
that is what a person calls the site.

@code{#f} when the site publishes no sitemap and when its sitemaps name no URL:
the two are the same answer to the caller, which is that there is no outline here
and the crawl it would have read one from is the fallback.  The keywords are
@code{sitemap-urls}'s, passed straight through, so a test injects the network and
a real run reaches for the pinned araneola.

@example
(sitemap-result-count (sitemap-outline \"https://example.org/\"))
@result{} 42
@end example"
  (check-url 'sitemap-outline url)
  (check-count 'sitemap-outline "the URL limit" max-urls)
  (let ((locations (sitemap-urls url #:max-urls max-urls
                                 #:timeout timeout
                                 #:user-agent user-agent
                                 #:sitemaps-of sitemaps-of
                                 #:fetch fetch)))
    (and (pair? locations)
      (let* ((seed (or (canonical-url url) url))
             (outline (make-tree #:kind 'anansi-outline))
             (root (tree-add! outline #f
                              (list (cons 'url seed)
                                    (cons 'title (or (url-host seed) seed))
                                    (cons 'depth 0)
                                    (cons 'discovered-from #f)
                                    (cons 'source "sitemap")))))
        (for-each
         (lambda (location)
           (tree-add! outline (tree-node-id root)
                      (list (cons 'url location)
                            (cons 'title location)
                            (cons 'depth 1)
                            (cons 'discovered-from seed))))
         locations)
        (%make-sitemap-result outline (length locations))))))

(define (sitemap-result-outline result)
  "Return @var{result}'s outline, an @code{anansi-outline} tree.

The tree is the one `(anansi outline-file)' writes and reads, so the child's
outline and a crawl's are the same file shape and the core reads either with one
reader.  It is the tree itself and not a copy: a caller that renders rows reads
its nodes.

@example
(tree-node-count (sitemap-result-outline result))
@result{} 43
@end example"
  (check-result 'sitemap-result-outline result)
  (%result-outline result))

(define (sitemap-result-count result)
  "Return how many page URLs @var{result}'s outline holds.

The count excludes the root, because the root is the site and not one of its
pages.

@example
(sitemap-result-count result)
@result{} 42
@end example"
  (check-result 'sitemap-result-count result)
  (%result-count result))
