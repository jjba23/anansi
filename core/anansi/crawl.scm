;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; One site, walked politely, as a tree (README.md, the event loop and the roadmap, task
;; M6-06).
;;
;; The crawl is a *job*: a child process the host owns, so it never shares a
;; thread, a page or the frame loop with the browser (invariant 14).  This module
;; is the part inside that child: a breadth-first walk from one seed, bounded by
;; a URL count and a depth, that asks robots.txt before each page, waits for the
;; host's crawl delay, and answers with an outline tree and, when the caller named
;; one, a sitemap.
;;
;; *Why a queue of anansi's own.*  The pinned `(araneola araneola)` already walks
;; a site, but its writer receives one URL and a last-modified date.  An outline
;; node also needs a title, a depth and the page that discovered it, and a page's
;; parent is the node it was linked from -- facts the queue knows and the writer
;; does not.  So the crawl uses araneola's parts -- its fetch, its HTML analysis,
;; its robots.txt reader and its sitemap writer -- through
;; `(anansi internal araneola)`, and owns the frontier that turns a flat list of
;; pages into a tree.  ADR-061 records the decision.
;;
;; *The two rules that decide a sitemap.*  A page that says `noindex` is crawled
;; for its links but is not listed; a page with a canonical URL is listed once,
;; under that URL, even when two spellings reached it.  The outline keeps the URL
;; the server actually served, because a person looking at "pages on this site"
;; wants the address that answered, not the search engine's preferred spelling.
;;
;; *A crawl that stops is still a result.*  Cancellation is polled between pages,
;; and both stops -- the person's cancel and the URL budget -- go through the same
;; finish path: the sitemap is closed into a whole file and the outline is
;; returned with the pages fetched so far.  Nothing here writes a file itself;
;; the caller decides where the outline lives, and `(anansi outline-file)' is its
;; writer.
;;
;; Nothing here names an OS, starts a process or reads a socket: the child is the
;; launcher's, the waiting is the wrapper's, and the only state this module owns
;; is the crawl it is running.

(define-module (anansi crawl)
  #:declarative? #t
  #:use-module (anansi internal araneola)
  #:use-module (anansi file)
  #:use-module (anansi tree)
  #:use-module (ice-9 format)
  #:use-module (ice-9 q)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:export (crawl-site
            crawl-result?
            crawl-result-outline
            crawl-result-counters
            crawl-result-stopped-by
            crawl-result-sitemap-path
            crawl-result-sitemap-count
            crawl-counter
            crawl-summary
            crawl-default-max-urls))

;; The defaults a job uses when the launcher names nothing else.  They are the
;; manual's: one thousand pages, no depth limit, no extra pause beyond what
;; robots.txt asks for, and the browser's own user agent so a site operator can
;; find out who asked.
(define %default-max-urls
  1000)

(define %default-timeout
  30)

(define (crawl-default-max-urls)
  "Return the URL budget a crawl uses when the caller names none.

It is one thousand pages: enough for a documentation site, bounded enough that a
mistyped seed cannot walk a large site forever.  A caller that wants another
bound passes @code{#:max-urls}, and zero there means no bound.

@example
(crawl-default-max-urls)
@result{} 1000
@end example"
  %default-max-urls)

(define %default-user-agent
  "Anansi (+https://github.com/jjba23/anansi)")

;; The statuses a crawl can stop on.  `done` is the frontier emptying; `max-urls`
;; is the child's own budget; `cancelled` is a person asking it to stop.  The
;; host's time budget is the fourth way and is the supervisor's, not this
;; module's, so it is not here.
(define %stops
  '(done max-urls cancelled))

(define (refuse procedure message . arguments)
  (apply scm-error 'crawl-error procedure message arguments (list #f)))

;; ====== The result ======

;; What a finished crawl answers: the tree, the counters a report needs, why it
;; stopped, and the sitemap it published when it was asked for one.  The outline
;; is the same generic tree the history and bookmarks use, with the kind
;; `anansi-outline'; nothing about a crawl's result is a second tree model.
(define-record-type <crawl-result>
  (%make-crawl-result outline counters stopped-by sitemap-path sitemap-count)
  %crawl-result?
  (outline %crawl-result-outline)
  (counters %crawl-result-counters)
  (stopped-by %crawl-result-stopped-by)
  (sitemap-path %crawl-result-sitemap-path)
  (sitemap-count %crawl-result-sitemap-count))

(define (crawl-result? value)
  "Return @code{#t} when @var{value} is a crawl's result."
  (%crawl-result? value))

(define (crawl-result-outline result)
  "Return the outline tree @var{result} crawled, an @code{anansi-outline} tree."
  (%crawl-result-outline result))

(define (crawl-result-counters result)
  "Return @var{result}'s counters as an alist of names to counts."
  (%crawl-result-counters result))

(define (crawl-result-stopped-by result)
  "Return the symbol naming why @var{result}'s crawl stopped."
  (%crawl-result-stopped-by result))

(define (crawl-result-sitemap-path result)
  "Return the sitemap @var{result}'s crawl wrote, or @code{#f} when none was asked for."
  (%crawl-result-sitemap-path result))

(define (crawl-result-sitemap-count result)
  "Return how many pages @var{result}'s sitemap holds."
  (%crawl-result-sitemap-count result))

(define (check-result procedure value)
  (unless (crawl-result? value)
    (refuse procedure "a crawl result is needed here, not ~s" value))
  value)

(define (page-count count)
  (format #f "~a page~a" count (if (= count 1) "" "s")))

(define (crawl-counter result name)
  "Return the counter @var{name} of @var{result}, or zero when it has none.

The counters a crawl keeps are @code{attempted} (pages the frontier took),
@code{fetched} (HTML documents the server returned), @code{errors} (no answer or
an HTTP error), @code{not-pages} (an answer that is not HTML), @code{noindex},
@code{filtered} (a link the scope, an include or an exclude refused),
@code{skipped-robots}, @code{redirects} and @code{visited}.  A counter nobody
recorded is zero, so a report does not have to special-case a quiet crawl.

@example
(crawl-counter result 'fetched)
@result{} 42
@end example"
  (check-result 'crawl-counter result)
  (let ((entry (assq name (crawl-result-counters result))))
    (if entry (cdr entry) 0)))

(define (crawl-summary result)
  "Return @var{result} as one line a person reads.

It names the pages attempted, the HTML documents fetched, the pages that asked
not to be indexed, the links that were filtered, the robots.txt refusals, the
errors and the reason the crawl stopped.  The line is one because it goes to the
echo area and the job's standard error, and a crawl that needed two lines would
be a crawl the two places draw differently.

@example
(crawl-summary result)
@result{} \"crawled 42 pages: 40 fetched, 1 noindex, 3 filtered,
1 robots-skipped, 0 errors (stopped by done)\"
@end example"
  (check-result 'crawl-summary result)
  (format #f
          (string-append
           "crawled ~a: ~a fetched, ~a noindex, ~a filtered, "
           "~a robots-skipped, ~a errors, ~a not pages (stopped by ~a)")
          (page-count (crawl-counter result 'attempted))
          (crawl-counter result 'fetched)
          (crawl-counter result 'noindex)
          (crawl-counter result 'filtered)
          (crawl-counter result 'skipped-robots)
          (crawl-counter result 'errors)
          (crawl-counter result 'not-pages)
          (crawl-result-stopped-by result)))

;; ====== What the caller may ask for ======

(define (check-count procedure name value)
  (unless (and (integer? value) (>= value 0))
    (refuse procedure "~a is a whole number, not ~s" name value))
  value)

(define (check-depth procedure value)
  (unless (or (not value) (and (integer? value) (>= value 0)))
    (refuse procedure "the depth limit is a whole number or #f, not ~s" value))
  value)

(define (check-seconds procedure name value)
  (unless (and (real? value) (>= value 0))
    (refuse procedure "~a is a non-negative number of seconds, not ~s" name value))
  value)

(define (check-timeout procedure value)
  (unless (and (real? value) (> value 0))
    (refuse procedure "the timeout is a positive number of seconds, not ~s" value))
  value)

(define (check-label procedure name value)
  (unless (and (string? value) (not (string-null? value)))
    (refuse procedure "~a is a non-empty string, not ~s" name value))
  value)

(define (check-user-agent procedure value)
  (check-label procedure "the user agent" value))

(define (compile-pattern procedure pattern)
  (cond
    [(regexp? pattern) pattern]
    [(and (string? pattern) (not (string-null? pattern)))
     (catch #t
            (lambda () (make-regexp pattern))
            (lambda (key . arguments)
              (refuse procedure "~s is not a regular expression" pattern)))]
    [else
      (refuse procedure
              "a pattern is a string or a compiled regular expression, not ~s"
              pattern)]))

(define (compile-patterns procedure patterns)
  (unless (list? patterns)
    (refuse procedure "the patterns are a list, not ~s" patterns))
  (map (lambda (pattern) (compile-pattern procedure pattern)) patterns))

(define (matches? patterns url)
  (any (lambda (pattern) (regexp-exec pattern url)) patterns))

;; ====== The default functions a real crawl uses ======

(define (require-crawl)
  (unless (araneola-crawl-available?)
    (refuse 'crawl-site
            (string-append
             "the pinned araneola is not on the load path, so a crawl cannot "
             "fetch, read robots.txt or write a sitemap")))
  #t)

(define (default-fetch user-agent timeout)
  (require-crawl)
  (lambda (url) (crawl-fetch url #:user-agent user-agent #:timeout timeout)))

(define (default-robots user-agent timeout)
  (require-crawl)
  (lambda (url) (crawl-robots url #:user-agent user-agent #:timeout timeout)))

(define (default-analyze subdomains?)
  (require-crawl)
  (lambda (url html)
    (crawl-analyze url html #:subdomains? subdomains?)))

(define (default-sleep seconds)
  (crawl-sleep seconds))

;; The extent of one crawl: the tree, the frontier, the three sets that make a
;; page once, and the counters.  It is a record so that the loop's helpers share
;; it without a closure that captures a dozen mutable variables.
(define-record-type <crawl-state>
  (%make-crawl-state outline frontier visited queued outlined robots-cache
                     sitemap-seen counters)
  crawl-state?
  (outline state-outline)
  (frontier state-frontier)
  (visited state-visited)
  (queued state-queued)
  (outlined state-outlined)
  (robots-cache state-robots-cache)
  (sitemap-seen state-sitemap-seen)
  (counters state-counters set-state-counters!))

(define (counter state name)
  (or (assq-ref (state-counters state) name) 0))

(define (set-counter! state name value)
  (set-state-counters! state
                       (assq-set! (state-counters state) name value)))

(define (bump! state name)
  (set-counter! state name (+ 1 (counter state name))))

(define (bump-by! state name amount)
  (when (> amount 0)
    (set-counter! state name (+ amount (counter state name)))))

;; ====== The walk ======

(define* (crawl-site url #:key
                     (max-urls %default-max-urls)
                     (max-depth #f)
                     (delay 0)
                     (include '())
                     (exclude '())
                     (subdomains? #f)
                     (robots? #t)
                     (source "crawl")
                     (user-agent %default-user-agent)
                     (timeout %default-timeout)
                     (fetch #f)
                     (robots #f)
                     (analyze #f)
                     (html? #f)
                     (allowed? #f)
                     (delay-of #f)
                     (in-scope? #f)
                     (sleep #f)
                     (sitemap #f)
                     (progress #f)
                     (cancelled? #f))
  "Crawl the site seeded at @var{url} and return a @code{<crawl-result>}.

The walk is breadth-first and same-site.  It asks robots.txt once per host,
waits the larger of @var{delay} and the host's @code{Crawl-delay} before each
request, and follows a link only when it is on the seed's site (and below it
with @var{subdomains?}), matches no @var{exclude} pattern and, when
@var{include} is non-empty, matches one.  The seed is always fetched, so an
include pattern narrows a crawl instead of being able to cancel it.

@var{max-urls} bounds the pages attempted; zero means no bound.  @var{max-depth}
bounds how far links are followed; @code{#f} means no bound, and zero crawls
only the seed.  The crawl stops before a page that would pass the URL bound, and
between pages when @var{cancelled?} answers true.  Both stops still finish the
sitemap and return the outline.

@var{fetch}, @var{robots}, @var{analyze}, @var{html?}, @var{allowed?},
@var{delay-of}, @var{in-scope?}, @var{sleep}, @var{progress} and @var{cancelled?}
exist so a test can drive the walk without a network, a sibling or a wait.  A
real run leaves them out: the network and the policy come from the pinned
araneola, @var{sleep} is a real sleep, @var{progress} does nothing and nothing
cancels.  When @var{sitemap} names a path, the crawl writes one sitemap there
(one file, no index) and the result says where it is.

The outline is an @code{anansi-outline} tree.  Each node carries @code{url},
@code{title}, @code{depth} and @code{discovered-from}; the tree's parent is the
page that linked it.  A @code{noindex} page is in the outline but not in the
sitemap; a page with a canonical URL is listed under that URL once.  The root
node carries one field no other node does: @code{source}, the word that says
where the outline came from.  It is @code{\"crawl\"} unless @var{source} names
another -- a job that read a site's sitemap instead of walking it labels its
outline @code{\"sitemap\"} -- so a reader of an outline file can tell the two
apart without a second file.  The caller writes the outline with
`(anansi outline-file)'.

@example
(crawl-result-stopped-by (crawl-site \"https://example.org/\"))
@result{} done
@end example"
  (unless (and (string? url) (not (string-null? url)))
    (refuse 'crawl-site "a seed URL is a non-empty string, not ~s" url))
  (let ((seed (canonical-url url)))
    (unless seed
      (refuse 'crawl-site "~s is not a crawlable http(s) address" url))
    (check-count 'crawl-site "the URL limit" max-urls)
    (check-depth 'crawl-site max-depth)
    (check-seconds 'crawl-site "the delay" delay)
    (check-timeout 'crawl-site timeout)
    (check-user-agent 'crawl-site user-agent)
    (check-label 'crawl-site "the outline's source" source)
    (let* ((include (compile-patterns 'crawl-site include))
           (exclude (compile-patterns 'crawl-site exclude))
           (fetch (or fetch (default-fetch user-agent timeout)))
           (robots (or robots (default-robots user-agent timeout)))
           (analyze (or analyze (default-analyze subdomains?)))
           (html? (or html? crawl-html?))
           (allowed? (or allowed?
                       (lambda (rules path) (crawl-allowed? rules path))))
           (delay-of (or delay-of crawl-crawl-delay))
           (in-scope? (or in-scope?
                        (lambda (page)
                          (crawl-in-scope? seed page #:subdomains? subdomains?))))
           (sleep (or sleep default-sleep))
           (progress (or progress (lambda (fraction urls message) #t)))
           (cancelled? (or cancelled? (lambda () #f)))
           (sitemap-writer
            (and sitemap
              (begin
                (ensure-directory (dirname sitemap))
                (crawl-sitemap-open sitemap #:split? #f))))
           (state (%make-crawl-state
                   (make-tree #:kind 'anansi-outline)
                   (make-q)
                   (make-hash-table)
                   (make-hash-table)
                   (make-hash-table)
                   (make-hash-table)
                   (make-hash-table)
                   (list (cons 'attempted 0)
                         (cons 'fetched 0)
                         (cons 'errors 0)
                         (cons 'not-pages 0)
                         (cons 'noindex 0)
                         (cons 'filtered 0)
                         (cons 'skipped-robots 0)
                         (cons 'redirects 0)
                         (cons 'visited 0)))))
      (define (report!)
        (let ((attempted (counter state 'attempted)))
          (progress (if (> max-urls 0)
                      (min 1.0 (exact->inexact (/ attempted max-urls)))
                      0.0)
                    attempted
                    (format #f "crawled ~a" (page-count attempted)))))
      (define (rules-for page)
        (let* ((key (or (url-host page) page))
               (cached (hash-ref (state-robots-cache state) key)))
          (or cached
            (let ((rules (robots page)))
              (hash-set! (state-robots-cache state) key rules)
              rules))))
      (define (allowed-for? page)
        (allowed? (rules-for page)
                  (or (url-path+query page) "/")))
      (define (delay-for page)
        (if robots?
          (max delay (or (delay-of (rules-for page)) 0))
          delay))
      (define (enqueue! page depth parent-id parent-url)
        (cond
          [(or (hash-ref (state-visited state) page)
             (hash-ref (state-queued state) page))
           #f]
          [(and (pair? exclude) (matches? exclude page))
           (bump! state 'filtered)]
          [(and (pair? include) (not (matches? include page)))
           (bump! state 'filtered)]
          [(not (in-scope? page))
           (bump! state 'filtered)]
          [else
            (hash-set! (state-queued state) page #t)
            (enq! (state-frontier state) (list page depth parent-id parent-url))]))
      (define (node-fields page depth parent-url title)
        ;; The four facts every node carries, and -- on the root only -- the word
        ;; that says where the whole outline came from.  A child's source would be
        ;; the page above it, which `discovered-from' already names.
        (append (list (cons 'url page)
                      (cons 'title title)
                      (cons 'depth depth)
                      (cons 'discovered-from parent-url))
                (if (= depth 0)
                  (list (cons 'source source))
                  '())))
      (define (node-for page depth parent-id parent-url title)
        (let ((known (hash-ref (state-outlined state) page)))
          (if known
            (tree-node (state-outline state) known)
            (let ((node (tree-add! (state-outline state)
                                   parent-id
                                   (node-fields page depth parent-url title))))
              (hash-set! (state-outlined state) page (tree-node-id node))
              node))))
      (define (visit! item)
        (let* ((page (car item))
               (depth (cadr item))
               (parent-id (caddr item))
               (parent-url (cadddr item)))
          (hash-set! (state-visited state) page #t)
          (bump! state 'visited)
          (bump! state 'attempted)
          (if (and robots? (not (allowed-for? page)))
            (bump! state 'skipped-robots)
            (begin
              (let ((wait (delay-for page)))
                (when (> wait 0) (sleep wait)))
              (let* ((response (fetch page))
                     (error (assq-ref response 'error))
                     (final (or (canonical-url (assq-ref response 'url)) page))
                     (body (assq-ref response 'body))
                     (type (assq-ref response 'content-type))
                     (redirects (or (assq-ref response 'redirects) 0)))
                (cond
                  [error
                    (bump! state 'errors)]
                  [(not (and body (html? type)))
                   (bump! state 'not-pages)]
                  [else
                    (bump! state 'fetched)
                    (bump-by! state 'redirects redirects)
                    ;; The final URL is what another page's direct link will
                    ;; ask for, so it must not be fetched a second time.
                    (hash-set! (state-visited state) final #t)
                    (let* ((analysis (analyze final body))
                           (title (or (assq-ref analysis 'title) ""))
                           (noindex (or (assq-ref analysis 'noindex)
                                      (assq-ref response 'noindex)))
                           (canonical (assq-ref analysis 'canonical))
                           (listed (or canonical final))
                           (node (node-for final depth parent-id parent-url title)))
                      (when noindex (bump! state 'noindex))
                      (when (and sitemap-writer (not noindex)
                              (not (hash-ref (state-sitemap-seen state) listed)))
                        (hash-set! (state-sitemap-seen state) listed #t)
                        (crawl-sitemap-add! sitemap-writer
                                            listed
                                            (assq-ref response 'last-modified)))
                      (when (or (not max-depth) (< depth max-depth))
                        (for-each
                         (lambda (link)
                           (let ((child (canonical-url link)))
                             (when child
                               (enqueue! child (+ depth 1)
                                         (tree-node-id node) final))))
                         (or (assq-ref analysis 'links) '()))))])))))
        (report!))
      (enq! (state-frontier state) (list seed 0 #f #f))
      (hash-set! (state-queued state) seed #t)
      (let* ((stopped-by
              (let loop ()
                (cond
                  [(cancelled?) 'cancelled]
                  [(q-empty? (state-frontier state)) 'done]
                  [(and (> max-urls 0)
                     (>= (counter state 'attempted) max-urls))
                   'max-urls]
                  [else
                    (visit! (deq! (state-frontier state)))
                    (loop)])))
             (sitemap-path (and sitemap-writer
                             (crawl-sitemap-finish! sitemap-writer)))
             (final (%make-crawl-result
                     (state-outline state)
                     (map (lambda (entry) (cons (car entry) (cdr entry)))
                          (state-counters state))
                     stopped-by
                     sitemap-path
                     (if sitemap-writer
                       (or (crawl-sitemap-count sitemap-writer) 0)
                       0))))
        (unless (memq stopped-by %stops)
          (refuse 'crawl-site "the crawl stopped on ~s" stopped-by))
        final))))
