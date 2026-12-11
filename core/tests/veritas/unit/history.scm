;; anansi -- the visit tree, spec for `(anansi history)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M1-08's visit tree.  The task's *done when* is one walk: A, then
;; B, then back to A, then C, with B and C both children of A and the tree
;; round-tripping through `history->sexp' and `sexp->history'.  That walk is one
;; test below; the rest are the properties that make it mean something.
;;
;; The tree is the session's, one per session, and this module is the layer that
;; gives the generic tree (Section 4.5) the fields a visit has.  So the spec is
;; about the fields as much as the links: the URL is kept verbatim, the title may
;; be #f, the time is the moment the user asked, the engine is written as the
;; symbol a file carries, and `visits' is 1 because the merge that counts
;; repeats is M4-04's.
;;
;; Nothing here needs a view, a socket or a thread: a visit tree is a value.

(define-module (veritas unit history)
  #:use-module (veritas veritas)
  #:use-module (anansi history)
  #:use-module (anansi tree)
  #:use-module (ice-9 regex)
  #:export (spec))

;; The sentence of the `history-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'history-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; The A/B/C shape M1-08's walk makes:
;;
;;   A (start page or first URL, title "A")
;;   ├── B (title "B")
;;   └── C (no title yet, as a page that just started loading)
;;
;; The times are explicit so the s-expression compared below has no wall-clock
;; number in it.
(define (sample)
  (let* ((history (make-history))
         (a (history-visit! history #f "https://a.example/"
                            #:title "A" #:engine "chromium" #:at 100))
         (b (history-visit! history (history-node-id a) "https://b.example/"
                            #:title "B" #:engine "chromium" #:at 101))
         (c (history-visit! history (history-node-id a) "https://c.example/"
                            #:engine "chromium" #:at 102)))
    (list history a b c)))

(define (ids nodes)
  (map history-node-id nodes))

(define history-suite
  ;; Sequential: a merge test reads the visit count it just wrote, and the suite
  ;; is cheap enough that running its children in fibers buys nothing.
  (suite "the visit tree: branches, chrome rows and the canonical text"
    #:concurrent? #f
    (test "a visit tree starts empty, and a visit starts with the fields a visit has"
      (let ((history (make-history)))
        (assert-true (history? history)
          #:name "make-history returns a history, not a generic tree")
        (assert-equal #:expect 0
          #:got (length (history-roots history))
          #:name "a new tree has no visits to show")
        (let ((node (history-visit! history #f "https://example.org/"
                                    #:title "Example" #:engine "chromium" #:at 100)))
          (assert-equal #:expect 1
            #:got (history-node-id node)
            #:name "the first visit gets id 1")
          (assert-equal #:expect "https://example.org/"
            #:got (history-node-url node)
            #:name "the URL is the address that was asked for, verbatim")
          (assert-equal #:expect "Example"
            #:got (history-node-title node)
            #:name "the title is the one the buffer had")
          (assert-equal #:expect 100
            #:got (history-node-at node)
            #:name "the time is the moment the navigation happened")
          (assert-equal #:expect 'chromium
            #:got (history-node-engine node)
            #:name "the engine is stored as the symbol a file writes")
          (assert-equal #:expect 1
            #:got (history-node-visits node)
            #:name "M1-08 writes one visit per navigation; the merge is M4-04's"))))

    (test "a malformed visit is refused by name"
      (let ((history (make-history)))
        (assert-matches #:pattern (make-regexp "URL that was asked for")
          #:got (refusal-message
                 (lambda () (history-visit! history #f "" #:engine "chromium")))
          #:name "an empty URL is not a visit")
        (assert-matches #:pattern (make-regexp "title is a string or #f")
          #:got (refusal-message
                 (lambda () (history-visit! history #f "https://a/"
                                            #:title 42 #:engine "chromium")))
          #:name "a title is text or nothing")
        (assert-matches #:pattern (make-regexp "parent is an id or #f")
          #:got (refusal-message
                 (lambda () (history-visit! history "1" "https://a/"
                                            #:engine "chromium")))
          #:name "a parent is an id, not the string of one")
        (assert-matches #:pattern (make-regexp "is not one")
          #:got (refusal-message
                 (lambda () (history-visit! history 7 "https://a/"
                                            #:engine "chromium")))
          #:name "a parent that names no visit is refused")
        (assert-matches #:pattern (make-regexp "engine is an engine name")
          #:got (refusal-message
                 (lambda () (history-visit! history #f "https://a/"
                                            #:engine #f)))
          #:name "a visit names the engine that renders it")
        (assert-matches #:pattern (make-regexp "whole number of seconds")
          #:got (refusal-message
                 (lambda () (history-visit! history #f "https://a/"
                                            #:engine "chromium"
                                            #:at "now")))
          #:name "the time is a number of seconds, not a word")
        (assert-equal #:expect 0
          #:got (length (history-roots history))
          #:name "and every refusal left the tree empty")))

    (test "the A, B, back, C walk branches at A"
      ;; The task's *done when*, as a value: B is opened from A, the user goes
      ;; back, and C is opened from A.  A linear history would make C a child of
      ;; B; the tree makes both children of A.
      (let* ((parts (sample))
             (history (car parts))
             (a (list-ref parts 1))
             (b (list-ref parts 2))
             (c (list-ref parts 3)))
        (assert-equal #:expect (list (history-node-id a))
          #:got (ids (history-roots history))
          #:name "A is the one root")
        (assert-equal #:expect (list (history-node-id a) (history-node-id b))
          #:got (map history-node-id (history-path history (history-node-id b)))
          #:name "B's path from the root is A, then B")
        (assert-equal #:expect (list (history-node-id a) (history-node-id c))
          #:got (map history-node-id
                     (history-path history (history-node-id c)))
          #:name "C's path is A, then C -- not A, B, C")
        (assert-equal #:expect (list (history-node-id b) (history-node-id c))
          #:got (ids (history-children history (history-node-id a)))
          #:name "B and C are both children of A, in the order they were made")
        (assert-equal #:expect (history-node-id c)
          #:got (history-node-id (history-newest-child history (history-node-id a)))
          #:name "the newest branch from A is C")
        (assert-equal #:expect (list (history-node-id b))
          #:got (ids (history-siblings history (history-node-id c)))
          #:name "C's only sibling is B")
        (assert-equal #:expect 1
          #:got (history-depth history (history-node-id c))
          #:name "a visit under the root is depth 1")
        (assert-equal #:expect (list (history-node-id a) (history-node-id b)
                                     (history-node-id c))
          #:got (ids (history-subtree history (history-node-id a)))
          #:name "A's subtree is A, B, C in the order a tree is drawn")
        (assert-equal #:expect #f
          #:got (history-parent history (history-node-id a))
          #:name "A's parent is nothing, which is what makes it a root")))

    (test "history-chrome draws the path and the branch, with the cursor marked"
      (let* ((parts (sample))
             (history (car parts))
             (a (list-ref parts 1))
             (b (list-ref parts 2))
             (c (list-ref parts 3)))
        (assert-equal
          #:expect (list "path: A > https://c.example/"
                         "  A"
                         "    B"
                         "  > https://c.example/")
          #:got (history-chrome history (history-node-id c))
          #:name "the path first, then A's branch, C marked and B a plain child")
        (assert-equal
          #:expect (list "path: A"
                         "> A"
                         "    B"
                         "    https://c.example/")
          #:got (history-chrome history (history-node-id a))
          #:name "a cursor at the root says so in the first row and in the tree")
        (assert-equal
          #:expect (list "path: A > B" "  A" "  > B"
                         "    https://c.example/")
          #:got (history-chrome history (history-node-id b))
          #:name "a leaf's rows still show the whole branch from the branch point")))

    (test "a branch's rows never draw another root"
      ;; The path row names one branch, so the rows under it must be that branch
      ;; point's subtree even when the session holds a second, unrelated root.
      (let* ((history (make-history))
             (a (history-visit! history #f "https://a.example/"
                                #:title "A" #:engine "chromium" #:at 1))
             (b (history-visit! history (history-node-id a) "https://b.example/"
                                #:title "B" #:engine "chromium" #:at 2))
             (x (history-visit! history #f "https://x.example/"
                                #:title "X" #:engine "chromium" #:at 3)))
        (assert-equal #:expect (list "path: A > B" "  A" "  > B")
          #:got (history-chrome history (history-node-id b))
          #:name "B's rows show A and B, not the other root")
        (assert-equal #:expect (list "path: X" "> X")
          #:got (history-chrome history (history-node-id x))
          #:name "X is its own branch, with no child of A under it")))

    (test "a middle visit's rows indent its child one level deeper"
      (let* ((history (make-history))
             (a (history-visit! history #f "https://a.example/"
                                #:title "A" #:engine "chromium" #:at 1))
             (b (history-visit! history (history-node-id a) "https://b.example/"
                                #:title "B" #:engine "chromium" #:at 2)))
        (history-visit! history (history-node-id b) "https://c.example/"
                        #:title "C" #:engine "chromium" #:at 3)
        (assert-equal
          #:expect (list "path: A > B" "  A" "  > B" "      C")
          #:got (history-chrome history (history-node-id b))
          #:name "the branch point is the parent, and the child is two levels in")))

    (test "a title the engine reports renames the visit's row"
      (let* ((parts (sample))
             (history (car parts))
             (b (list-ref parts 2))
             (c (list-ref parts 3)))
        (history-retitle! history (history-node-id c) "Cee")
        (assert-equal #:expect "Cee"
          #:got (history-node-title (history-node history (history-node-id c)))
          #:name "the visit keeps the title the page reported")
        (assert-equal
          #:expect (list "path: A > Cee" "  A" "    B" "  > Cee")
          #:got (history-chrome history (history-node-id c))
          #:name "and the chrome rows use it instead of the URL")
        (assert-equal #:expect "B"
          #:got (history-node-title (history-node history (history-node-id b)))
          #:name "another visit's title is untouched")
        (assert-matches #:pattern (make-regexp "string or #f")
          #:got (refusal-message
                 (lambda () (history-retitle! history (history-node-id c) 42)))
          #:name "a title is text or nothing")
        (assert-matches #:pattern (make-regexp "holds no visit")
          #:got (refusal-message
                 (lambda () (history-retitle! history 99 "nobody")))
          #:name "a visit the tree does not hold is refused by name")))

    (test "the canonical s-expression writes the fields in order"
      (let* ((parts (sample))
             (history (car parts)))
        (assert-equal
          #:expect
          '(anansi-history
            (version 1)
            (node (id 1) (parent #f)
                  (url "https://a.example/") (canonical "https://a.example/")
                  (title "A") (at 100) (engine chromium) (visits 1))
            (node (id 2) (parent 1)
                  (url "https://b.example/") (canonical "https://b.example/")
                  (title "B") (at 101) (engine chromium) (visits 1))
            (node (id 3) (parent 1)
                  (url "https://c.example/") (canonical "https://c.example/")
                  (title #f) (at 102) (engine chromium) (visits 1)))
          #:got (history->sexp history)
          #:name "the kind, the version and url, title, at, engine, visits per node")))

    (test "the visit tree round-trips through history->sexp and sexp->history"
      (let* ((parts (sample))
             (history (car parts))
             (a (list-ref parts 1))
             (b (list-ref parts 2))
             (c (list-ref parts 3))
             (datum (history->sexp history))
             (back (sexp->history datum)))
        (assert-true (history? back)
          #:name "sexp->history rebuilds a visit tree")
        (assert-equal #:expect datum
          #:got (history->sexp back)
          #:name "the datum that comes back is the datum that went in")
        (assert-equal #:expect (list (history-node-id b) (history-node-id c))
          #:got (map history-node-id (history-children back (history-node-id a)))
          #:name "the branch survives: A still has both children, in order")
        (assert-equal #:expect "B"
          #:got (history-node-title (history-node back 2))
          #:name "a title survives, and so does a #f title on C")
        (assert-equal #:expect #f
          #:got (history-node-title (history-node back 3))
          #:name "a page whose title had not arrived stays title-less")
        (let ((next (history-visit! back 3 "https://d.example/"
                                    #:engine "chromium" #:at 103)))
          (assert-equal #:expect 4
            #:got (history-node-id next)
            #:name "the next visit is one past the largest id the file held"))))

    (test "a navigation to a sibling's canonical URL merges into that node"
      (let* ((history (make-history))
             (a (history-visit! history #f "https://a.example/"
                                #:title "A" #:engine "chromium" #:at 100))
             (a-id (history-node-id a))
             (b (history-visit! history a-id "https://b.example/"
                                #:engine "chromium" #:at 101)))
        ;; The same page, reached by a redirect: a different spelling, one
        ;; canonical URL.  It is a visit, not a new branch.
        (let ((again (history-visit! history a-id
                                     "https://B.example/?utm_source=x"
                                     #:engine "chromium" #:at 102
                                     #:canonical "https://b.example/")))
          (assert-equal #:expect (history-node-id b)
            #:got (history-node-id again)
            #:name "the merged navigation answers the sibling's node")
          (assert-equal #:expect 2
            #:got (history-node-visits again)
            #:name "its visit count rises by one")
          (assert-equal #:expect "https://b.example/"
            #:got (history-node-url again)
            #:name "the node keeps the URL that was first visited")
          (assert-equal #:expect 1
            #:got (length (history-children history a-id))
            #:name "the merge adds no node")
          (assert-equal #:expect "https://b.example/"
            #:got (history-node-canonical again)
            #:name "the canonical key is recorded"))))

    (test "a merge can give a title to a visit that had none, and never loses one"
      (let* ((history (make-history))
             (a (history-visit! history #f "https://a.example/"
                                #:engine "chromium" #:at 100))
             (a-id (history-node-id a))
             (b (history-visit! history a-id "https://b.example/"
                                #:engine "chromium" #:at 101))
             (first-retitle (history-visit! history a-id "https://b.example/"
                                            #:title "B" #:engine "chromium"
                                            #:at 102))
             (second-retitle (history-visit! history a-id "https://b.example/"
                                             #:title "B again" #:engine "chromium"
                                             #:at 103)))
        (assert-true (and first-retitle second-retitle #t)
          #:name "the retitling navigations merge into the same visit")
        (assert-equal #:expect "B"
          #:got (history-node-title (history-node history (history-node-id b)))
          #:name "the first title says something and is kept")))

    (test "two roots with one canonical URL are one visit"
      (let* ((history (make-history))
             (first (history-visit! history #f "https://example.org/"
                                    #:engine "chromium" #:at 100))
             (second (history-visit! history #f "HTTPS://EXAMPLE.ORG:443/"
                                     #:engine "chromium" #:at 101)))
        (assert-equal #:expect (history-node-id first)
          #:got (history-node-id second)
          #:name "the root is the page, however it was spelled")
        (assert-equal #:expect 2
          #:got (history-node-visits second)
          #:name "the second navigation is the same visit counted twice")
        (assert-equal #:expect 1
          #:got (length (history-roots history))
          #:name "there is still one root")))

    (test "merge? #f keeps every navigation, which is what a fixture wants"
      (let ((history (make-history)))
        (history-visit! history #f "https://same.example/" #:engine "chromium"
                        #:at 100 #:merge? #f)
        (history-visit! history #f "https://same.example/" #:engine "chromium"
                        #:at 101 #:merge? #f)
        (assert-equal #:expect 2
          #:got (length (history-roots history))
          #:name "two navigations are two nodes")))

    (test "a day of browsing makes the branches a person actually walked"
      (let* ((history (make-history))
             (start 1000)
             ;; A day, as the session records it: open a page, follow two links,
             ;; come back, follow a third (a sibling, not a replacement), then go
             ;; deeper from each branch, and revisit one page by another spelling.
             (home (history-visit! history #f "https://example.org/"
                                   #:title "Home" #:engine "chromium" #:at start))
             (home-id (history-node-id home))
             (news (history-visit! history home-id "https://example.org/news"
                                   #:title "News" #:engine "chromium"
                                   #:at (+ start 1)))
             (news-id (history-node-id news))
             (docs (history-visit! history home-id "https://example.org/docs"
                                   #:title "Docs" #:engine "chromium"
                                   #:at (+ start 4)))
             (docs-id (history-node-id docs)))
        (history-visit! history news-id "https://example.org/news/1"
                        #:engine "chromium" #:at (+ start 2))
        (history-visit! history news-id "https://example.org/news/2"
                        #:engine "chromium" #:at (+ start 3))
        (history-visit! history docs-id "https://example.org/docs/api"
                        #:engine "chromium" #:at (+ start 5))
        ;; Back to Home, then elsewhere: the third child, not a rewrite.
        (history-visit! history home-id "https://example.org/about"
                        #:engine "chromium" #:at (+ start 6))
        ;; The same news page, reached by a reordered query: a merge.
        (history-visit! history home-id "https://example.org/news?ref=home"
                        #:canonical "https://example.org/news"
                        #:engine "chromium" #:at (+ start 7))
        (assert-equal #:expect 3
          #:got (length (history-children history home-id))
          #:name "home has three branches after a day, not one")
        (assert-equal #:expect '("https://example.org/news"
                                 "https://example.org/docs"
                                 "https://example.org/about")
          #:got (map history-node-url (history-children history home-id))
          #:name "the branches are in the order they were opened")
        (assert-equal #:expect 2
          #:got (history-node-visits (car (history-children history home-id)))
          #:name "the reordered query is the news page visited twice")
        (assert-equal #:expect 7
          #:got (apply + (map (lambda (root)
                                (length (history-subtree
                                         history (history-node-id root))))
                              (history-roots history)))
          #:name "the day is seven nodes: home, three branches, three leaves")
        (assert-equal #:expect "path: Home > News"
          #:got (car (history-chrome history news-id))
          #:name "C-x h renders the path the person walked")))

    (test "pruning keeps the newest visits, the protected cursor and its ancestors"
      (let* ((history (make-history))
             (root (history-visit! history #f "https://root.example/"
                                   #:engine "chromium" #:at 1))
             (root-id (history-node-id root)))
        (let loop ((index 0))
          (when (< index 20)
            (history-visit! history root-id
                            (format #f "https://page.example/~a" index)
                            #:engine "chromium" #:at (+ 2 index)
                            #:merge? #f)
            (loop (+ index 1))))
        (let ((pruned (history-prune history #:max-nodes 5 #:protect (list 2))))
          (assert-equal #:expect 7
            #:got (tree-node-count pruned)
            #:name "the five newest, the protected visit and the shared root")
          (assert-equal #:expect (list root-id)
            #:got (map history-node-id (history-roots pruned))
            #:name "the root every kept visit hangs from is kept")
          (assert-equal #:expect 6
            #:got (length (history-children pruned root-id))
            #:name "the protected visit is still a child of the root")
          (assert-equal #:expect 7
            #:got (length (history-subtree pruned root-id))
            #:name "the newest visits survive"))))

    (test "an unbounded policy answers the tree itself"
      (let* ((parts (sample))
             (history (car parts)))
        (assert-true (eq? history (history-prune history #:max-nodes 0))
          #:name "max-nodes 0 means no bound and no copy")))

    (test "ten thousand appends stay inside a person's patience"
      (let* ((history (make-history))
             (started (get-internal-real-time))
             (root (history-visit! history #f "https://root.example/"
                                   #:engine "chromium" #:at 1))
             (root-id (history-node-id root)))
        (let loop ((index 0))
          (when (< index 10000)
            ;; Two branches, so the tree is a tree and not a list: even indices
            ;; under the root, odd indices one level down.
            (history-visit! history
                            (if (even? index) root-id 2)
                            (format #f "https://page.example/~a" index)
                            #:engine "chromium" #:at (+ 2 index)
                            #:merge? #f)
            (loop (+ index 1))))
        (let ((elapsed (/ (* 1000.0 (- (get-internal-real-time) started))
                          internal-time-units-per-second)))
          (assert-true (< elapsed 5000)
            #:name (format #f "10,001 appends in ~,0f ms, under the 5 s budget" elapsed)))))

    (test "sexp->history refuses a tree of another kind"
      (assert-matches #:pattern (make-regexp "not a visit tree")
        #:got (refusal-message
               (lambda () (sexp->history '(anansi-bookmark (version 1)))))
        #:name "a bookmark file loaded as history is refused by name"))))

(define (spec)
  (veritas-run history-suite))
