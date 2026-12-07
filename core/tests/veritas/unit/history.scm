;; navigisto -- the visit tree, spec for `(navigisto history)'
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
  #:use-module (navigisto history)
  #:use-module (navigisto tree)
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
  (suite "the visit tree: branches, chrome rows and the canonical text"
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
          '(navigisto-history
            (version 1)
            (node (id 1) (parent #f)
                  (url "https://a.example/") (title "A") (at 100)
                  (engine chromium) (visits 1))
            (node (id 2) (parent 1)
                  (url "https://b.example/") (title "B") (at 101)
                  (engine chromium) (visits 1))
            (node (id 3) (parent 1)
                  (url "https://c.example/") (title #f) (at 102)
                  (engine chromium) (visits 1)))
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

    (test "sexp->history refuses a tree of another kind"
      (assert-matches #:pattern (make-regexp "not a visit tree")
        #:got (refusal-message
               (lambda () (sexp->history '(navigisto-bookmark (version 1)))))
        #:name "a bookmark file loaded as history is refused by name"))))

(define (spec)
  (veritas-run history-suite))
