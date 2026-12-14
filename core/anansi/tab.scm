;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Tabs and the workspace that holds them (README.org, Section 4.6; task M1-09).
;;
;; A tab is a slot in the layout: it owns one frame, and the frame owns the split
;; tree and the buffers its panes show.  A workspace holds a *forest* of tabs, so
;; switching tabs destroys nothing -- the hidden tab keeps its frame, its windows,
;; its views, its buffers and their scroll anchors, and the session only tells the
;; host which views are visible.  M1-10 adds the tab's lifecycle: a tab is `live`
;; while its views are attached, `crashed` while it shows the crash page, and
;; `unloaded` after the session released its views and kept the frame, buffer,
;; cursor and variables for the next activation.  Groups, collapse state and the
;; four strip layouts still belong to M2-08/M2-09.
;;
;; *Lifecycle is the tab's, not the buffer's.*  A buffer's load state says what
;; happened to a document -- started, finished, failed -- while the tab says
;; whether an engine is still holding it.  An unloaded tab keeps a finished
;; buffer's URL and title; deriving the tab state from the load state would make
;; an evicted page and a never-navigated one the same thing.
;;
;; *Why the forest is a flat vector with parent ids.*  The visit tree uses the same
;; shape for the same reason: an id, a parent and an order are enough to answer
;; every question v0 asks (order, depth, children, where a new tab goes), and they
;; are what a later s-expression restore can write without a reader decision.  The
;; vector is insertion order; `workspace-tabs' turns it into the tree order the
;; strip and `tab-next' walk: roots first (pinned roots before the rest), each
;; followed by its children in insertion order.
;;
;; *Pinning is a flag and an order rule, not a move.*  A pinned root stays at the
;; front of the strip; its frame, its view and its children do not change.  A tab
;; that is already a child cannot be pinned in v0, because "outside groups" has no
;; meaning until groups exist (M2-10) and silently reparenting it would rewrite
;; where the page came from.
;;
;; *The strip is a value with one revision.*  `workspace-strip' composes the rows
;; -- id, title, active, pinned, depth -- and `workspace-strip-revision' counts the
;; changes that can change them.  Reading the strip never bumps the revision, and
;; neither does activating the tab that is already active; a title or a navigation
;; is recorded with `workspace-touch!' because the title lives on the buffer and
;; not on the tab.  The session publishes the rows as one `tab.strip` event only
;; when a rendered row differs from the last snapshot, and the host's chrome bar
;; draws them; the revision is the ordering number that travels with the rows.
;;
;; *Closing is deliberately narrow in v0.*  A tab with children is refused rather
;; than silently taking its subtree with it: closing a subtree and the reopen stack
;; are M2-08's, and "never silently discards children" (Section 4.6, rule 5) is a
;; promise that starts before the feature that makes it undoable.  The last tab is
;; refused too, because a workspace with no tab has nowhere to put the next page;
;; the window's own close command is how a session ends.
;;
;; Like the frame and the visit tree, this module is a value and the procedures
;; around it: no socket, no file, no timer, no global, and every refusal is a
;; `tab-error` naming the procedure and the values.  Nothing here knows what a
;; view handle or an engine is; the session sends the messages a switch implies.

(define-module (anansi tab)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (anansi buffer)
  #:use-module (anansi window)
  #:use-module (anansi frame)
  #:export (make-tab
            tab?
            tab-id
            tab-parent
            tab-frame
            tab-buffer
            tab-title
            tab-load-state
            tab-pinned?
            tab-lifecycle
            make-workspace
            workspace-rebuild
            workspace?
            workspace-tab
            workspace-tab-count
            workspace-tabs
            workspace-active-tab
            workspace-tab-depth
            workspace-tab-of-buffer
            workspace-add!
            workspace-activate!
            workspace-next
            workspace-previous
            workspace-move!
            workspace-pin!
            workspace-set-lifecycle!
            workspace-close-survivor
            workspace-unload-survivor
            workspace-close!
            workspace-touch!
            workspace-strip
            workspace-strip-revision
            strip-row?
            strip-row-tab-id
            strip-row-title
            strip-row-active?
            strip-row-pinned?
            strip-row-depth
            strip-row-lifecycle))

;; Raise a `tab-error` naming the refusing procedure and the sentence a human
;; reads.  A tab mistake is its own layer -- a parent that is not a tab is not a
;; bad frame -- so a caller can catch this key and nothing else's.
(define (refuse procedure message . arguments)
  (apply scm-error 'tab-error procedure message arguments (list #f)))

;; ====== One tab ======

;; A tab: its id, the parent it was opened from (`#f' for a root), the frame it
;; shows, whether it is pinned, and its lifecycle.  The frame is mutable state the
;; tab owns; the parent is fixed in v0 because re-parenting is M2-08's
;; `tab-move'.
(define-record-type <tab>
  (%make-tab id parent frame pinned lifecycle)
  %tab?
  (id %tab-id)
  (parent %tab-parent)
  (frame %tab-frame)
  (pinned %tab-pinned? %set-tab-pinned!)
  (lifecycle %tab-lifecycle %set-tab-lifecycle!))

;; The record's own accessors are private (`%tab-id' and the rest) and the
;; public ones below are documented wrappers, the same shape `(anansi buffer)'
;; uses, so no export is an undocumented procedure `define-record-type' generated.
(define (tab? value)
  "Return @code{#t} when @var{value} is a tab."
  (%tab? value))

(define (tab-id tab)
  "Return @var{tab}'s id, the core's positive whole number for the tab."
  (%tab-id tab))

(define (tab-parent tab)
  "Return the id of the tab @var{tab} was opened from, or @code{#f} for a root."
  (%tab-parent tab))

(define (tab-frame tab)
  "Return the frame @var{tab} shows, the split tree the tab owns."
  (%tab-frame tab))

(define (tab-pinned? tab)
  "Return @code{#t} when @var{tab} is pinned to the front of the strip."
  (%tab-pinned? tab))

(define (tab-lifecycle tab)
  "Return @var{tab}'s lifecycle: @code{live}, @code{unloaded} or @code{crashed}."
  (%tab-lifecycle tab))

;; The three states a tab can be in.  `live' is a tab with attached views,
;; `unloaded' is one whose views the session released while keeping its buffer,
;; and `crashed' is one showing the core's crash page after its renderer ended.
(define %tab-lifecycles
  '(live unloaded crashed))

(define (check-lifecycle procedure value)
  (unless (memq value %tab-lifecycles)
    (refuse procedure
            "~s is not a tab lifecycle; the three are ~s"
            value
            %tab-lifecycles))
  value)

;; The buffer the tab's title is about: the focused window's.  A tab always has a
;; frame with one focused window, but a window may have no buffer yet (a frame is
;; built before the first page), so `#f' is a real answer here.
(define (tab-buffer tab)
  "Return the buffer shown by @var{tab}'s focused window, or @code{#f}.

The tab's title, load state and address are its focused buffer's, which is the
pane a person is reading and the one the strip names.  A tab built before its
first page answers @code{#f} rather than inventing a buffer."
  (let ((window (frame-focus (tab-frame tab))))
    (and window (window-buffer window))))

(define (tab-title tab)
  "Return the title @var{tab} shows in the strip.

The focused buffer's title when the page reported one, its URL when it has an
address but no title yet, and @code{\"New tab\"} when it has neither.  The title is
read from the buffer every time and never copied: the tab cannot disagree with
the page it is showing."
  (let ((buffer (tab-buffer tab)))
    (cond
      [(not buffer) "New tab"]
      [(and (string? (buffer-title buffer))
         (> (string-length (buffer-title buffer)) 0))
       (buffer-title buffer)]
      [(buffer-url buffer) (buffer-url buffer)]
      [else "New tab"])))

(define (tab-load-state tab)
  "Return the load state of @var{tab}'s focused buffer.

It is a buffer's state, read through the tab; a tab with no buffer answers
@code{unloaded}, the same state a buffer nobody navigated has."
  (let ((buffer (tab-buffer tab)))
    (if buffer (buffer-load-state buffer) 'unloaded)))

;; A tab is always built by its workspace, which mints the id and owns the
;; parent check; `make-tab' is exported so a test or a mode can ask whether a
;; value is one without reaching for a record predicate, but the id and frame are
;; checked here too rather than trusted.
(define (check-id procedure value)
  (unless (and (integer? value) (> value 0))
    (refuse procedure "a tab's id is a positive whole number, not ~s" value))
  value)

(define (check-frame procedure value)
  (unless (frame-record? value)
    (refuse procedure "a tab owns a frame, and ~s is not one" value))
  value)

(define (check-parent procedure value)
  (unless (or (not value) (and (integer? value) (> value 0)))
    (refuse procedure "a tab's parent is an id or #f, not ~s" value))
  value)

(define* (make-tab #:key (id 1) (parent #f) (frame #f) (pinned #f) (lifecycle 'live))
  "Return a tab with @var{id}, @var{parent}, @var{frame}, @var{pinned} and
@var{lifecycle}.

Tabs are normally made by `workspace-add!', which mints the id and checks the
parent against the workspace; this constructor is the value-level equivalent a
test or a restore can use.  @var{frame} is required and is a frame record, and
@var{lifecycle} is @code{live}, @code{unloaded} or @code{crashed}."
  (check-id 'make-tab id)
  (check-parent 'make-tab parent)
  (%make-tab id parent (check-frame 'make-tab frame) (and pinned #t)
             (check-lifecycle 'make-tab lifecycle)))

;; ====== The workspace ======

;; The forest: its tabs in insertion order, the active tab's id, the next id to
;; mint, and the revision that orders strip mutations.  The tabs vector is the
;; only ordered store; parents and children are ids into it.
(define-record-type <workspace>
  (%make-workspace tabs active next-id revision)
  %workspace?
  (tabs %workspace-tabs %set-workspace-tabs!)
  (active %workspace-active %set-workspace-active!)
  (next-id %workspace-next-id %set-workspace-next-id!)
  (revision %workspace-revision %set-workspace-revision!))

(define (workspace? value)
  "Return @code{#t} when @var{value} is a workspace."
  (%workspace? value))

;; The vector with VALUE appended.  A workspace has tens of tabs, not thousands,
;; and a copy keeps the order obvious (the visit tree makes the same trade).
(define (vector-append vector value)
  (let* ((size (vector-length vector))
         (grown (make-vector (+ size 1))))
    (vector-move-left! vector 0 size grown 0)
    (vector-set! grown size value)
    grown))

;; The vector without the tab called ID, in insertion order.  ID is known to be
;; present: every caller has just looked it up.
(define (vector-without vector id)
  (list->vector
   (filter (lambda (tab) (not (eqv? (tab-id tab) id)))
           (vector->list vector))))

(define (workspace-tab workspace id)
  "Return the tab of @var{workspace} called @var{id}, or @code{#f}.

A workspace's tabs are values, and this is the lookup a command does before it
changes one.  An id the workspace does not hold is @code{#f}, the same answer a
hash table gives; the procedures that change state refuse it by name."
  (unless (workspace? workspace)
    (refuse 'workspace-tab "a workspace is needed here, not ~s" workspace))
  (find (lambda (tab) (eqv? (tab-id tab) id))
        (vector->list (%workspace-tabs workspace))))

(define (require-tab procedure workspace id)
  (or (workspace-tab workspace id)
    (refuse procedure "the workspace holds no tab called ~s" id)))

(define (workspace-tab-count workspace)
  "Return how many tabs @var{workspace} holds.

Every tab counts, including the children of a tab; closing a parent is refused in
v0 until the reopen stack exists (M2-08), so this is the forest's size."
  (unless (workspace? workspace)
    (refuse 'workspace-tab-count "a workspace is needed here, not ~s" workspace))
  (vector-length (%workspace-tabs workspace)))

;; The tabs whose parent is PARENT (`#f' for roots), in insertion order.
(define (children-of tabs parent)
  (filter (lambda (tab) (eqv? (tab-parent tab) parent))
          (vector->list tabs)))

;; The tab forest in the order the strip and `tab-next' walk it: roots first, and
;; a pinned root before an unpinned one, each followed by its children in
;; insertion order.  Children are not reordered by pinning: a child cannot be
;; pinned in v0, and a parent's place already carries its subtree.
(define (ordered-tabs workspace)
  (let ((tabs (%workspace-tabs workspace)))
    (let walk ((parent #f))
      (let ((children (children-of tabs parent)))
        (if parent
          (append-map (lambda (tab) (cons tab (walk (tab-id tab)))) children)
          (append (append-map (lambda (tab) (cons tab (walk (tab-id tab))))
                              (filter tab-pinned? children))
                  (append-map (lambda (tab) (cons tab (walk (tab-id tab))))
                              (filter (lambda (tab) (not (tab-pinned? tab)))
                                      children))))))))

(define (workspace-tabs workspace)
  "Return every tab of @var{workspace} in strip order.

Strip order is the forest's pre-order: a root, then its children (each followed
by its own), then the next root.  A pinned root comes before an unpinned one;
siblings keep the order they were opened in.  The answer is a fresh list of the
tab records, so a caller may sort or shorten it without changing the workspace."
  (unless (workspace? workspace)
    (refuse 'workspace-tabs "a workspace is needed here, not ~s" workspace))
  (ordered-tabs workspace))

(define (workspace-active-tab workspace)
  "Return the tab @var{workspace} is showing.

The active tab is the one whose frame the session lays out and whose focused
buffer commands act on; it is never @code{#f} for a workspace `make-workspace'
built, because a workspace always has at least one tab."
  (unless (workspace? workspace)
    (refuse 'workspace-active-tab "a workspace is needed here, not ~s" workspace))
  (require-tab 'workspace-active-tab workspace (%workspace-active workspace)))

(define (workspace-tab-depth workspace tab)
  "Return how many parents the tab @var{tab} has in @var{workspace}.

A root is 0 and a child of a root is 1; the strip uses the number for its
indentation when the tree layout arrives (M2-09).  @var{tab} is a tab record or
its id, and a tab the workspace does not hold is refused."
  (unless (workspace? workspace)
    (refuse 'workspace-tab-depth "a workspace is needed here, not ~s" workspace))
  (let ((current (if (tab? tab)
                   (require-tab 'workspace-tab-depth workspace (tab-id tab))
                   (require-tab 'workspace-tab-depth workspace tab))))
    (let loop ((tab current) (depth 0))
      (let ((parent-id (tab-parent tab)))
        (if parent-id
          (loop (require-tab 'workspace-tab-depth workspace parent-id)
                (+ depth 1))
          depth)))))

(define (workspace-tab-of-buffer workspace buffer)
  "Return the first tab of @var{workspace} with a window showing @var{buffer}.

The title and load state of that buffer are what the tab's strip row draws, so
the session touches the tab when a page reports a new title.  A buffer in no
window of the workspace answers @code{#f}; one buffer shown in two tabs answers
the first in strip order, which is the one whose row is read first."
  (unless (workspace? workspace)
    (refuse 'workspace-tab-of-buffer "a workspace is needed here, not ~s" workspace))
  (unless (buffer? buffer)
    (refuse 'workspace-tab-of-buffer "a buffer is needed here, not ~s" buffer))
  (find (lambda (tab)
          (find (lambda (window) (eq? (window-buffer window) buffer))
                (frame-windows (tab-frame tab))))
        (workspace-tabs workspace)))

;; ====== Building and changing one ======

(define (workspace-rebuild tabs active)
  "Return a workspace holding @var{tabs}, with @var{active} as the shown one.

@var{tabs} is a list of @code{(id parent frame pinned lifecycle)} specs in the
order the strip draws them, and @var{active} the id of the tab the window shows.
This is the constructor a *restore* uses: `workspace-add!' mints ids and always
makes a live tab, because a new tab is a new tab, while a saved session has to
come back with the ids its views and cursors were written under, the parent each
tab was opened from, its pin and whether it was live or unloaded.

Every spec is checked: ids are positive and unique, a parent names a tab in the
same list, the active id names one of them, and a lifecycle is one of the three
the strip draws.  A session that cannot be rebuilt is refused by name rather
than restored into a forest with an orphan or a tab nobody can activate.

@example
(workspace-rebuild (list (list 1 #f frame #f 'live)) 1)
@result{} a workspace with one live, active tab
@end example"
  (unless (and (list? tabs) (pair? tabs))
    (refuse 'workspace-rebuild "a workspace needs at least one tab"))
  (let* ((tabs (map (lambda (spec)
                      (unless (and (list? spec) (= (length spec) 5))
                        (refuse
                         'workspace-rebuild
                         "a tab spec is (id parent frame pinned lifecycle), not ~s"
                         spec))
                      spec)
                    tabs))
         (ids (map car tabs)))
    (let loop ((rest ids) (seen '()))
      (unless (null? rest)
        (check-id 'workspace-rebuild (car rest))
        (when (memv (car rest) seen)
          (refuse 'workspace-rebuild
                  "the tab id ~s appears twice" (car rest)))
        (loop (cdr rest) (cons (car rest) seen))))
    (for-each (lambda (spec)
                (let ((parent (cadr spec)))
                  (when (and parent (not (memv parent ids)))
                    (refuse 'workspace-rebuild
                            "the tab ~s names the parent ~s, which is not in the session"
                            (car spec) parent))))
              tabs)
    (unless (memv active ids)
      (refuse 'workspace-rebuild
              "the active tab ~s is not one of the session's tabs" active))
    (let* ((nodes (map (lambda (spec)
                         (%make-tab (car spec)
                                    (cadr spec)
                                    (caddr spec)
                                    (and (cadddr spec) #t)
                                    (check-lifecycle 'workspace-rebuild
                                                     (car (cddddr spec)))))
                       tabs))
           (next (apply max (map (lambda (spec) (+ 1 (car spec))) tabs))))
      (%make-workspace (list->vector nodes) active next 1))))

(define* (make-workspace #:key (frame #f))
  "Return a workspace holding one tab that shows @var{frame}.

@var{frame} is required: a workspace is a place to put layouts, and a fresh one
an empty frame would make every caller special-case its first tab.  The tab's id
is 1, it is a root, and it is active; the strip's first revision is 1, so a
renderer that starts at 0 sees a change."
  (check-frame 'make-workspace frame)
  (%make-workspace (vector (%make-tab 1 #f frame #f 'live)) 1 2 1))

(define (require-workspace procedure value)
  (unless (workspace? value)
    (refuse procedure "a workspace is needed here, not ~s" value))
  value)

(define* (workspace-add! workspace parent frame #:key (pinned #f))
  "Add a tab for @var{frame} under @var{parent} and return it.

@var{parent} is the id of the tab the new one was opened from, or @code{#f} for
a new root; a parent the workspace does not hold is refused by name, so a tree
cannot grow an orphan.  The new tab gets the next id and is *not* activated: the
session decides that from `open-new-tab-policy' and the engine's disposition, and
a background tab is added without becoming the one the user sees."
  (require-workspace 'workspace-add! workspace)
  (check-frame 'workspace-add! frame)
  (when parent
    (require-tab 'workspace-add! workspace parent))
  (let* ((id (%workspace-next-id workspace))
         (tab (%make-tab id parent frame (and pinned #t) 'live)))
    (%set-workspace-tabs! workspace
                          (vector-append (%workspace-tabs workspace) tab))
    (%set-workspace-next-id! workspace (+ id 1))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    tab))

(define (workspace-activate! workspace id)
  "Make the tab @var{id} the active one and return it.

Activating the tab that is already active changes nothing and bumps nothing: a
no-op switch is not a strip change, and the publisher compares rendered rows
rather than the revision alone."
  (require-workspace 'workspace-activate! workspace)
  (let ((tab (require-tab 'workspace-activate! workspace id)))
    (unless (eqv? (%workspace-active workspace) id)
      (%set-workspace-active! workspace id)
      (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace))))
    tab))

;; The tab after TAB in strip order, wrapping at the end.  A workspace with one
;; tab answers that tab; the caller compares ids and sends nothing.
(define (neighbour workspace tab step)
  (let* ((tabs (workspace-tabs workspace))
         (position (list-index (lambda (other) (eqv? (tab-id other) (tab-id tab)))
                               tabs)))
    (list-ref tabs (modulo (+ position step) (length tabs)))))

(define (workspace-next workspace)
  "Return the tab after @var{workspace}'s active tab in strip order, wrapping.

The tab is returned, not activated: the session owns the messages a switch sends
and decides whether the active tab really changes (it does not when a workspace
has one tab)."
  (neighbour workspace (workspace-active-tab workspace) 1))

(define (workspace-previous workspace)
  "Return the tab before @var{workspace}'s active tab in strip order, wrapping."
  (neighbour workspace (workspace-active-tab workspace) -1))

(define (workspace-move! workspace id offset)
  "Move the tab @var{id} by @var{offset} places among its siblings and return it.

@var{offset} is a whole number: positive moves the tab later, negative earlier,
and a move past either end stops at that end.  Only siblings reorder, so a tab's
children move with it as a subtree without being touched.  A move that changes
nothing (zero, or already at the edge) bumps no revision.  Roots move among roots
of the same pinning state: a pinned root cannot cross into the unpinned run, and
an unpinned root cannot cross into the pinned one, because the strip's pin rule
would ignore that part of the move and still claim a redraw."
  (require-workspace 'workspace-move! workspace)
  (unless (integer? offset)
    (refuse 'workspace-move! "a tab's move is a whole number of places, not ~s" offset))
  (let* ((tab (require-tab 'workspace-move! workspace id))
         (all (children-of (%workspace-tabs workspace) (tab-parent tab)))
         (siblings (if (tab-parent tab)
                     all
                     (filter (lambda (other)
                               (eq? (tab-pinned? other) (tab-pinned? tab)))
                             all)))
         (position (list-index (lambda (other) (eqv? (tab-id other) id)) siblings))
         (target (max 0 (min (- (length siblings) 1) (+ position offset)))))
    (unless (= position target)
      (let* ((rest (filter (lambda (other) (not (eqv? (tab-id other) id))) siblings))
             (moved (append (take rest target)
                            (list tab)
                            (drop rest target)))
             ;; Rebuild the flat vector by replacing the sibling entries in
             ;; place, in their new order: a sibling's child may sit between two
             ;; of its aunts, so the run is not contiguous and cannot be cut
             ;; out as a block.  Every other tab keeps its position.
             (old (vector->list (%workspace-tabs workspace)))
             (siblings? (lambda (other)
                          (memv (tab-id other) (map tab-id siblings))))
             (rebuilt
              (let loop ((rest old) (queue moved) (out '()))
                (cond
                  [(null? rest) (reverse out)]
                  [(siblings? (car rest))
                   (loop (cdr rest) (cdr queue) (cons (car queue) out))]
                  [else (loop (cdr rest) queue (cons (car rest) out))]))))
        (%set-workspace-tabs! workspace (list->vector rebuilt))
        (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))))
    tab))

(define (workspace-pin! workspace id)
  "Toggle whether the tab @var{id} is pinned, and return it.

Only a root can be pinned in v0: pinned tabs stay at the front of the strip
outside groups (Section 4.6), and a child already has a place under its parent.
Pinning changes the order rule, not the forest, so no frame, view or page moves;
the revision tells the strip to redraw."
  (require-workspace 'workspace-pin! workspace)
  (let ((tab (require-tab 'workspace-pin! workspace id)))
    (when (tab-parent tab)
      (refuse 'workspace-pin!
              "the tab ~s is a child of ~s, and only a root tab can be pinned in v0"
              id
              (tab-parent tab)))
    (%set-tab-pinned! tab (not (tab-pinned? tab)))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    tab))

(define (workspace-set-lifecycle! workspace id lifecycle)
  "Set the lifecycle of the tab @var{id} and return it.

@var{lifecycle} is @code{live}, @code{unloaded} or @code{crashed}.  The session
writes this when an engine crashes, when a tab is unloaded, and when activation
has recreated its views; it is not a setting a mode changes.  Setting the state
a tab already has changes nothing and bumps no revision, because the strip would
draw the same row.  Any real change bumps the strip revision, because the
lifecycle is part of the row a person sees."
  (require-workspace 'workspace-set-lifecycle! workspace)
  (check-lifecycle 'workspace-set-lifecycle! lifecycle)
  (let ((tab (require-tab 'workspace-set-lifecycle! workspace id)))
    (unless (eq? (tab-lifecycle tab) lifecycle)
      (%set-tab-lifecycle! tab lifecycle)
      (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace))))
    tab))

(define (workspace-close-check! workspace id)
  "Refuse when the tab @var{id} cannot be closed, and return that tab.

This is the same check `workspace-close!' makes, separated so a caller that has
to destroy host state first can ask before it does.  A tab with children is
refused, because closing a subtree and making it undoable is M2-08's job and v0
must not silently discard a branch.  The last tab is refused too: a workspace
with no layout has nowhere to put a page."
  (require-workspace 'workspace-close-check! workspace)
  (let ((tab (require-tab 'workspace-close-check! workspace id)))
    (when (> (workspace-tab-count workspace) 1)
      (when (find (lambda (other) (eqv? (tab-parent other) id))
                  (vector->list (%workspace-tabs workspace)))
        (refuse 'workspace-close-check!
                (string-append
                 "the tab ~s has children; closing a subtree is M2-08's and "
                 "this tab would silently discard them")
                id)))
    (when (= (workspace-tab-count workspace) 1)
      (refuse 'workspace-close-check!
              (string-append
               "the workspace has one tab, and a workspace with no tab has nowhere "
               "to put a page")))
    tab))

(define (workspace-close-survivor workspace id)
  "Return the tab that would become active if @var{id} closed now.

This is the survivor rule on its own, before any state changes: when the active
tab closes, the tab before it in strip order becomes active (or the next one
when it was first); closing another tab leaves the active tab where it is.  It
runs the close check first, so a caller that has to move the host to the survivor
before it destroys the closing tab's views can ask without guessing."
  (require-workspace 'workspace-close-survivor workspace)
  (workspace-close-check! workspace id)
  (if (eqv? (tab-id (workspace-active-tab workspace)) id)
    (let* ((order (workspace-tabs workspace))
           (position (list-index (lambda (other) (eqv? (tab-id other) id)) order))
           (before (and (> position 0) (list-ref order (- position 1)))))
      (or before
        (list-ref order (if (< (+ position 1) (length order))
                          (+ position 1)
                          0))))
    (workspace-active-tab workspace)))

(define (workspace-unload-survivor workspace id)
  "Return the tab that becomes active when @var{id} is unloaded.

This is the close survivor rule without close's parent refusal: an unload keeps
the tab's frame and children, so a parent can be unloaded, but the tab before it
in strip order still becomes active, and the next tab takes over when the
unloaded tab was first.  Unloading a tab that is not active leaves the active tab
where it is, as closing one does.  The last tab is refused here too, because a
workspace with no tab has nowhere to put the window."
  (require-workspace 'workspace-unload-survivor workspace)
  (require-tab 'workspace-unload-survivor workspace id)
  (when (= (workspace-tab-count workspace) 1)
    (refuse 'workspace-unload-survivor
            (string-append
             "the workspace has one tab, and there is no tab to switch to "
             "while it is unloaded")))
  (if (eqv? (tab-id (workspace-active-tab workspace)) id)
    (let* ((order (workspace-tabs workspace))
           (position (list-index (lambda (other) (eqv? (tab-id other) id)) order))
           (before (and (> position 0) (list-ref order (- position 1)))))
      (or before (list-ref order 1)))
    (workspace-active-tab workspace)))

(define (workspace-close! workspace id)
  "Close the tab @var{id} and return the tab that becomes active.

A tab with children is refused, because closing a subtree and making it
undoable is M2-08's job and v0 must not silently discard a branch.  The last tab
is refused too: a workspace with no layout has nowhere to put a page.  When the
closed tab was active, `workspace-close-survivor' picks the tab that takes over:
the one before it in strip order, or the next one when it was first.  The
revision moves either way."
  (require-workspace 'workspace-close! workspace)
  ;; The survivor rule asks the same close check, so a close that reaches the
  ;; mutation has already been refused or allowed exactly once here.
  (let* ((active? (eqv? (%workspace-active workspace) id))
         (survivor (workspace-close-survivor workspace id)))
    (%set-workspace-tabs! workspace (vector-without (%workspace-tabs workspace) id))
    (when active?
      (%set-workspace-active! workspace (tab-id survivor)))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    (require-tab 'workspace-close! workspace (%workspace-active workspace))))

(define (workspace-touch! workspace)
  "Record that something the strip draws changed, and return @var{workspace}.

A tab's title, URL and load state live on its buffer, not on the tab, so the
session calls this after a page renames itself or a navigation commits.  It is
the only way the revision moves without a tab operation, and it exists so that a
reader can never mistake \"I looked at the strip\" for \"the strip changed\"."
  (require-workspace 'workspace-touch! workspace)
  (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
  workspace)

;; ====== The horizontal strip ======

;; One row of the strip.  It is a value, not text: the horizontal layout and the
;; tree layouts (M2-09) differ in how they draw a row, not in what a row is, and
;; the host's chrome bar is handed rows rather than strings.  The lifecycle is a
;; symbol here and a lowercase string on the wire; the host draws it as a marker
;; without ever choosing it.
(define-record-type <strip-row>
  (%make-strip-row tab-id title active? pinned? depth lifecycle)
  %strip-row?
  (tab-id %strip-row-tab-id)
  (title %strip-row-title)
  (active? %strip-row-active?)
  (pinned? %strip-row-pinned?)
  (depth %strip-row-depth)
  (lifecycle %strip-row-lifecycle))

(define (strip-row? value)
  "Return @code{#t} when @var{value} is a strip row."
  (%strip-row? value))

(define (strip-row-tab-id row)
  "Return the id of the tab @var{row} draws."
  (%strip-row-tab-id row))

(define (strip-row-title row)
  "Return the title @var{row} draws: the focused buffer's, never copied."
  (%strip-row-title row))

(define (strip-row-active? row)
  "Return @code{#t} when @var{row} is the tab the core made current."
  (%strip-row-active? row))

(define (strip-row-pinned? row)
  "Return @code{#t} when the tab @var{row} draws is pinned."
  (%strip-row-pinned? row))

(define (strip-row-depth row)
  "Return how far @var{row} is nested under a parent, 0 for a root."
  (%strip-row-depth row))

(define (strip-row-lifecycle row)
  "Return @var{row}'s tab lifecycle: @code{live}, @code{unloaded} or @code{crashed}."
  (%strip-row-lifecycle row))

(define (workspace-strip workspace)
  "Return @var{workspace}'s horizontal strip as a list of rows, top to bottom.

Each row is a `strip-row' carrying the tab's id, the title `tab-title' answers
with, whether it is active, whether it is pinned, and its depth.  The order is
`workspace-tabs' order: the tree flattened, with a pinned root first.  Reading
the strip changes nothing and bumps no revision."
  (require-workspace 'workspace-strip workspace)
  (let ((active (%workspace-active workspace)))
    (map (lambda (tab)
           (%make-strip-row (tab-id tab)
                            (tab-title tab)
                            (eqv? (tab-id tab) active)
                            (tab-pinned? tab)
                            (workspace-tab-depth workspace tab)
                            (tab-lifecycle tab)))
         (ordered-tabs workspace))))

(define (workspace-strip-revision workspace)
  "Return the number that orders @var{workspace}'s strip mutations.

It starts at 1 and moves on every add, activate, close, move, pin and
`workspace-touch!', and does not move when a reader asks for the strip or when
the active tab is activated again.  It is the ordering number that travels with
a snapshot; it is not a promise that a row changed, because a report can touch a
row and leave its text alone.  The publisher compares the rows it would draw and
sends nothing when they are equal, so an equal revision still names the same
strip (Section 4.6, \"drawn from the same declarative diff as the mode line\")."
  (require-workspace 'workspace-strip-revision workspace)
  (%workspace-revision workspace))
