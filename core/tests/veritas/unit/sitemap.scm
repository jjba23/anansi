;; anansi -- a site's sitemap read before its crawl, spec for `(anansi sitemap)'
;; (README.md, the event loop and the roadmap, task M6-07)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The fixture site is a table of documents in this file: every answer a reading
;; consumes -- what robots.txt names and what each sitemap document holds -- is a
;; value the test wrote, so the reading is proven without a port, a network or a
;; server a busy machine may have taken.  The fetch is the sibling's shape and
;; records every URL it was asked for, which is how the suite proves the one
;; promise a sitemap reading makes: it reads robots.txt and the sitemaps and never
;; fetches a page.
;;
;; The parsing suite is first, because a document that is not XML must be `#f'
;; rather than an exception: the child that reads a site's sitemap should be able
;; to say "there is no usable sitemap here" and let the crawl run.

(define-module (veritas unit sitemap)
  #:use-module (veritas veritas)
  #:use-module (anansi internal araneola)
  #:use-module (anansi sitemap)
  #:use-module (anansi tree)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; ====== Documents, written the way a site publishes them ======

(define %namespace
  "http://www.sitemaps.org/schemas/sitemap/0.9")

(define (urls-document locations)
  (string-append "<urlset xmlns=\"" %namespace "\">"
                 (apply string-append
                        (map (lambda (location)
                               (string-append "<url><loc>"
                                              location
                                              "</loc></url>"))
                             locations))
                 "</urlset>"))

(define (index-document locations)
  (string-append "<sitemapindex xmlns=\"" %namespace "\">"
                 (apply string-append
                        (map (lambda (location)
                               (string-append "<sitemap><loc>"
                                              location
                                              "</loc></sitemap>"))
                             locations))
                 "</sitemapindex>"))

;; ====== The fake site ======

(define seed "https://site.example/")
(define page-a "https://site.example/a")
(define page-b "https://site.example/b")
(define page-c "https://site.example/c")

(define sitemap-url "https://site.example/sitemap.xml")
(define index-url "https://site.example/sitemap-index.xml")
(define part-one "https://site.example/part-1.xml")
(define part-two "https://site.example/part-2.xml")
(define nested-index "https://site.example/nested.xml")
(define nested-part "https://site.example/nested-part.xml")
(define missing-document "https://site.example/missing.xml")

;; A site as the two questions a reading asks of it: what robots.txt names, and
;; what a document URL holds.  A URL the table does not hold answers the 404 an
;; absent document answers, so a test can leave one out on purpose.  The third
;; value is a thunk answering every URL the fetch was asked for, in the order it
;; was asked -- the evidence for "no page was fetched".
(define (fake-site documents sitemaps)
  (let* ((table (make-hash-table))
         (fetched '()))
    (for-each (lambda (entry) (hash-set! table (car entry) (cdr entry)))
              documents)
    (values
     (lambda (url)
       (set! fetched (cons url fetched))
       (let ((body (hash-ref table url)))
         (if body
           (list (cons 'url url)
                 (cons 'status 200)
                 (cons 'body body)
                 (cons 'content-type "application/xml")
                 (cons 'error #f))
           (list (cons 'url url)
                 (cons 'status 404)
                 (cons 'body #f)
                 (cons 'content-type #f)
                 (cons 'error 'http-error)))))
     (lambda (url) sitemaps)
     (lambda () (reverse fetched)))))

;; A site whose index names two parts and one document that is not there, plus a
;; nested index neither of whose children may be read: an index is followed one
;; level, and no further.
(define index-site
  (list (cons index-url
              (index-document (list part-one part-two missing-document nested-index)))
        (cons part-one (urls-document (list page-a page-b)))
        (cons part-two (urls-document (list page-b page-c)))
        (cons nested-index (index-document (list nested-part)))
        (cons nested-part (urls-document (list "https://site.example/nested-page")))))

;; ====== The parsing suite ======

(define parsing-suite
  (suite "a sitemap document is parsed, or refused by answering #f"
    (test "a urlset answers its kind and both locations, in document order"
      (let ((document (sitemap-document (urls-document (list page-a page-b)))))
        (assert-true (sitemap-document? document)
          #:name "a urlset is a sitemap document")
        (assert-equal #:expect 'urlset
          #:got (sitemap-document-kind document)
          #:name "the kind is urlset")
        (assert-equal #:expect (list page-a page-b)
          #:got (sitemap-document-locations document)
          #:name "both loc elements are locations, in the order the file wrote them"))
      (let ((document (sitemap-document
                       (string-append "<urlset><url><loc>" page-a
                                      "</loc></url><url><loc>" page-b
                                      "</loc></url></urlset>"))))
        (assert-equal #:expect (list page-a page-b)
          #:got (sitemap-document-locations document)
          #:name "a document with no namespace reads the same as one with it")))

    (test "a sitemapindex answers its kind and its child sitemaps"
      (let ((document (sitemap-document (index-document (list part-one part-two)))))
        (assert-equal #:expect 'sitemapindex
          #:got (sitemap-document-kind document)
          #:name "the kind is sitemapindex")
        (assert-equal #:expect (list part-one part-two)
          #:got (sitemap-document-locations document)
          #:name "an index's locations are the sitemaps it names")))

    (test "malformed, empty and wrongly-rooted documents answer #f and do not raise"
      (for-each
       (lambda (text)
         (assert-equal #:expect #f
           #:got (catch #t
                        (lambda () (sitemap-document text))
                        (lambda arguments 'raised))
           #:name (string-append "no exception, and #f, for "
                                 (if (string-null? text) "an empty string" text))))
       (list ""
             "   "
             "not xml"
             "<urlset>"
             "<urlset><url><loc>https://site.example/a</loc>"
             "<html><body><loc>https://site.example/a</loc></body></html>"
             "<urlset></urlset>"
             "<urlset><url></url></urlset>"
             "<urlset><url><loc>  </loc></url></urlset>")))

    (test "a document that is not a string is #f, not an error"
      (assert-equal #:expect #f
        #:got (catch #t
                     (lambda () (sitemap-document #f))
                     (lambda arguments 'raised))
        #:name "a fetch with no body is a document with no answer"))))

;; ====== The reading suite ======

(define reading-suite
  (suite "a site's sitemaps become canonical URLs without fetching a page"
    (test "an index is followed one level, and its pages come out deduped"
      (call-with-values
        (lambda () (fake-site index-site (list index-url)))
        (lambda (fetch sitemaps-of fetched)
          (let ((urls (sitemap-urls seed #:sitemaps-of sitemaps-of #:fetch fetch)))
            (assert-equal #:expect (list page-a page-b page-c)
              #:got urls
              #:name "part one then part two, and b once although both list it")
            (assert-equal #:expect (list index-url part-one part-two missing-document
                                         nested-index)
              #:got (fetched)
              #:name (string-append
                      "the index, both parts, the document that is not there, "
                      "and the nested index itself"))
            (assert-true (not (member nested-part (fetched)))
              #:name "a child of a child is not fetched: an index is one level")
            (assert-true (not (any (lambda (url)
                                     (member url (list page-a page-b page-c)))
                                   (fetched)))
              #:name "no page URL was fetched")))))

    (test "the document budget bounds an index that names more sitemaps than that"
      ;; Twenty parts, each naming one page: the index counts as a document, so
      ;; fifteen parts are read and the reading stops there.
      (let* ((numbered (iota 20 1))
             (parts (map (lambda (number)
                           (string-append "https://site.example/many-"
                                          (number->string number)
                                          ".xml"))
                         numbered))
             (documents
              (cons (cons index-url (index-document parts))
                    (map (lambda (number part)
                           (cons part
                                 (urls-document
                                  (list (string-append "https://site.example/page-"
                                                       (number->string number))))))
                         numbered
                         parts))))
        (call-with-values
          (lambda () (fake-site documents (list index-url)))
          (lambda (fetch sitemaps-of fetched)
            (let ((locations (sitemap-urls seed #:sitemaps-of sitemaps-of
                                           #:fetch fetch)))
              (assert-equal #:expect 15
                #:got (length locations)
                #:name "fifteen parts are read, because the index is a document too")
              (assert-equal #:expect 16
                #:got (length (fetched))
                #:name "sixteen documents were fetched and the reading stopped"))))))

    (test "robots.txt that names no Sitemap reads nothing and answers empty"
      (call-with-values
        (lambda () (fake-site index-site '()))
        (lambda (fetch sitemaps-of fetched)
          (assert-equal #:expect '()
            #:got (sitemap-urls seed #:sitemaps-of sitemaps-of #:fetch fetch)
            #:name "no sitemap is no URL")
          (assert-equal #:expect #f
            #:got (sitemap-outline seed #:sitemaps-of sitemaps-of #:fetch fetch)
            #:name "and no outline, so the caller crawls instead")
          (assert-equal #:expect '()
            #:got (fetched)
            #:name "nothing was fetched at all"))))

    (test "max-urls bounds the URLs a reading offers"
      (call-with-values
        (lambda ()
          (fake-site (list (cons index-url
                                 (index-document (list part-one part-two)))
                           (cons part-one (urls-document (list page-a page-b)))
                           (cons part-two (urls-document (list page-c))))
                     (list index-url)))
        (lambda (fetch sitemaps-of fetched)
          (assert-equal #:expect (list page-a page-b)
            #:got (sitemap-urls seed #:max-urls 2
                                #:sitemaps-of sitemaps-of #:fetch fetch)
            #:name "two URLs are offered, in document order")
          (assert-equal #:expect 2
            #:got (length (sitemap-urls seed #:max-urls 2
                                        #:sitemaps-of sitemaps-of #:fetch fetch))
            #:name "and never a third"))))

    (test "a site with no sitemap has no outline, so the crawl is the fallback"
      ;; The fixture site is a site with pages; what it does not have is a
      ;; sitemap, which is the answer this suite proves.  The fallback to the
      ;; crawl is wired by the job, not here.
      (call-with-values
        (lambda () (fake-site (list (cons page-a (urls-document '()))) '()))
        (lambda (fetch sitemaps-of fetched)
          (assert-equal #:expect #f
            #:got (sitemap-outline seed #:sitemaps-of sitemaps-of #:fetch fetch)
            #:name "no sitemap is no outline"))))

    (test "a sitemap is read and no page is ever fetched"
      (call-with-values
        (lambda ()
          (fake-site (list (cons sitemap-url (urls-document (list page-a page-b))))
                     (list sitemap-url)))
        (lambda (fetch sitemaps-of fetched)
          (let ((result (sitemap-outline seed #:sitemaps-of sitemaps-of
                                         #:fetch fetch)))
            (assert-equal #:expect (list sitemap-url)
              #:got (fetched)
              #:name "the fetched URL list is exactly the sitemap document")
            (assert-true (not (any (lambda (url)
                                     (member url (list page-a page-b)))
                                   (fetched)))
              #:name "and holds no page URL, so no page was read")
            (assert-equal #:expect 2
              #:got (sitemap-result-count result)
              #:name "the outline names the two pages the sitemap listed")
            (let* ((outline (sitemap-result-outline result))
                   (root (car (tree-roots outline))))
              (assert-equal #:expect 3
                #:got (tree-node-count outline)
                #:name "the root and its two children, and nothing else")
              (assert-equal #:expect 'anansi-outline
                #:got (tree-kind outline)
                #:name "the outline is the kind an outline file stores")
              (assert-equal #:expect "sitemap"
                #:got (tree-node-field root 'source)
                #:name "the root says the outline came from a sitemap")
              (assert-equal #:expect seed
                #:got (tree-node-field root 'url)
                #:name "the root is the seed")
              (assert-equal #:expect "site.example"
                #:got (tree-node-field root 'title)
                #:name "the root's title is the site's host")
              (assert-equal #:expect 0
                #:got (tree-node-field root 'depth)
                #:name "the root is depth zero")
              (assert-equal #:expect #f
                #:got (tree-node-field root 'discovered-from)
                #:name "and no page discovered it")
              (assert-equal #:expect (list page-a page-b)
                #:got (map (lambda (node) (tree-node-field node 'url))
                           (tree-children outline (tree-node-id root)))
                #:name "the children are the sitemap's URLs, in its order")
              (assert-equal #:expect (list 1 1)
                #:got (map (lambda (node) (tree-node-field node 'depth))
                           (tree-children outline (tree-node-id root)))
                #:name "each child is one link from the root")
              (assert-equal #:expect (list seed seed)
                #:got (map (lambda (node)
                             (tree-node-field node 'discovered-from))
                           (tree-children outline (tree-node-id root)))
                #:name "and names the seed as the place it was found"))))))))

;; ====== The wrapper the reading asks for its sitemaps ======

;; `crawl-robots-sitemaps' is the sibling's `fetch-robots' and `robots-sitemaps',
;; and the one thing this suite can prove about it without a network is that the
;; delegation is wired: a value robots.txt can never be read for -- a string that
;; names no host -- comes back as the empty list the wrapper promises, not as an
;; exception.  A machine without the pinned araneola skips by name, because then
;; the wrapper refuses by design.
(define wrapper-suite
  (suite "robots.txt names a site's sitemaps, through the wrapper"
    (test "sitemap URLs come from robots.txt, and a site with none is empty"
      (if (araneola-crawl-available?)
        (assert-equal #:expect '()
          #:got (crawl-robots-sitemaps "not a url")
          #:name "a site whose robots.txt cannot be named has no sitemap")
        (begin
          (display "sitemap wrapper: skip -- the pinned araneola is not on the load path\n")
          (assert-true #t #:name "the wrapper check is skipped by name"))))))

(define (spec)
  (veritas-run parsing-suite reading-suite wrapper-suite))
