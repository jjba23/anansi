;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The visit tree: the browser's history as nodes with parent links, and the
;; cursor a buffer walks through it (README.org, Sections 4.2 and 4.5; task
;; M1-08).
;;
;; A visit is one navigation: a node with an id, the id of the visit it was
;; opened from, the URL that was asked for, the title the buffer had, when it
;; happened and which engine rendered it.  The tree is `(anansi tree)' --
;; ids, parents and ordering are that module's -- and this module is the meaning
;; of a visit node: which fields it has, what its cursor means, how a branch is
;; created, and the rows the chrome shows when the user asks where they are.
;;
;; *A branch, not a list.*  Section 4.5: navigating from a page makes the new
;; node a child of the current node, so going back and then somewhere else
;; creates a second child instead of erasing the first.  A session that opened A,
;; went to B, went back to A and then to C has a tree in which both B and C are
;; children of A -- the shape M1-08 is *done when* a test walks, because it is
;; the one thing a linear history list cannot do.
;;
;; *The cursor is the buffer's.*  A buffer stores the id of the visit it is on
;; (`buffer-visit-cursor', written by the session with `set-buffer-visit-cursor!')
;; because a buffer is what the user reads and what a tab or a pane shows; a
;; second buffer may share the tree and be somewhere else.  Back and forward are
;; cursor moves: back to the parent, forward to the newest child.  Neither adds a
;; node, and neither asks the engine for its own back/forward list, which is the
;; engine's and not the browser's (Section 4.5).
;;
;; *The chrome rows are a value.*  `history-chrome' renders the cursor's branch
;; as rows of text: the path back to the root, then the branch point's subtree
;; with the current visit marked.  This is the "show the visit tree" of design.org
;; and Section 4.5, expressed in the chrome's unit -- a row of text -- without
;; drawing anything: the core composes, the chrome draws (invariant 2).  The
;; session leaves the rows in its echo area; a window draws them below the page
;; from `chrome.rows' (M3-06), and the headless core writes them to its transcript.
;; A visit's *label* prefers the page's title and falls back to the URL, so the rows
;; are readable before an engine has reported a title.
;;
;; *What M4-04 added.*  A visit records `canonical', araneola's canonical URL,
;; and `history-visit!' merges a navigation into a sibling with the same key
;; instead of adding a node (Section 4.5, rule 5).  The file writer and reader and
;; their digest are M4-02's, the index that answers the long tail is M4-03's, and
;; the prompt sources over the tree are later tasks; the canonical form is still
;; this module's `history->sexp'.
;;
;; Nothing here does I/O, names an OS or runs on an input or frame path.

(define-module (anansi history)
  #:declarative? #t
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (anansi tree)
  #:use-module (anansi internal araneola)
  #:export (make-history
            history?
            history-visit!
            history-retitle!
            history-node
            history-node-id
            history-node-url
            history-node-canonical
            history-node-title
            history-node-at
            history-node-engine
            history-node-visits
            history-parent
            history-children
            history-newest-child
            history-roots
            history-path
            history-subtree
            history-siblings
            history-depth
            history-chrome
            history-prune
            history->sexp
            sexp->history))

;; The kind every visit tree's s-expression starts with.  Section 4.5's example
;; writes `(anansi-history (version 1) ...)', and the kind is what lets
;; `sexp->history' refuse a bookmark file loaded as a visit file.
(define %kind
  'anansi-history)

;; Raise a `history-error' naming the refusing procedure and the sentence a
;; human reads.  The key is the module's own so that a caller can tell a bad
;; visit from a bad tree or a bad buffer.
(define (refuse procedure message . arguments)
  (apply scm-error 'history-error procedure message arguments (list #f)))

;; Ask for a history tree, refusing anything whose kind is another tree's.
(define (require-history procedure value)
  (unless (history? value)
    (refuse procedure
            "a visit tree is expected here, not ~s"
            value))
  value)

(define (make-history)
  "Return an empty visit tree.

The tree is a `(anansi tree)' of kind @code{anansi-history}: no
navigations, and its first visit will be id 1.  A session owns one and every
buffer of that session shares it, because a buffer's place is a cursor into this
tree and a new buffer does not start a new history.

@example
(make-history)
@result{} a visit tree with no nodes
@end example"
  (make-tree #:kind %kind))

(define (history? value)
  "Return @code{#t} when @var{value} is a visit tree.

A visit tree is what @code{make-history} returns and what @code{sexp->history}
rebuilds: a tree whose kind is @code{anansi-history}.  A tree of another kind
-- a bookmark or outline tree -- is not one, even though it is the same shape."
  (and (tree? value) (eq? (tree-kind value) %kind)))

;; ====== Recording a visit ======

;; The engine's name as the canonical form spells it: a symbol, not the string
;; the protocol carries.  The buffer stores the protocol's string because that is
;; what `view.create' names; the visit file writes `chromium' because Section
;; 4.5's example does, and the two spellings must not drift into two engines.
(define (engine-symbol value)
  (cond
    [(symbol? value) value]
    [(and (string? value) (> (string-length value) 0)) (string->symbol value)]
    [else (refuse 'history-visit!
                  "a visit's engine is an engine name, not ~s"
                  value)]))

(define (check-visit-url value)
  (unless (and (string? value) (> (string-length value) 0))
    (refuse 'history-visit!
            "a visit records the URL that was asked for, not ~s"
            value))
  value)

(define (check-visit-title value)
  (unless (or (not value) (string? value))
    (refuse 'history-visit! "a visit's title is a string or #f, not ~s" value))
  value)

(define (visit-canonical url)
  "Return the key two navigations to one page share, for a visit's URL.

The key is `canonical-url' -- araneola's documented rule, or its own module when
the pinned sibling is on the load path -- and a URL that is not an http or https
address answers itself: the start page's `anansi:start' and a `data:' document are
navigations a person made, and they must not all collapse into one node.  An empty
key would do exactly that, which is why the fallback is the URL and not #f."
  (or (canonical-url url) url))

(define (same-visit? node canonical)
  (equal? (or (tree-node-field node 'canonical) (tree-node-field node 'url))
          canonical))

(define (visit-siblings history parent)
  "Return the nodes a new visit under PARENT would be a sibling of."
  (if parent
    (history-children history parent)
    (history-roots history)))

(define* (history-visit! history parent url
                         #:key (title #f) (engine #f) (at #f)
                         (canonical #f) (merge? #t))
  "Append a visit to @var{history} under @var{parent} and return its node.

@var{parent} is the id of the visit the user came from, or @code{#f} when this is
the first visit of a branch; the tree refuses a parent that names no node, so a
branch can only grow on a page that was really visited.  @var{url} is the address
that was asked for, kept verbatim: canonicalisation is araneola's (Section 4.5)
and M4-04's merge, not this module's.

@var{title} is the title the buffer had when the navigation started, usually
@code{#f} because a new page's title arrives later.  @var{engine} is the engine
that renders the page, as the protocol's string or as a symbol; it is stored as
the symbol the canonical form writes.  @var{at} is when the visit happened, in
whole seconds since the epoch; it defaults to the clock, and a test passes its
own so the s-expression it compares has no wall-clock number in it.

The node's fields are written in the canonical order -- url, canonical, title,
at, engine, visits.  @var{canonical} is the key the visit is merged by; it
defaults to `canonical-url' of @var{url}, or @var{url} itself when that is not an
http(s) address.  With @var{merge?} -- the default -- a visit whose canonical URL
matches a sibling's is not a new node: the sibling's @code{visits} rises by one
and this procedure returns that node.  The merge is Section 4.5's rule 5, and it
is what makes a redirect or a reordered query one page instead of two.  A test
that wants every navigation as its own node passes @code{#:merge? #f}.

@example
(history-visit! history #f \"https://example.org/\" #:engine \"chromium\")
@result{} the tree's first visit, with id 1
@end example"
  (require-history 'history-visit! history)
  (check-visit-url url)
  (check-visit-title title)
  (unless (or (not parent) (and (integer? parent) (> parent 0)))
    (refuse 'history-visit! "a visit's parent is an id or #f, not ~s" parent))
  (when (and parent (not (history-node history parent)))
    (refuse 'history-visit!
            "a visit's parent is a visit of this tree, and ~s is not one"
            parent))
  (let* ((moment (or at (current-time)))
         (key (or canonical (visit-canonical url))))
    (unless (and (integer? moment) (>= moment 0))
      (refuse 'history-visit!
              "a visit's time is a whole number of seconds, not ~s"
              at))
    (unless (or (not canonical) (string? canonical))
      (refuse 'history-visit!
              "a visit's canonical URL is a string or #f, not ~s"
              canonical))
    ;; Section 4.5, rule 5: a sibling whose canonical URL is the same is the same
    ;; page reached again -- a redirect, a reordered query, a re-typed address --
    ;; so its count rises by one and no node is added.  The merge never moves a
    ;; branch and never rewrites the URL that was visited: the node keeps the
    ;; spelling the person first saw, and the canonical is the key that made the
    ;; two one node.
    (let ((existing
           (and merge?
             (or ;; The page already being looked at: navigating to the same page
               ;; again (a reload, a re-typed address, a redirect back) is not a
               ;; child of itself, so it counts as a visit of that node.
               (let ((node (and parent (history-node history parent))))
                 (and node (same-visit? node key) node))
               (find (lambda (node) (same-visit? node key))
                     (visit-siblings history parent))))))
      (if existing
        (begin
          (tree-set-field! existing 'visits
                           (+ 1 (or (tree-node-field existing 'visits) 1)))
          ;; A merge may be the first time the page has a title: keep the one
          ;; that says something rather than the #f the first visit recorded.
          (when (and title
                  (not (tree-node-field existing 'title)))
            (tree-set-field! existing 'title title))
          existing)
        (tree-add! history
                   parent
                   (list (cons 'url url)
                         (cons 'canonical key)
                         (cons 'title title)
                         (cons 'at moment)
                         (cons 'engine (engine-symbol engine))
                         (cons 'visits 1)))))))

;; ====== Reading one ======

(define (history-retitle! history id title)
  "Record @var{title} on the visit @var{id} and return its node.

A page reports its title after the navigation that recorded the visit, and the
visit is the same visit: this is the one update a visit takes, so `history-chrome'
can label the row with the name the person saw instead of its address.  @var{title}
is a string or @code{#f}, the same rule `history-visit!' applies, and a visit the
tree does not hold is refused by name."
  (require-history 'history-retitle! history)
  (check-visit-title title)
  (let ((node (require-visit 'history-retitle! history id)))
    (tree-set-field! node 'title title)
    node))

(define (history-node history id)
  "Return @var{history}'s node @var{id}, or @code{#f}.

A node is a visit: its id is stable, its parent is the visit it was opened from,
and its fields carry the URL, title, time, engine and visit count.  An id the
tree does not hold answers @code{#f}, not an error."
  (require-history 'history-node history)
  (tree-node history id))

(define (require-visit procedure history id)
  (or (history-node history id)
    (refuse procedure "the visit tree holds no visit ~s" id)))

(define (history-node-id node)
  "Return @var{node}'s id, the number a buffer's visit cursor stores.

The id is the node's identity in the tree and in the canonical s-expression; two
visits to the same URL are two ids, because they are two navigations."
  (tree-node-id node))

(define (history-node-url node)
  "Return the URL @var{node} records, as the address that was asked for.

It is kept verbatim -- no canonicalisation, no redirect following, no rewriting
to a display URL -- because the engine is the authority on what it loaded and
araneola is the authority on canonical form (Section 4.5).  The start page's
visit records @code{anansi:start}, the name a person recognises, not the data
URL the engine loaded."
  (tree-node-field node 'url))

(define (history-node-canonical node)
  "Return the canonical URL @var{node} was merged by.

It is araneola's canonical identity of the URL that was visited (Section 4.5, rule
5), and it is what `history-visit!' compares to decide that two navigations are one
page.  A visit written by M1-08 -- a file from before the field existed -- answers
its URL instead, so an old history still merges by its own addresses."
  (or (tree-node-field node 'canonical) (tree-node-field node 'url)))

(define (history-node-title node)
  "Return the title @var{node} records, or @code{#f}.

A visit records the title the buffer had when the navigation began, which is
usually @code{#f}: the page reports its title later, through
@code{view.title-changed}, and `history-retitle!' writes that report onto the
same visit.  The rows `history-chrome' draws prefer this title when there is one
and the URL otherwise."
  (tree-node-field node 'title))

(define (history-node-at node)
  "Return when @var{node}'s navigation happened, in whole seconds since the epoch.

The time is the moment the core asked the engine for the page, not the moment the
load settled; a slow page is still one visit at the time the user asked for it."
  (tree-node-field node 'at))

(define (history-node-engine node)
  "Return the engine @var{node} records, as the symbol the file writes.

The buffer stores the protocol's string (@code{\"chromium\"}); the canonical form
writes a symbol (@code{chromium}) and this accessor answers that spelling, so a
report of a visit and a line of its file say the same thing."
  (tree-node-field node 'engine))

(define (history-node-visits node)
  "Return how many times @var{node} records the page being visited.

The count rises when a navigation to the same canonical URL is merged into this
node (Section 4.5, rule 5); a navigation that was not merged starts at 1.  It is
the number the visit tree's rows do not print and a report can: how often this
page was reached from this branch."
  (tree-node-field node 'visits))

;; ====== Walking one ======

(define (history-parent history id)
  "Return the visit @var{id} was opened from, or @code{#f} for a branch's root.

The parent is the page the user was on when they followed the link or asked for
the URL; it is what `back' moves to.  A root answers @code{#f}, which is the
honest answer for the first page of a session and for a tab whose history starts
where the tab did."
  (require-history 'history-parent history)
  (let ((node (require-visit 'history-parent history id)))
    (let ((parent (tree-node-parent node)))
      (and parent (history-node history parent)))))

(define (history-children history id)
  "Return the visits taken from @var{id}, oldest first.

They are the branches the user made from that page: following two links in a row
from one page makes two children, and going back and following a third makes a
third rather than replacing either.  A leaf answers the empty list."
  (require-history 'history-children history)
  (tree-children history id))

(define (history-newest-child history id)
  "Return the most recent visit taken from @var{id}, or @code{#f}.

The newest child is the last one appended, which is what `forward' moves to after
`back': forward is a cursor over the tree, not a second linear stack, so it goes
to the most recent branch below the current visit.  A leaf answers @code{#f}."
  (require-history 'history-newest-child history)
  (let ((children (history-children history id)))
    (and (pair? children) (last children))))

(define (history-roots history)
  "Return the first visits of @var{history}'s branches, oldest first.

A root is a visit with no parent: the first page a session opened, or the page a
tab started on.  A tree with no visits answers the empty list."
  (require-history 'history-roots history)
  (tree-roots history))

(define (history-path history id)
  "Return @var{history}'s visits from a root to @var{id}, inclusive.

The last element is the visit @var{id} names and the first is the root of its
branch; the list is the \"path back to the root\" a report shows.  It is what
`history-chrome' writes on its first row and what a future prompt source will
offer."
  (require-history 'history-path history)
  (tree-path history id))

(define (history-subtree history id)
  "Return @var{id} and every visit below it, in pre-order.

A visit comes before its children, oldest first, so the list is the order the
tree is drawn top to bottom: what the user did from here, branch by branch."
  (require-history 'history-subtree history)
  (tree-subtree history id))

(define (history-siblings history id)
  "Return the visits beside @var{id} in its branch, excluding @var{id} itself.

They are the other pages someone opened from the same one: the other children of
@var{id}'s parent, or the other roots when @var{id} is a root.  Oldest first.  A
visit with no siblings answers the empty list."
  (require-history 'history-siblings history)
  (let* ((node (require-visit 'history-siblings history id))
         (parent (tree-node-parent node))
         (siblings (if parent
                     (history-children history parent)
                     (history-roots history))))
    (filter (lambda (sibling)
              (not (eqv? (history-node-id sibling) (history-node-id node))))
            siblings)))

(define (history-depth history id)
  "Return how many visits lie between @var{id} and its branch's root.

A root is depth 0; the visit opened from it is depth 1.  The depth is what the
chrome rows indent by, and what a prompt source will show as a branch's distance
from where the user started."
  (require-history 'history-depth history)
  (tree-depth history id))

;; ====== The rows the chrome shows ======

;; The text a row shows for NODE: its title when the page reported one, and its
;; URL otherwise.  A title of the empty string is not a label -- a page with no
;; title and a page titled "" are the same row -- so both fall back to the URL,
;; which is always there.
(define (visit-label node)
  (let ((title (history-node-title node)))
    (if (and (string? title) (> (string-length title) 0))
      title
      (history-node-url node))))

;; One row for NODE at DEPTH, with `>` before the current visit and two spaces
;; before every other, so the marker column is the same in every row and a row's
;; text starts after its indentation.
(define (visit-row node depth current-id)
  (string-append (make-string (* 2 depth) #\space)
                 (if (eqv? (history-node-id node) current-id) "> " "  ")
                 (visit-label node)))

;; The subtree of ROOT as rows, in pre-order, with CURRENT-ID marked.  An explicit
;; stack, not a recursive walk: a long chain of visits is a legitimate history and
;; must not exhaust the interpreter's stack while it is drawn.
(define (visit-rows history root current-id)
  (let loop ((pending (list (cons root 0))) (rows '()))
    (if (null? pending)
      (reverse rows)
      (let* ((entry (car pending))
             (node (car entry))
             (depth (cdr entry)))
        (loop (append (map (lambda (child) (cons child (+ depth 1)))
                           (history-children history (history-node-id node)))
                      (cdr pending))
              (cons (visit-row node depth current-id) rows))))))

(define (history-chrome history id)
  "Return the chrome rows that show @var{id}'s place in @var{history}.

The first row is the path back to the root -- @code{path: a > b > c} -- and the
rows after it are the subtree of @var{id}'s branch point (its parent, or the
visit itself when it is a root) with @var{id} marked by @code{>}.  A row is one
line of text, indented two spaces per level; a visit is labelled by its title,
or by its URL when no title was recorded.

The rendering is a value and not a draw: the core composes the rows and a chrome
backend draws them (invariant 2).  The session leaves them in its echo area; a
window draws them from `chrome.rows' (M3-06), and the headless core writes the
rows to its transcript.  Nothing here runs on a frame or input path.

@example
(history-chrome history 3)
@result{} (\"path: anansi:start > https://example.org/\"
    \"  anansi:start\"
    \"  > https://example.org/\")
@end example"
  (require-history 'history-chrome history)
  (let* ((node (require-visit 'history-chrome history id))
         (path (history-path history id))
         (path-row (string-append
                    "path: "
                    (string-join (map visit-label path) " > ")))
         (parent (tree-node-parent node))
         ;; The branch point, not every root: the path row names one branch, and
         ;; a tree with two roots must not draw the other one under it as if it
         ;; were part of this branch.
         (root (if parent
                 (history-node history parent)
                 node)))
    (cons path-row (visit-rows history root id))))

;; ====== Retention ======
;;
;; Section 4.5, rule 6: memory is bounded, and retention is a policy applied in
;; the background, never on the input path.  The tree has no delete -- an id is a
;; cursor and a parent link, so removing one node in place would leave a hole
;; nothing else knows about -- so pruning builds the tree that should remain and
;; answers it.  The caller swaps its own reference; no reader ever sees a
;; half-pruned tree.
;;
;; A protected visit is one a buffer's cursor is on, and every ancestor of one:
;; back and forward walk the path to the root, so keeping a cursor without its
;; ancestors would keep a cursor to a visit the tree no longer holds.  Protection
;; wins over the bound: a policy that broke a live cursor would be a policy that
;; lost the user's place.

(define (all-visits history)
  (append-map (lambda (root) (history-subtree history (history-node-id root)))
              (history-roots history)))

(define (ancestors-of history id)
  (map history-node-id (history-path history id)))

(define* (history-prune history #:key (max-nodes 0) (protect '()))
  "Return @var{history} keeping at most @var{max-nodes} visits.

The newest visits are kept, and every visit in @var{protect} -- a buffer's cursor
-- with its ancestors, because a cursor whose path is gone is a cursor to nothing.
The kept nodes keep their ids, their order, their fields and their links where
both ends survive; a kept node whose parent was dropped becomes a root, which is
the shape a branch whose beginning was forgotten actually has.  @var{max-nodes}
of 0 (or less) means no bound and answers the tree unchanged.

The answer is a new tree; this procedure removes nothing in place.  A caller that
owns the tree -- the session does -- swaps its reference, and a reader holding the
old tree keeps a consistent one.  That is what makes retention safe to run on a
tick rather than on the input path.

@example
(history-node-count (history-prune history #:max-nodes 100))
@result{} 100
@end example"
  (require-history 'history-prune history)
  (unless (and (integer? max-nodes) (>= max-nodes 0))
    (refuse 'history-prune
            "a retention bound is a whole number of visits, not ~s" max-nodes))
  (unless (and (list? protect) (every (lambda (id) (and (integer? id) (> id 0))) protect))
    (refuse 'history-prune
            "the protected visits are visit ids, not ~s" protect))
  (let* ((visits (all-visits history))
         (count (length visits)))
    (if (or (zero? max-nodes) (<= count max-nodes))
      history
      (let* ((protected (delete-duplicates
                         (append-map (lambda (id)
                                       (if (history-node history id)
                                         (ancestors-of history id)
                                         '()))
                                     protect)))
             (newest (map history-node-id
                          (take-right visits (min count max-nodes))))
             (kept (delete-duplicates (append protected newest) eqv?))
             ;; Insertion order, so the pruned tree still reads oldest first.
             (ordered (filter (lambda (node) (memv (history-node-id node) kept))
                              visits)))
        (sexp->history
         (cons 'anansi-history
               (cons (list 'version 1)
                     (map (lambda (node)
                            (cons 'node
                                  (cons (list 'id (history-node-id node))
                                        (cons (list 'parent
                                                    (let ((parent (tree-node-parent node)))
                                                      (and parent
                                                        (memv parent kept)
                                                        parent)))
                                              (map (lambda (field)
                                                     (list (car field) (cdr field)))
                                                   (tree-node-fields node))))))
                          ordered))))))))

;; ====== The canonical s-expression ======

(define (history->sexp history)
  "Return @var{history} as its canonical s-expression, a datum.

The shape is Section 4.5's versioned adjacency list, with this module's fields:
@code{url}, @code{title}, @code{at}, @code{engine} and @code{visits}, in that
order, and a @code{(version 1)} clause after the kind.  Ids and insertion order
are preserved, so a cursor that named a visit before the write names the same
visit after the read.

The result is a value, not a file: M4-02 writes it atomically and
@code{--export-history} prints it."
  (require-history 'history->sexp history)
  (tree->sexp history))

(define (sexp->history datum)
  "Return the visit tree @var{datum} describes, refusing a tree of another kind.

@var{datum} is what `history->sexp' writes.  Every link is checked by
@code{sexp->tree}, and the kind is checked here, so a bookmark tree's file loaded
as history is refused by name instead of becoming a visit tree with URLs where
folders were."
  (let ((tree (sexp->tree datum)))
    (unless (eq? (tree-kind tree) %kind)
      (refuse 'sexp->history
              "the tree ~s is not a visit tree; a visit tree is ~s"
              (tree-kind tree)
              %kind))
    tree))
