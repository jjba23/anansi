;; anansi -- one site as an outline, spec for `(anansi crawl)' and
;; `(anansi outline-file)' (README.md, the roadmap, task M6-06)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The fixture site is a table in this file: every answer a crawl reads --
;; robots.txt, a page's title, its links, its noindex and canonical hints -- is a
;; value the test wrote, so the walk's policy is proven without a port, a network
;; or a server that a busy machine may have taken.  The one thing the test does
;; not invent is the sitemap writer: it is araneola's, and the sitemap test prints
;; a named skip when the pinned sibling is not on the load path.
;;
;; The last suite is the file: an outline written, read and compared with its
;; digest, then corrupted on purpose.  A crawl that ends in a file nobody can read
;; would be a crawl that did not finish.

(define-module (veritas unit crawl)
  #:use-module (veritas veritas)
  #:use-module (anansi crawl)
  #:use-module (anansi internal araneola)
  #:use-module (anansi outline-file)
  #:use-module (anansi tree)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; The environment's temporary directory when it names one, else /tmp.
(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

;; A directory nothing else is using, removed with everything in it afterwards.
;; Cleanup is a `catch', not a `dynamic-wind': Veritas runs suite children as
;; fibers, and a fiber suspends by unwinding.
(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-crawl-"
                             (symbol->string (gensym "crawl-"))
                             "-"
                             (number->string (getpid)))))
    (mkdir path)
    (define (cleanup)
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (let ((entry (string-append path "/" name)))
                      (when (file-exists? entry) (delete-file entry)))))
                (scandir path))
      (catch #t (lambda () (rmdir path)) (lambda arguments #t)))
    (catch #t
           (lambda ()
             ;; A thunk that answers with several values (run-crawl does) must
             ;; keep them: bind only the first and the consumer gets one value.
             (call-with-values
               (lambda () (thunk path))
               (lambda results
                 (cleanup)
                 (apply values results))))
           (lambda (key . arguments)
             (cleanup)
             (apply throw key arguments)))))

;; ====== The fake site ======

(define* (page url title links #:key noindex canonical)
  (list (cons 'url url) (cons 'title title) (cons 'links links)
        (cons 'noindex noindex) (cons 'canonical canonical)))

(define (site-table pages)
  (let ((table (make-hash-table)))
    (for-each (lambda (entry) (hash-set! table (assq-ref entry 'url) entry))
              pages)
    table))

(define* (response url #:key (status 200) (type "text/html") (error #f)
                   (redirects 0) (noindex #f) (last-modified #f))
  (list (cons 'url url)
        (cons 'status status)
        (cons 'body (and (= status 200) "<html></html>"))
        (cons 'content-type (and (= status 200) type))
        (cons 'last-modified last-modified)
        (cons 'robots-tag #f)
        (cons 'redirects redirects)
        (cons 'error error)
        (cons 'noindex noindex)))

(define (fake-robots)
  (lambda (url)
    (list (cons 'allow '("/"))
          (cons 'disallow '("/private"))
          (cons 'crawl-delay 0))))

(define (fake-allowed? rules path)
  (let ((disallow (or (assq-ref rules 'disallow) '())))
    (not (any (lambda (prefix) (string-prefix? prefix path)) disallow))))

(define (fake-delay-of rules)
  (or (assq-ref rules 'crawl-delay) 0))

(define (fake-html? type)
  (and (string? type)
    (or (string-prefix? "text/html" type)
      (string-prefix? "application/xhtml+xml" type))))

(define (fake-analyze table)
  (lambda (url html)
    (let ((entry (hash-ref table url)))
      (if entry
        (list (cons 'links (assq-ref entry 'links))
              (cons 'title (assq-ref entry 'title))
              (cons 'noindex (assq-ref entry 'noindex))
              (cons 'canonical (assq-ref entry 'canonical)))
        (list (cons 'links '()) (cons 'title "")
              (cons 'noindex #f) (cons 'canonical #f))))))

;; One crawl and the evidence it left: the result, the pages it asked for, the
;; waits and the progress reports.  CANCEL-AFTER stops the walk after that many
;; fetches, which is how the cancellation test drives a clean mid-run stop.
(define* (run-crawl site seed #:key (max-urls 100) (max-depth #f) (delay 0)
                    (include '()) (exclude '()) (robots? #t) (sitemap #f)
                    (source #f) (cancel-after #f))
  (let* ((table (site-table site))
         (calls '())
         (sleeps '())
         (reports '())
         (fetches 0)
         (fetch (lambda (url)
                  (set! fetches (+ fetches 1))
                  (set! calls (cons url calls))
                  (if (hash-ref table url)
                    (response url)
                    (response url #:status 404 #:type #f #:error 'http-error))))
         (analyze (fake-analyze table))
         ;; SOURCE is passed only when the test names one, so the default the
         ;; crawl applies is the one a real run applies.
         (result (apply crawl-site
                        seed
                        (append
                         (list #:max-urls max-urls
                               #:max-depth max-depth
                               #:delay delay
                               #:include include
                               #:exclude exclude
                               #:robots? robots?
                               #:fetch fetch
                               #:robots (fake-robots)
                               #:analyze analyze
                               #:html? fake-html?
                               #:allowed? fake-allowed?
                               #:delay-of fake-delay-of
                               #:in-scope? (lambda (page) (same-site? seed page))
                               #:sleep (lambda (seconds)
                                         (set! sleeps (cons seconds sleeps)))
                               #:progress (lambda (fraction urls message)
                                            (set! reports
                                                  (cons (list fraction urls)
                                                        reports)))
                               #:sitemap sitemap
                               #:cancelled? (if cancel-after
                                              (lambda () (>= fetches cancel-after))
                                              (lambda () #f)))
                         (if source (list #:source source) '())))))
    (values result
            (reverse calls)
            (reverse sleeps)
            (reverse reports))))

(define (outline-nodes outline)
  (map (lambda (id) (tree-node outline id))
       (iota (tree-node-count outline) 1)))

(define (node-at outline url)
  (find (lambda (node) (equal? (tree-node-field node 'url) url))
        (outline-nodes outline)))

;; ====== The site the first test walks ======

(define root "https://site.example/")
(define a "https://site.example/a")
(define b "https://site.example/b")
(define b-canon "https://site.example/b-canon")
(define c "https://site.example/c")
(define private "https://site.example/private")
(define external "https://other.example/x")
(define missing "https://site.example/missing")

(define site
  (list (page root "Root"
              (list a b b-canon private external missing))
        (page a "A" (list c) #:noindex #t)
        (page b "B" (list b-canon) #:canonical b-canon)
        (page b-canon "B canonical" '())
        (page c "C" '())
        (page private "Private" '())))

;; A site whose seed links every page directly, for the tests about which links
;; enter the frontier.  The first site's tree is the one about parents.
(define flat-site
  (list (page root "Root" (list a b c))
        (page a "A" '())
        (page b "B" '())
        (page c "C" '())))

;; A site where b is the only link to c, so excluding b must also lose c.
(define subtree-site
  (list (page root "Root" (list a b))
        (page a "A" '())
        (page b "B" (list c))
        (page c "C" '())))

(define crawl-suite
  (suite "a crawl turns a site into an outline, and obeys its budget"
    (test "the outline has the pages, parents and titles the links imply"
      (call-with-values
        (lambda () (run-crawl site root #:delay 0.25 #:max-urls 7))
        (lambda (result calls sleeps reports)
          (let ((outline (crawl-result-outline result)))
            (assert-equal #:expect 'done
              #:got (crawl-result-stopped-by result)
              #:name "the frontier empties, so the crawl is done")
            (assert-equal #:expect 5
              #:got (tree-node-count outline)
              #:name "root, a, b, b-canon and c are the five pages")
            (let* ((root-node (node-at outline root))
                   (a-node (node-at outline a))
                   (c-node (node-at outline c)))
              (assert-equal #:expect "Root"
                #:got (tree-node-field root-node 'title)
                #:name "the seed keeps the title the page served")
              (assert-equal #:expect #f
                #:got (tree-node-parent root-node)
                #:name "the seed has no parent")
              (assert-equal #:expect 0
                #:got (tree-node-field root-node 'depth)
                #:name "the seed is depth zero")
              (assert-equal #:expect (tree-node-id root-node)
                #:got (tree-node-parent a-node)
                #:name "a hangs from the page that linked it")
              (assert-equal #:expect 1
                #:got (tree-node-field a-node 'depth)
                #:name "a is one link from the seed")
              (assert-equal #:expect root
                #:got (tree-node-field a-node 'discovered-from)
                #:name "and the node names the page that discovered it")
              (assert-equal #:expect (tree-node-id a-node)
                #:got (tree-node-parent c-node)
                #:name "c hangs from a, not from the seed")
              (assert-equal #:expect 2
                #:got (tree-node-field c-node 'depth)
                #:name "c is two links from the seed")
              (assert-equal #:expect #f
                #:got (node-at outline private)
                #:name "robots.txt keeps /private out of the outline")
              (assert-equal #:expect #f
                #:got (node-at outline external)
                #:name "another site is not crawled")
              (assert-equal #:expect #f
                #:got (node-at outline missing)
                #:name "a page that does not answer is not a node")
              (assert-equal #:expect (tree-node-id root-node)
                #:got (tree-node-parent (node-at outline b-canon))
                #:name "the canonical page is one node, under its first parent")))
          (assert-equal #:expect 6
            #:got (length calls)
            #:name "six pages were asked, because the robots skip costs no request")
          (assert-equal #:expect 1
            #:got (crawl-counter result 'errors)
            #:name "the missing page is one error")
          (assert-equal #:expect 1
            #:got (crawl-counter result 'skipped-robots)
            #:name "the private page is one robots refusal")
          (assert-equal #:expect 1
            #:got (crawl-counter result 'filtered)
            #:name "the external link is filtered")
          (assert-equal #:expect 1
            #:got (crawl-counter result 'noindex)
            #:name "a is noindex")
          (assert-equal #:expect 6
            #:got (length sleeps)
            #:name "every request but the robots skip waits")
          (assert-equal #:expect 7
            #:got (length reports)
            #:name "every attempted page reports progress")
          (assert-equal #:expect 1.0
            #:got (caar (last-pair reports))
            #:name "the last report names the URL budget as complete"))))

    (test "the root says where the outline came from, and no other node does"
      (call-with-values
        (lambda () (run-crawl flat-site root))
        (lambda (result calls sleeps reports)
          (let* ((outline (crawl-result-outline result))
                 (root-node (node-at outline root))
                 (a-node (node-at outline a)))
            (assert-equal #:expect "crawl"
              #:got (tree-node-field root-node 'source)
              #:name "a walk's outline names the crawl as its source")
            (assert-equal #:expect #f
              #:got (assq 'source (tree-node-fields a-node))
              #:name "a child carries no source, because discovered-from already names it"))))
      (call-with-values
        (lambda () (run-crawl flat-site root #:source "sitemap"))
        (lambda (result calls sleeps reports)
          (assert-equal #:expect "sitemap"
            #:got (tree-node-field (node-at (crawl-result-outline result) root) 'source)
            #:name "a caller that names another source keeps it"))))

    (test "the URL budget stops before the next page, and keeps what it has"
      (call-with-values
        (lambda () (run-crawl site root #:max-urls 2))
        (lambda (result calls sleeps reports)
          (assert-equal #:expect 'max-urls
            #:got (crawl-result-stopped-by result)
            #:name "the crawl says which budget stopped it")
          (assert-equal #:expect 2
            #:got (tree-node-count (crawl-result-outline result))
            #:name "the outline holds the two pages it fetched")
          (assert-equal #:expect 2
            #:got (length calls)
            #:name "and the server was asked twice, not three times"))))

    (test "the depth limit stops descending where it says"
      (let ((deep-site
             (list (page root "Root" (list a b))
                   (page a "A" (list c))
                   (page b "B" '())
                   (page c "C" '()))))
        (call-with-values
          (lambda () (run-crawl deep-site root #:max-depth 1))
          (lambda (result calls sleeps reports)
            (assert-equal #:expect 3
              #:got (tree-node-count (crawl-result-outline result))
              #:name "the seed and its two children are depth one")
            (assert-equal #:expect #f
              #:got (node-at (crawl-result-outline result) c)
              #:name "a depth-two page is not followed")))))

    (test "include narrows the crawl, and the seed is always fetched"
      (call-with-values
        (lambda () (run-crawl flat-site root #:include '("/c")))
        (lambda (result calls sleeps reports)
          (let ((outline (crawl-result-outline result)))
            (assert-equal #:expect 2
              #:got (tree-node-count outline)
              #:name "the seed and c match; a and b do not")
            (assert-true (and (node-at outline root) (node-at outline c) #t)
              #:name "the seed survives an include that does not name it")
            (assert-equal #:expect #f
              #:got (node-at outline a)
              #:name "a is filtered by the include"))))
      (call-with-values
        (lambda () (run-crawl flat-site root #:include '("/nothing")))
        (lambda (result calls sleeps reports)
          (assert-equal #:expect 1
            #:got (tree-node-count (crawl-result-outline result))
            #:name "an include that matches no link still crawls the seed"))))

    (test "exclude removes a subtree before it costs a request"
      (call-with-values
        (lambda () (run-crawl subtree-site root #:exclude '("/b")))
        (lambda (result calls sleeps reports)
          (assert-equal #:expect #f
            #:got (node-at (crawl-result-outline result) b)
            #:name "b is not in the outline")
          (assert-equal #:expect #f
            #:got (node-at (crawl-result-outline result) c)
            #:name "and neither is c, which only b would have discovered")
          (assert-true (and (node-at (crawl-result-outline result) a) #t)
            #:name "the rest of the site is still crawled"))))

    (test "a cancelled crawl keeps its outline and a whole sitemap"
      ;; The sitemap must be read before the temporary directory goes away, so
      ;; the whole test, consumer included, runs inside the directory.
      (call-with-temporary-directory
       (lambda (directory)
         (let ((path (and (araneola-crawl-available?)
                       (string-append directory "/sitemap.xml"))))
           (call-with-values
             (lambda () (run-crawl flat-site root #:cancel-after 2 #:sitemap path))
             (lambda (result calls sleeps reports)
               (assert-equal #:expect 'cancelled
                 #:got (crawl-result-stopped-by result)
                 #:name "the person's stop is a stop, not a failure")
               (assert-equal #:expect 2
                 #:got (tree-node-count (crawl-result-outline result))
                 #:name "the outline keeps the pages fetched before the stop")
               (when (araneola-crawl-available?)
                 (assert-equal #:expect 2
                   #:got (crawl-result-sitemap-count result)
                   #:name "the sitemap holds the same two pages")
                 (let ((text (call-with-input-file
                              (crawl-result-sitemap-path result)
                              (lambda (port) (get-string-all port)))))
                   (assert-true (and (string-contains text "</urlset>") #t)
                     #:name "the sitemap is a closed XML document")
                   (assert-true
                     (and (string-contains text "<loc>https://site.example/a</loc>") #t)
                     #:name "and it holds the page that was fetched")))))))))

    (test "a sitemap lists canonical URLs, and never a noindex page"
      (if (araneola-crawl-available?)
        (call-with-temporary-directory
         (lambda (directory)
           (let ((path (string-append directory "/sitemap.xml")))
             (call-with-values
               (lambda () (run-crawl site root #:sitemap path))
               (lambda (result calls sleeps reports)
                 (let ((text (call-with-input-file
                              path
                              (lambda (port) (get-string-all port)))))
                   (assert-equal #:expect path
                     #:got (crawl-result-sitemap-path result)
                     #:name "the result names the sitemap it published")
                   (assert-equal #:expect 3
                     #:got (crawl-result-sitemap-count result)
                     #:name "root, b-canon and c are listed")
                   (assert-true
                     (and (string-contains text "<loc>https://site.example/</loc>") #t)
                     #:name "the seed is listed")
                   (assert-true
                     (and (string-contains text
                                           "<loc>https://site.example/b-canon</loc>")
                       #t)
                     #:name "b is listed under its canonical URL")
                   (assert-true
                     (and (string-contains text "<loc>https://site.example/c</loc>") #t)
                     #:name "c is listed")
                   (assert-true
                     (not (string-contains text "<loc>https://site.example/a</loc>"))
                     #:name "a is noindex, so it is not listed")
                   (assert-true
                     (not (string-contains text "<loc>https://site.example/private</loc>"))
                     #:name "a robots refusal is not listed")
                   (assert-equal #:expect 1
                     #:got (length
                            (filter (lambda (line)
                                      (string-contains
                                       line
                                       "<loc>https://site.example/b-canon</loc>"))
                                    (string-split text #\newline)))
                     #:name "the canonical URL appears once")))))))
        (begin
          (display "crawl sitemap: skip -- the pinned araneola is not on the load path\n")
          (assert-true #t #:name "the sitemap check is skipped by name"))))

    (test "a five thousand page site stays inside its rate and URL budgets"
      (let* ((count 5000)
             (pages (map (lambda (index)
                           (string-append "https://site.example/p"
                                          (number->string index)))
                         (iota (- count 1) 1)))
             (fixture (cons (page root "Root" pages)
                            (map (lambda (url) (page url "Page" '())) pages))))
        (call-with-values
          (lambda () (run-crawl fixture root #:max-urls count #:delay 0.001))
          (lambda (result calls sleeps reports)
            (assert-equal #:expect count
              #:got (tree-node-count (crawl-result-outline result))
              #:name "all five thousand pages are in the outline")
            (assert-equal #:expect count
              #:got (crawl-counter result 'attempted)
              #:name "the URL budget was not exceeded")
            (assert-equal #:expect 'done
              #:got (crawl-result-stopped-by result)
              #:name "the frontier emptied")
            (assert-equal #:expect count
              #:got (length sleeps)
              #:name "each page waited its turn")
            (assert-true (>= (apply + sleeps) 4.99)
              #:name "the wait is the rate the caller asked for")))))

    (test "an unusable seed or pattern is refused by name"
      (assert-true
        (catch 'crawl-error
               (lambda () (crawl-site "not a URL"))
               (lambda (key procedure message arguments data) #t))
        #:name "a bare word is not a crawlable seed")
      (assert-true
        (catch 'crawl-error
               (lambda () (crawl-site root #:exclude '("[")
                                      #:fetch (lambda (url) (response url))
                                      #:robots (fake-robots)
                                      #:analyze (fake-analyze (make-hash-table))
                                      #:html? fake-html?
                                      #:allowed? fake-allowed?
                                      #:delay-of fake-delay-of
                                      #:in-scope? (lambda (page) #t)))
               (lambda (key procedure message arguments data) #t))
        #:name "a bad regular expression is refused, not silently dropped")
      (assert-true
        (catch 'crawl-error
               (lambda () (crawl-site root #:max-urls -1))
               (lambda (key procedure message arguments data) #t))
        #:name "a negative URL budget is refused"))))

(define outline-suite
  (suite "an outline file is one site's tree, with its digest"
    (test "a tree is written, read and compared exactly"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((outline (make-tree #:kind 'anansi-outline))
                (root-node (tree-add! outline #f
                                      (list (cons 'url "https://example.org/")
                                            (cons 'title "Root — 日本語")
                                            (cons 'depth 0)
                                            (cons 'discovered-from #f))))
                (path (string-append directory "/example.org.scm")))
           (tree-add! outline (tree-node-id root-node)
                      (list (cons 'url "https://example.org/a")
                            (cons 'title "A")
                            (cons 'depth 1)
                            (cons 'discovered-from "https://example.org/")))
           (write-outline-file! path outline)
           (let ((loaded (read-outline-file path)))
             (assert-equal #:expect (tree->sexp outline)
               #:got (tree->sexp loaded)
               #:name "the round trip keeps ids, parents, order and a non-ASCII title")
             (assert-equal #:expect 2
               #:got (tree-node-count loaded)
               #:name "both nodes are there"))))))

    (test "the digest refuses an edited title"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((outline (make-tree #:kind 'anansi-outline))
                (path (string-append directory "/example.org.scm")))
           (tree-add! outline #f
                      (list (cons 'url "https://example.org/")
                            (cons 'title "Root")
                            (cons 'depth 0)
                            (cons 'discovered-from #f)))
           (write-outline-file! path outline)
           (let* ((text (call-with-input-file path
                                              (lambda (port) (get-string-all port))))
                  (at (string-contains text "Root"))
                  (edited (string-append (substring text 0 at)
                                         "Rot"
                                         (substring text (+ at 4)))))
             (call-with-output-file path
                                    (lambda (port) (display edited port)))
             (assert-true
               (catch 'outline-file-error
                      (lambda () (read-outline-file path))
                      (lambda (key procedure message arguments data) #t))
               #:name "a changed title changes the text, so the digest refuses it"))))))

    (test "a file of another kind or version is refused, and a missing file loads empty"
      (call-with-temporary-directory
       (lambda (directory)
         (let ((path (string-append directory "/example.org.scm")))
           (assert-true
             (catch 'outline-file-error
                    (lambda () (write-outline-file! path (make-tree #:kind 'anansi-history)))
                    (lambda (key procedure message arguments data) #t))
             #:name "a history tree is not an outline")
           (assert-equal #:expect 0
             #:got (tree-node-count (load-outline-file (string-append directory "/absent.scm")))
             #:name "a site that has not been crawled is an empty outline")
           (let* ((outline (make-tree #:kind 'anansi-outline))
                  (old (list 'anansi-outline-file
                             (list 'version 2)
                             (list 'digest (outline-file-digest outline))
                             (list 'tree (tree->sexp outline)))))
             (assert-true
               (catch 'outline-file-error
                      (lambda () (file-datum->outline old))
                      (lambda (key procedure message arguments data) #t))
               #:name "a version this build does not know is refused by number"))))))))

(define (spec)
  (veritas-run crawl-suite outline-suite))
