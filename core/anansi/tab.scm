;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Tabs, groups and the workspace that holds them (README.md, the tabs; task
;; M1-09, M2-08).  A tab is a slot in the layout: it owns one frame, and the
;; frame owns the split tree and the buffers its panes show.  A workspace holds
;; a forest of tabs and groups: tabs keep their frame, buffers, views and scroll
;; anchors while hidden, and groups are named interior nodes that own tabs
;; without owning engine state.  Collapse state is a flag on a tab or group and
;; hides its descendants from the strip and from `tab-next'.
;;
;; *The flat store with parent ids.*  Tabs and groups are values with an id, a
;; parent id (another tab or group, or #f for a root) and a flag whether their
;; children are collapsed.  One vector keeps insertion order, and the tree
;; order is a walk by parent id: roots first (pinned root tabs before the rest),
;; each node followed by its children in insertion order.  A group costs no
;; frame and no view, so moving a tab into or out of one never reloads a page.
;;
;; *Pinning is an order rule, not a move.*  A pinned root tab stays before the
;; other roots and outside groups; its frame and children do not change.  A
;; child or a group cannot be pinned because "outside groups" would have no
;; meaning, and a pinned root cannot be reparented into a group.
;;
;; *Closing is undoable.*  Closing a tab or a group removes its whole subtree
;; and hands the branch to the session's reopen stack; the last tab is still
;; refused because a workspace with no tab has nowhere to put the next page.
;; `workspace-close-check!' and `workspace-close-survivor' are the rules on
;; their own, before host state moves, and `workspace-remove-subtree!' is the
;; mutation.  A subtree close never silently drops a child.
;;
;; *Groups are data.*  A group has a name, a colour name from the fixed palette
;; and a collapse flag.  The strip row for a tab inside a group carries that
;; group's id, name and colour, and a group's own row is a strip row of kind
;; `group', so the host draws group headers and indentation without knowing the
;; tab model.  Collapsed nodes hide their descendants from the strip and from
;; `workspace-visible-tabs'; `workspace-tabs' still answers every tab, which is
;; what the session's lifecycle and session-file code walk.
;;
;; Like the frame and the visit tree, this module is a value and the procedures
;; around it: no socket, no file, no timer, no global, and every refusal is a
;; `tab-error' naming the procedure and the values.  Nothing here knows what a
;; view handle or an engine is; the session sends the messages a command implies.

(define-module (anansi tab)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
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
            tab-name
            tab-collapsed?
            make-tab-group
            tab-group?
            tab-group-id
            tab-group-parent
            tab-group-name
            tab-group-color
            tab-group-collapsed?
            make-workspace
            workspace-rebuild
            workspace-rebuild-nodes
            workspace?
            workspace-node
            workspace-tab
            workspace-group
            workspace-groups
            workspace-nodes
            workspace-tab-count
            workspace-group-count
            workspace-tabs
            workspace-visible-tabs
            workspace-active-tab
            workspace-tab-depth
            workspace-node-depth
            workspace-tab-of-buffer
            workspace-add!
            workspace-add-group!
            workspace-activate!
            workspace-next
            workspace-previous
            workspace-move!
            workspace-reparent!
            workspace-pin!
            workspace-set-lifecycle!
            workspace-rename-tab!
            workspace-rename-group!
            workspace-toggle-collapse!
            workspace-reveal!
            workspace-subtree-nodes
            workspace-subtree-tabs
            workspace-close-check!
            workspace-close-survivor
            workspace-unload-survivor
            workspace-remove-subtree!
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
            strip-row-lifecycle
            strip-row-kind
            strip-row-collapsed?
            strip-row-has-children?
            strip-row-color
            strip-row-group-id
            strip-row-group-name
            strip-row-group-color))

;; Raise a `tab-error` naming the refusing procedure and the sentence a human
;; reads.  A tab mistake is its own layer -- a parent that is not a node is not
;; a bad frame -- so a caller can catch this key and nothing else's.
(define (refuse procedure message . arguments)
  (apply scm-error 'tab-error procedure message arguments (list #f)))

;; ====== One tab and one group ======

;; A tab: its id, the node it hangs from (`#f' for a root), the frame it shows,
;; whether it is pinned, its lifecycle, an optional custom name and whether its
;; children are collapsed.  The parent is mutable because re-parenting is a
;; tab-tree operation, not a new tab.
(define-record-type <tab>
  (%make-tab id parent frame pinned lifecycle name collapsed)
  %tab?
  (id %tab-id)
  (parent %tab-parent %set-tab-parent!)
  (frame %tab-frame)
  (pinned %tab-pinned? %set-tab-pinned!)
  (lifecycle %tab-lifecycle %set-tab-lifecycle!)
  (name %tab-name %set-tab-name!)
  (collapsed %tab-collapsed? %set-tab-collapsed!))

;; A group: a named, coloured interior node of the tab tree.  It owns no frame
;; and no engine state, which is why moving a tab into or out of one is a
;; pointer change and never a reload.
(define-record-type <tab-group>
  (%make-tab-group id parent name color collapsed)
  %tab-group?
  (id %tab-group-id)
  (parent %tab-group-parent %set-tab-group-parent!)
  (name %tab-group-name %set-tab-group-name!)
  (color %tab-group-color)
  (collapsed %tab-group-collapsed? %set-tab-group-collapsed!))

;; The fixed names a group's colour can take; the host maps them to classes in
;; the core's stylesheet, so the colour is data chosen by the core.
(define %group-colors '("blue" "green" "purple" "orange" "red" "teal" "yellow" "pink"))

;; The record's own accessors are private and the public ones below are
;; documented wrappers, the same shape `(anansi buffer)' uses.
(define (tab? value)
  "Return @code{#t} when @var{value} is a tab."
  (%tab? value))

(define (tab-id tab)
  "Return @var{tab}'s id, the core's positive whole number for the tab."
  (%tab-id tab))

(define (tab-parent tab)
  "Return the id of the node @var{tab} hangs from, or @code{#f} for a root.

The parent is another tab, a group or @code{#f}; a moved tab reports its new
parent immediately."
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

(define (tab-name tab)
  "Return the name set by @code{tab-rename}, or @code{#f} when the page names it."
  (%tab-name tab))

(define (tab-collapsed? tab)
  "Return @code{#t} when @var{tab}'s children are hidden in the strip."
  (%tab-collapsed? tab))

(define (tab-group? value)
  "Return @code{#t} when @var{value} is a tab group."
  (%tab-group? value))

(define (tab-group-id group)
  "Return @var{group}'s id, the same id space as the tabs' ids."
  (%tab-group-id group))

(define (tab-group-parent group)
  "Return the id of the node @var{group} hangs from, or @code{#f} for a root."
  (%tab-group-parent group))

(define (tab-group-name group)
  "Return @var{group}'s human-readable name."
  (%tab-group-name group))

(define (tab-group-color group)
  "Return @var{group}'s colour name from the core's fixed palette."
  (%tab-group-color group))

(define (tab-group-collapsed? group)
  "Return @code{#t} when @var{group}'s children are hidden in the strip."
  (%tab-group-collapsed? group))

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
;; frame with one focused window, but a window may have no buffer yet, so `#f' is
;; a real answer here.
(define (tab-buffer tab)
  "Return the buffer shown by @var{tab}'s focused window, or @code{#f}.

The tab's title, load state and address are its focused buffer's, which is the
pane a person is reading and the one the strip names.  A tab built before its
first page answers @code{#f} rather than inventing a buffer."
  (let ((window (frame-focus (tab-frame tab))))
    (and window (window-buffer window))))

(define (tab-title tab)
  "Return the title @var{tab} shows in the strip.

A custom name set by `tab-rename' wins while it is set.  Otherwise the focused
buffer's title is used when the page reported one, its URL when it has an
address but no title yet, and @code{\"New tab\"} when it has neither.  The title
is read from the buffer every time and never copied: the tab cannot disagree with
the page it is showing."
  (let ((name (%tab-name tab)))
    (if name
      name
      (let ((buffer (tab-buffer tab)))
        (cond
          [(not buffer) "New tab"]
          [(and (string? (buffer-title buffer))
             (> (string-length (buffer-title buffer)) 0))
           (buffer-title buffer)]
          [(buffer-url buffer) (buffer-url buffer)]
          [else "New tab"])))))

(define (tab-load-state tab)
  "Return the load state of @var{tab}'s focused buffer.

It is a buffer's state, read through the tab; a tab with no buffer answers
@code{unloaded}, the same state a buffer nobody navigated has."
  (let ((buffer (tab-buffer tab)))
    (if buffer (buffer-load-state buffer) 'unloaded)))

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

(define* (make-tab #:key (id 1) (parent #f) (frame #f) (pinned #f) (lifecycle 'live)
                   (name #f) (collapsed #f))
  "Return a tab with @var{id}, @var{parent}, @var{frame}, @var{pinned},
@var{lifecycle}, @var{name} and @var{collapsed}.

Tabs are normally made by `workspace-add!', which mints the id and checks the
parent against the workspace; this constructor is the value-level equivalent a
test or a restore can use.  @var{frame} is required and is a frame record,
@var{lifecycle} is @code{live}, @code{unloaded} or @code{crashed}, and
@var{name} is a custom name or @code{#f}."
  (check-id 'make-tab id)
  (check-parent 'make-tab parent)
  (unless (or (not name) (string? name))
    (refuse 'make-tab "a tab's name is a string or #f, not ~s" name))
  (%make-tab id parent (check-frame 'make-tab frame) (and pinned #t)
             (check-lifecycle 'make-tab lifecycle) name (and collapsed #t)))

(define (check-group-name procedure value)
  (unless (and (string? value) (> (string-length (string-trim-both value)) 0))
    (refuse procedure "a group needs a name, not ~s" value))
  (string-trim-both value))

(define (check-group-color procedure value)
  (unless (and (string? value) (member value %group-colors))
    (refuse procedure "a group colour is one of ~s, not ~s" %group-colors value))
  value)

(define* (make-tab-group #:key (id 1) (parent #f) (name "Group") (color "blue")
                         (collapsed #f))
  "Return a tab group with @var{id}, @var{parent}, @var{name}, @var{color} and
@var{collapsed}.

Groups are normally made by `workspace-add-group!', which mints the id and
checks the parent; this constructor is the value-level equivalent a test or a
restore can use.  @var{name} must not be empty and @var{color} is one of the
palette's names."
  (check-id 'make-tab-group id)
  (check-parent 'make-tab-group parent)
  (%make-tab-group id
                   parent
                   (check-group-name 'make-tab-group name)
                   (check-group-color 'make-tab-group color)
                   (and collapsed #t)))

;; ====== The workspace ======

;; The forest: its tabs and groups in insertion order, the active tab's id, the
;; next id to mint (shared by tabs and groups, so a node id is unambiguous), and
;; the revision that orders strip mutations.
(define-record-type <workspace>
  (%make-workspace nodes active next-id revision)
  %workspace?
  (nodes %workspace-nodes %set-workspace-nodes!)
  (active %workspace-active %set-workspace-active!)
  (next-id %workspace-next-id %set-workspace-next-id!)
  (revision %workspace-revision %set-workspace-revision!))

(define (workspace? value)
  "Return @code{#t} when @var{value} is a workspace."
  (%workspace? value))

(define (node? value)
  (or (%tab? value) (%tab-group? value)))

(define (node-id node)
  (if (%tab? node) (%tab-id node) (%tab-group-id node)))

(define (node-parent node)
  (if (%tab? node) (%tab-parent node) (%tab-group-parent node)))

(define (node-collapsed? node)
  (if (%tab? node) (%tab-collapsed? node) (%tab-group-collapsed? node)))

(define (node-kind node)
  (if (%tab? node) 'tab 'group))

(define (vector-append vector value)
  (let* ((size (vector-length vector))
         (grown (make-vector (+ size 1))))
    (vector-move-left! vector 0 size grown 0)
    (vector-set! grown size value)
    grown))

(define (workspace-node workspace id)
  "Return the tab or group of @var{workspace} called @var{id}, or @code{#f}.

Tabs and groups share one id space, so this is the lookup the session does when
a click or a drag names a component of the strip.  An id the workspace does not
hold is @code{#f}."
  (unless (workspace? workspace)
    (refuse 'workspace-node "a workspace is needed here, not ~s" workspace))
  (find (lambda (node) (eqv? (node-id node) id))
        (vector->list (%workspace-nodes workspace))))

(define (workspace-tab workspace id)
  "Return the tab of @var{workspace} called @var{id}, or @code{#f}.

An id the workspace does not hold, or that names a group, is @code{#f}."
  (unless (workspace? workspace)
    (refuse 'workspace-tab "a workspace is needed here, not ~s" workspace))
  (let ((node (workspace-node workspace id)))
    (and (%tab? node) node)))

(define (workspace-group workspace id)
  "Return the group of @var{workspace} called @var{id}, or @code{#f}."
  (unless (workspace? workspace)
    (refuse 'workspace-group "a workspace is needed here, not ~s" workspace))
  (let ((node (workspace-node workspace id)))
    (and (%tab-group? node) node)))

(define (require-node procedure workspace id)
  (or (workspace-node workspace id)
    (refuse procedure "the workspace holds no tab or group called ~s" id)))

(define (require-tab procedure workspace id)
  (or (workspace-tab workspace id)
    (refuse procedure "the workspace holds no tab called ~s" id)))

(define (require-group procedure workspace id)
  (or (workspace-group workspace id)
    (refuse procedure "the workspace holds no group called ~s" id)))

(define (workspace-tab-count workspace)
  "Return how many tabs @var{workspace} holds.

Every tab counts, including the children of a tab and the tabs inside a group;
groups are not tabs and are counted by `workspace-group-count'."
  (unless (workspace? workspace)
    (refuse 'workspace-tab-count "a workspace is needed here, not ~s" workspace))
  (count %tab? (vector->list (%workspace-nodes workspace))))

(define (workspace-group-count workspace)
  "Return how many groups @var{workspace} holds."
  (unless (workspace? workspace)
    (refuse 'workspace-group-count "a workspace is needed here, not ~s" workspace))
  (count %tab-group? (vector->list (%workspace-nodes workspace))))

;; The nodes whose parent is PARENT (`#f' for roots), in insertion order.  A
;; pinned root tab leads the root run; it is an order rule, not a move.
(define (ordered-children nodes parent)
  (let ((children (filter (lambda (node) (eqv? (node-parent node) parent)) nodes)))
    (if parent
      children
      (append (filter (lambda (node)
                        (and (%tab? node) (%tab-pinned? node)))
                      children)
              (filter (lambda (node)
                        (not (and (%tab? node) (%tab-pinned? node))))
                      children)))))

(define (walk-ordered nodes parent)
  (append-map (lambda (node)
                (cons node (walk-ordered nodes (node-id node))))
              (ordered-children nodes parent)))

(define (workspace-node-list workspace)
  (vector->list (%workspace-nodes workspace)))

(define (workspace-nodes workspace)
  "Return every tab and group of @var{workspace} in strip pre-order.

Roots come first with a pinned root tab before the rest; each node is followed by
its descendants in insertion order.  The answer is a fresh list of records, so a
caller may sort or shorten it without changing the workspace."
  (unless (workspace? workspace)
    (refuse 'workspace-nodes "a workspace is needed here, not ~s" workspace))
  (walk-ordered (workspace-node-list workspace) #f))

(define (workspace-tabs workspace)
  "Return every tab of @var{workspace} in tree pre-order, collapsed or not.

A pinned root comes before an unpinned root; siblings keep the order they were
opened in.  This is the whole forest (including hidden descendants of a
collapsed node), which is what the session walks for lifecycles; the strip uses
`workspace-strip' and `workspace-visible-tabs', which skip collapsed branches."
  (unless (workspace? workspace)
    (refuse 'workspace-tabs "a workspace is needed here, not ~s" workspace))
  (filter %tab? (workspace-nodes workspace)))

(define (workspace-groups workspace)
  "Return every group of @var{workspace} in tree pre-order."
  (unless (workspace? workspace)
    (refuse 'workspace-groups "a workspace is needed here, not ~s" workspace))
  (filter %tab-group? (workspace-nodes workspace)))

(define (walk-visible nodes parent)
  (append-map (lambda (node)
                (cons node
                      (if (node-collapsed? node)
                        '()
                        (walk-visible nodes (node-id node)))))
              (ordered-children nodes parent)))

(define (workspace-visible-nodes workspace)
  (unless (workspace? workspace)
    (refuse 'workspace-visible-nodes "a workspace is needed here, not ~s" workspace))
  (walk-visible (workspace-node-list workspace) #f))

(define (workspace-visible-tabs workspace)
  "Return the tabs of @var{workspace} the strip draws, in strip order.

A collapsed tab or group hides its descendants, so only the tabs a person can
see are answered; `tab-next' and `tab-previous' walk this same list."
  (filter %tab? (workspace-visible-nodes workspace)))

(define (workspace-active-tab workspace)
  "Return the tab @var{workspace} is showing.

The active tab is the one whose frame the session lays out and whose focused
buffer commands act on; it is never @code{#f} for a workspace `make-workspace'
built, because a workspace always has at least one tab."
  (unless (workspace? workspace)
    (refuse 'workspace-active-tab "a workspace is needed here, not ~s" workspace))
  (require-tab 'workspace-active-tab workspace (%workspace-active workspace)))

(define (node-depth workspace node)
  (let loop ((parent (node-parent node)) (depth 0))
    (if parent
      (loop (node-parent (require-node 'workspace-node-depth workspace parent))
            (+ depth 1))
      depth)))

(define (workspace-node-depth workspace node)
  "Return how many ancestors the node @var{node} has in @var{workspace}.

@var{node} is a tab or group record or its id; a root is 0, a tab inside a group
is 1, and a grandchild is 2.  An unknown node is refused by name."
  (unless (workspace? workspace)
    (refuse 'workspace-node-depth "a workspace is needed here, not ~s" workspace))
  (let ((found (if (node? node)
                 (require-node 'workspace-node-depth workspace (node-id node))
                 (require-node 'workspace-node-depth workspace node))))
    (node-depth workspace found)))

(define (workspace-tab-depth workspace tab)
  "Return how many ancestors the tab @var{tab} has in @var{workspace}.

@var{tab} is a tab record or its id, and a tab the workspace does not hold (or a
group id) is refused by name.  A root is 0 and a child inside a group is 1."
  (unless (workspace? workspace)
    (refuse 'workspace-tab-depth "a workspace is needed here, not ~s" workspace))
  (let ((found (if (%tab? tab)
                 (require-tab 'workspace-tab-depth workspace (%tab-id tab))
                 (require-tab 'workspace-tab-depth workspace tab))))
    (node-depth workspace found)))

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

(define (check-unique-ids procedure ids)
  (let loop ((rest ids) (seen '()))
    (unless (null? rest)
      (check-id procedure (car rest))
      (when (memv (car rest) seen)
        (refuse procedure "the node id ~s appears twice" (car rest)))
      (loop (cdr rest) (cons (car rest) seen)))))

(define (check-tree-parents procedure nodes)
  (let ((ids (map node-id nodes)))
    (for-each (lambda (node)
                (let ((parent (node-parent node)))
                  (when (and parent (not (memv parent ids)))
                    (refuse procedure
                            "the node ~s names the parent ~s, which is not in the session"
                            (node-id node) parent))))
              nodes)
    (for-each (lambda (node)
                (let loop ((current node) (seen (list (node-id node))))
                  (let ((parent (node-parent current)))
                    (when parent
                      (when (memv parent seen)
                        (refuse procedure
                                "the node ~s has a parent loop through ~s"
                                (node-id node) parent))
                      (loop (find (lambda (other)
                                    (eqv? (node-id other) parent))
                                  nodes)
                            (cons parent seen))))))
              nodes)))

(define (workspace-rebuild-nodes specs active)
  "Return a workspace holding @var{specs} in insertion order, @var{active} shown.

A tab spec is @code{(tab id parent frame pinned lifecycle name collapsed)} and a
group spec is @code{(group id parent name color collapsed)}.  This is the
constructor a session restore or a subtree snapshot uses: ids stay the ones
views and cursors were written under, parents name another node in the list or
@code{#f}, and a cycle, an orphan, a duplicate id or an active id that is not a
tab is refused by name."
  (unless (and (list? specs) (pair? specs))
    (refuse 'workspace-rebuild-nodes "a workspace needs at least one node"))
  (let* ((nodes (map (lambda (spec)
                       (unless (and (list? spec) (pair? spec) (symbol? (car spec)))
                         (refuse 'workspace-rebuild-nodes
                                 "a node spec starts with tab or group, not ~s" spec))
                       (case (car spec)
                         [(tab)
                          (unless (= (length spec) 8)
                            (refuse 'workspace-rebuild-nodes
                                    (string-append
                                     "a tab spec is (tab id parent frame pinned "
                                     "lifecycle name collapsed), not ~s")
                                    spec))
                          (%make-tab (cadr spec)
                                     (caddr spec)
                                     (check-frame 'workspace-rebuild-nodes
                                                  (cadddr spec))
                                     (and (car (cddddr spec)) #t)
                                     (check-lifecycle 'workspace-rebuild-nodes
                                                      (cadr (cddddr spec)))
                                     (let ((name (caddr (cddddr spec))))
                                       (unless (or (not name) (string? name))
                                         (refuse
                                          'workspace-rebuild-nodes
                                          "a tab's name is a string or #f, not ~s"
                                          name))
                                       name)
                                     (and (cadddr (cddddr spec)) #t))]
                         [(group)
                          (unless (= (length spec) 6)
                            (refuse 'workspace-rebuild-nodes
                                    (string-append
                                     "a group spec is (group id parent name color "
                                     "collapsed), not ~s")
                                    spec))
                          (%make-tab-group
                           (cadr spec)
                           (caddr spec)
                           (check-group-name 'workspace-rebuild-nodes (cadddr spec))
                           (check-group-color 'workspace-rebuild-nodes
                                              (car (cddddr spec)))
                           (and (cadr (cddddr spec)) #t))]
                         [else
                          (refuse 'workspace-rebuild-nodes
                                  "a node spec starts with tab or group, not ~s" spec)])
                       )
                     specs))
         (ids (map node-id nodes))
         (tabs (filter %tab? nodes)))
    (check-unique-ids 'workspace-rebuild-nodes ids)
    (unless (pair? tabs)
      (refuse 'workspace-rebuild-nodes "a workspace needs at least one tab"))
    (check-tree-parents 'workspace-rebuild-nodes nodes)
    (unless (memv active (map %tab-id tabs))
      (refuse 'workspace-rebuild-nodes
              "the active tab ~s is not one of the session's tabs" active))
    (%make-workspace (list->vector nodes)
                     active
                     (+ 1 (apply max ids))
                     1)))

(define (workspace-rebuild tabs active)
  "Return a workspace holding @var{tabs}, with @var{active} as the shown one.

@var{tabs} is a list of @code{(id parent frame pinned lifecycle)} specs in the
order the strip draws them, and @var{active} the id of the tab the window shows.
This is the tabs-only constructor a restore or test can use; groups and custom
names are restored through `workspace-rebuild-nodes'."
  (unless (and (list? tabs) (pair? tabs))
    (refuse 'workspace-rebuild "a workspace needs at least one tab"))
  (workspace-rebuild-nodes
   (map (lambda (spec)
          (unless (and (list? spec) (= (length spec) 5))
            (refuse 'workspace-rebuild
                    "a tab spec is (id parent frame pinned lifecycle), not ~s"
                    spec))
          (append (list 'tab) spec (list #f #f)))
        tabs)
   active))

(define* (make-workspace #:key (frame #f))
  "Return a workspace holding one tab that shows @var{frame}.

@var{frame} is required: a workspace is a place to put layouts, and a fresh one
an empty frame would make every caller special-case its first tab.  The tab's id
is 1, it is a root, and it is active; the strip's first revision is 1, so a
renderer that starts at 0 sees a change."
  (check-frame 'make-workspace frame)
  (%make-workspace (vector (%make-tab 1 #f frame #f 'live #f #f)) 1 2 1))

(define (require-workspace procedure value)
  (unless (workspace? value)
    (refuse procedure "a workspace is needed here, not ~s" value))
  value)

(define* (workspace-add! workspace parent frame #:key (pinned #f))
  "Add a tab for @var{frame} under @var{parent} and return it.

@var{parent} is the id of a tab or group the new tab hangs from, or @code{#f}
for a new root; a parent the workspace does not hold is refused by name, so a
tree cannot grow an orphan.  The new tab gets the next id and is *not*
activated: the session decides that from `open-new-tab-policy' and the engine's
disposition, and a background tab is added without becoming the one the user
sees."
  (require-workspace 'workspace-add! workspace)
  (check-frame 'workspace-add! frame)
  (when parent
    (require-node 'workspace-add! workspace parent))
  (let* ((id (%workspace-next-id workspace))
         (tab (%make-tab id parent frame (and pinned #t) 'live #f #f)))
    (%set-workspace-nodes! workspace
                           (vector-append (%workspace-nodes workspace) tab))
    (%set-workspace-next-id! workspace (+ id 1))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    tab))

(define* (workspace-add-group! workspace parent name #:key (color #f) (collapsed #f))
  "Add a group named @var{name} under @var{parent} and return it.

@var{parent} is the id of a tab or group the group hangs from, or @code{#f}
for a root.  @var{color} names one of the fixed palette's colours; when it
is @code{#f} the next palette colour is chosen from the new id, so two groups
created in a row are easy to tell apart.  @var{collapsed} starts the group with
its children hidden.  The group owns no frame and no view."
  (require-workspace 'workspace-add-group! workspace)
  (when parent
    (require-node 'workspace-add-group! workspace parent))
  (let* ((id (%workspace-next-id workspace))
         (name (check-group-name 'workspace-add-group! name))
         (color (if color
                  (check-group-color 'workspace-add-group! color)
                  (list-ref %group-colors
                            (modulo id (length %group-colors)))))
         (group (%make-tab-group id parent name color (and collapsed #t))))
    (%set-workspace-nodes! workspace
                           (vector-append (%workspace-nodes workspace) group))
    (%set-workspace-next-id! workspace (+ id 1))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    group))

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

(define (neighbour workspace tab step)
  (let* ((tabs (workspace-visible-tabs workspace))
         (position (list-index (lambda (other) (eqv? (tab-id other) (tab-id tab)))
                               tabs)))
    (if (not position)
      (if (null? tabs) tab (if (> step 0) (car tabs) (last tabs)))
      (list-ref tabs (modulo (+ position step) (length tabs))))))

(define (workspace-next workspace)
  "Return the tab after @var{workspace}'s active tab in strip order, wrapping.

The walk skips collapsed branches: a child hidden under a collapsed parent or
group is not a stop on the way to the next visible tab.  The tab is returned,
not activated."
  (neighbour workspace (workspace-active-tab workspace) 1))

(define (workspace-previous workspace)
  "Return the tab before @var{workspace}'s active tab in strip order, wrapping.

The walk skips collapsed branches, as `workspace-next' does."
  (neighbour workspace (workspace-active-tab workspace) -1))

(define (sibling-run workspace node)
  (let* ((all (vector->list (%workspace-nodes workspace)))
         (parent (node-parent node))
         (children (filter (lambda (other) (eqv? (node-parent other) parent)) all)))
    (if parent
      children
      (let ((pinned? (lambda (other)
                       (and (%tab? other) (%tab-pinned? other)))))
        (if (pinned? node)
          (filter pinned? children)
          (filter (lambda (other) (not (pinned? other))) children))))))

(define (workspace-move! workspace id offset)
  "Move the tab or group @var{id} by @var{offset} places among its siblings.

@var{offset} is a whole number: positive moves it later, negative earlier, and a
move past either end stops at that end.  Only siblings reorder, so a node's
children move with it as a subtree without being touched.  A move that changes
nothing bumps no revision.  A pinned root moves only among pinned roots and an
unpinned root or group only among the unpinned root run, because the strip's pin
rule would ignore the other part of the move and still claim a redraw."
  (require-workspace 'workspace-move! workspace)
  (unless (integer? offset)
    (refuse 'workspace-move! "a tab's move is a whole number of places, not ~s" offset))
  (let* ((node (require-node 'workspace-move! workspace id))
         (siblings (sibling-run workspace node))
         (position (list-index (lambda (other)
                                 (eqv? (node-id other) (node-id node)))
                               siblings))
         (target (max 0 (min (- (length siblings) 1) (+ position offset)))))
    (unless (= position target)
      (let* ((rest (filter (lambda (other)
                             (not (eqv? (node-id other) (node-id node))))
                           siblings))
             (moved (append (take rest target)
                            (list node)
                            (drop rest target)))
             (old (vector->list (%workspace-nodes workspace)))
             (siblings? (lambda (other)
                          (memv (node-id other) (map node-id siblings))))
             (rebuilt
              (let loop ((rest old) (queue moved) (out '()))
                (cond
                  [(null? rest) (reverse out)]
                  [(siblings? (car rest))
                   (loop (cdr rest) (cdr queue) (cons (car queue) out))]
                  [else (loop (cdr rest) queue (cons (car rest) out))]))))
        (%set-workspace-nodes! workspace (list->vector rebuilt))
        (%set-workspace-revision! workspace
                                  (+ 1 (%workspace-revision workspace)))))
    node))

(define (node-descendant? workspace ancestor-id candidate-id)
  (let loop ((id candidate-id))
    (cond
      [(not id) #f]
      [(eqv? id ancestor-id) #t]
      [else
       (let ((node (workspace-node workspace id)))
         (and node (loop (node-parent node))))])))

;; Remove the empty group ancestors of a removed or moved child.  START is the
;; old parent id of the node that left; each group with no remaining child is
;; removed and its own parent is checked next.  A non-group parent or a group
;; that still has a child stops the walk.  The answer is the surviving list.
(define (prune-empty-ancestor-groups nodes start)
  (let loop ((id start) (nodes nodes))
    (if (not id)
      nodes
      (let ((node (find (lambda (other) (eqv? (node-id other) id)) nodes)))
        (cond
          [(not node) nodes]
          [(not (%tab-group? node)) nodes]
          [(find (lambda (other) (eqv? (node-parent other) id)) nodes) nodes]
          [else
           (let ((parent (node-parent node)))
             (loop parent
                   (filter (lambda (other) (not (eqv? (node-id other) id)))
                           nodes)))])))))

(define* (workspace-reparent! workspace id parent #:key (before #f))
  "Move the node @var{id} under @var{parent}, before @var{before} when given.

@var{parent} is a tab or group id, or @code{#f} for the root run; @var{before} is
an optional sibling id to insert before (the end of the parent's children when
@code{#f}).  Moving a node carries its subtree: its own children keep their
parent.  A move into itself or its own descendant is refused, and so is moving
a pinned root into a group, because a pinned root stays outside groups.  The
frame, views and pages move with the tab and nothing is reloaded.  A group whose
last child leaves becomes empty and is removed with the move; moving the only
child of a group out therefore removes that group.  A move that changes neither
parent, position nor empty ancestors changes nothing and bumps no revision."
  (require-workspace 'workspace-reparent! workspace)
  (let* ((node (require-node 'workspace-reparent! workspace id))
         (old-parent (node-parent node))
         (all (vector->list (%workspace-nodes workspace)))
         (before-node (and before (require-node 'workspace-reparent! workspace before))))
    (when parent
      (require-node 'workspace-reparent! workspace parent)
      (when (node-descendant? workspace id parent)
        (refuse 'workspace-reparent! "moving ~s under ~s would put a branch inside itself"
                id parent))
      (when (and (%tab? node) (%tab-pinned? node))
        (refuse 'workspace-reparent!
                (string-append "the pinned tab ~s stays outside groups; unpin it "
                               "before moving it under another node")
                id)))
    (when (and before-node (not (eqv? (node-parent before-node) parent)))
      (refuse 'workspace-reparent! "the tab ~s is not a child of ~s" before parent))
    (when (and before-node (node-descendant? workspace id before))
      (refuse 'workspace-reparent! "the tab ~s would be placed inside itself" id))
    (let* ((without (filter (lambda (other)
                              (not (eqv? (node-id other) (node-id node))))
                            all))
           (position (if before-node
                       (list-index (lambda (other)
                                     (eqv? (node-id other) (node-id before-node)))
                                   without)
                       (length without)))
           (rebuilt (append (take without position)
                            (list node)
                            (drop without position)))
           (same-parent? (eqv? old-parent parent)))
      ;; Set the new parent before pruning: the rebuilt list still holds NODE
      ;; itself, and the old empty-group check must see NODE under its new
      ;; parent or it would count the leaving child as still there.
      (unless same-parent?
        (if (%tab? node)
          (%set-tab-parent! node parent)
          (%set-tab-group-parent! node parent)))
      (let* ((pruned (prune-empty-ancestor-groups rebuilt old-parent))
             (same-order? (equal? (map node-id all) (map node-id pruned))))
        (unless (and same-order? same-parent?)
          (%set-workspace-nodes! workspace (list->vector pruned))
          (%set-workspace-revision! workspace
                                    (+ 1 (%workspace-revision workspace))))))
    (require-node 'workspace-reparent! workspace id)))

(define (workspace-pin! workspace id)
  "Toggle whether the tab @var{id} is pinned, and return it.

Only a root tab can be pinned: pinned tabs stay at the front of the strip
outside groups, and a child already has a place under its parent.  Pinning
changes the order rule, not the forest, so no frame, view or page moves; the
revision tells the strip to redraw."
  (require-workspace 'workspace-pin! workspace)
  (let ((tab (require-tab 'workspace-pin! workspace id)))
    (when (tab-parent tab)
      (refuse 'workspace-pin!
              (string-append "the tab ~s is a child of ~s, and only a root tab can "
                             "be pinned")
              id
              (tab-parent tab)))
    (%set-tab-pinned! tab (not (tab-pinned? tab)))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    tab))

(define (workspace-set-lifecycle! workspace id lifecycle)
  "Set the lifecycle of the tab @var{id} and return it.

@var{lifecycle} is @code{live}, @code{unloaded} or @code{crashed}.  Setting the
state a tab already has changes nothing and bumps no revision, because the strip
would draw the same row.  Any real change bumps the strip revision, because the
lifecycle is part of the row a person sees."
  (require-workspace 'workspace-set-lifecycle! workspace)
  (check-lifecycle 'workspace-set-lifecycle! lifecycle)
  (let ((tab (require-tab 'workspace-set-lifecycle! workspace id)))
    (unless (eq? (tab-lifecycle tab) lifecycle)
      (%set-tab-lifecycle! tab lifecycle)
      (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace))))
    tab))

(define (workspace-rename-tab! workspace id name)
  "Set the custom name of the tab @var{id} to @var{name} and return it.

@var{name} is a string; a blank string clears the custom name so the page's own
title is shown again.  The name is strip data, not a page fact: the buffer's
title never changes."
  (require-workspace 'workspace-rename-tab! workspace)
  (unless (string? name)
    (refuse 'workspace-rename-tab! "a tab name is a string, not ~s" name))
  (let* ((tab (require-tab 'workspace-rename-tab! workspace id))
         (clean (string-trim-both name))
         (value (and (> (string-length clean) 0) clean)))
    (unless (equal? (tab-name tab) value)
      (%set-tab-name! tab value)
      (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace))))
    tab))

(define (workspace-rename-group! workspace id name)
  "Set the name of the group @var{id} to @var{name} and return it.

A group's name is data and never empty; a blank name is refused by name."
  (require-workspace 'workspace-rename-group! workspace)
  (let* ((group (require-group 'workspace-rename-group! workspace id))
         (clean (check-group-name 'workspace-rename-group! name)))
    (unless (string=? (tab-group-name group) clean)
      (%set-tab-group-name! group clean)
      (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace))))
    group))

(define (workspace-toggle-collapse! workspace id)
  "Toggle whether the node @var{id} hides its descendants, and return it.

@var{id} names a tab or a group.  Collapsing a parent or group hides every
descendant from `workspace-strip' and `workspace-visible-tabs'; expanding shows
them again.  The subtree itself is untouched."
  (require-workspace 'workspace-toggle-collapse! workspace)
  (let ((node (require-node 'workspace-toggle-collapse! workspace id)))
    (if (%tab? node)
      (%set-tab-collapsed! node (not (%tab-collapsed? node)))
      (%set-tab-group-collapsed! node (not (%tab-group-collapsed? node))))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    node))

(define (workspace-reveal! workspace id)
  "Expand every collapsed ancestor of the tab @var{id} and return it.

Expanding an ancestor bumps the revision when one was collapsed; a tab already
visible changes nothing.  `tab-switch' uses this so choosing a tab hidden inside
a collapsed branch brings the branch back into the strip."
  (require-workspace 'workspace-reveal! workspace)
  (let ((tab (require-tab 'workspace-reveal! workspace id)))
    (let loop ((parent (tab-parent tab)) (changed #f))
      (if parent
        (let* ((node (require-node 'workspace-reveal! workspace parent))
               (was? (node-collapsed? node)))
          (when was?
            (if (%tab? node)
              (%set-tab-collapsed! node #f)
              (%set-tab-group-collapsed! node #f)))
          (loop (node-parent node) (or changed was?)))
        (when changed
          (%set-workspace-revision! workspace
                                    (+ 1 (%workspace-revision workspace))))))
    tab))

(define (walk-subtree nodes node)
  (cons node
        (append-map (lambda (child) (walk-subtree nodes child))
                    (ordered-children nodes (node-id node)))))

(define (workspace-subtree-nodes workspace id)
  "Return the node @var{id} and all its descendants, in tree pre-order.

@var{id} names a tab or group the workspace holds; the list includes collapsed
branches, because closing a collapsed node must still hand every child to the
reopen stack."
  (require-workspace 'workspace-subtree-nodes workspace)
  (let ((node (require-node 'workspace-subtree-nodes workspace id)))
    (walk-subtree (workspace-node-list workspace) node)))

(define (workspace-subtree-tabs workspace id)
  "Return every tab in the subtree rooted at the node @var{id}, in tree pre-order."
  (filter %tab? (workspace-subtree-nodes workspace id)))

(define (workspace-close-check! workspace id)
  "Refuse when the node @var{id} cannot be closed now, and return that node.

Closing a node always closes its whole subtree, so a parent is allowed.  An
empty group is allowed too: it holds no tab, so closing it only removes that
group row and the empty group ancestors it leaves behind.  What is refused is
the subtree that holds every tab in the workspace: a workspace with no tab has
nowhere to put a page.  The last single tab is refused with the same rule and a
sentence that says one tab."
  (require-workspace 'workspace-close-check! workspace)
  (let* ((node (require-node 'workspace-close-check! workspace id))
         (subtree (workspace-subtree-tabs workspace id))
         (total (workspace-tab-count workspace)))
    (when (and (pair? subtree) (= (length subtree) total))
      (if (= total 1)
        (refuse 'workspace-close-check!
                (string-append "the workspace has one tab, and a workspace with no "
                               "tab has nowhere to put a page"))
        (refuse 'workspace-close-check!
                (string-append "closing ~s would close every tab, and a workspace "
                               "with no tab has nowhere to put a page")
                id)))
    node))

(define (first-affected-position workspace affected)
  (let ((ids (map tab-id affected))
        (all (workspace-tabs workspace)))
    (let loop ((rest all) (index 0))
      (cond
        [(null? rest) (length all)]
        [(memv (tab-id (car rest)) ids) index]
        [else (loop (cdr rest) (+ index 1))]))))

(define (last-affected-position workspace affected)
  (let ((ids (map tab-id affected))
        (all (workspace-tabs workspace)))
    (let loop ((rest all) (index 0) (last -1))
      (if (null? rest)
        last
        (loop (cdr rest)
              (+ index 1)
              (if (memv (tab-id (car rest)) ids) index last))))))

(define (workspace-close-survivor workspace id)
  "Return the tab that would become active if the node @var{id} closed now.

This is the survivor rule on its own, before any state changes, and it runs the
close check first.  When the active tab is inside the closing subtree, the
nearest visible tab before the branch in strip order becomes active (or the
nearest visible tab after it when no tab is before); closing another branch
leaves the active tab where it is."
  (require-workspace 'workspace-close-survivor workspace)
  (workspace-close-check! workspace id)
  (let* ((active (workspace-active-tab workspace))
         (affected (workspace-subtree-tabs workspace id))
         (affected-ids (map tab-id affected)))
    (if (not (memv (tab-id active) affected-ids))
      active
      (let* ((all (workspace-tabs workspace))
             (visible-outside (filter (lambda (tab)
                                        (not (memv (tab-id tab) affected-ids)))
                                      (workspace-visible-tabs workspace)))
             (all-outside (filter (lambda (tab)
                                    (not (memv (tab-id tab) affected-ids)))
                                  all))
             ;; Prefer a visible survivor, but when every remaining tab is hidden
             ;; under a collapsed branch one of those is still a survivor; the
             ;; activation that follows reveals its ancestors.
             (outside (if (pair? visible-outside)
                        visible-outside
                        all-outside))
             (positions (filter-map (lambda (tab)
                                      (list-index
                                       (lambda (other)
                                         (eqv? (tab-id other) (tab-id tab)))
                                       all))
                                    affected))
             (first (apply min positions))
             (last (apply max positions)))
        (or (find (lambda (tab)
                    (let ((index (list-index
                                  (lambda (other)
                                    (eqv? (tab-id other) (tab-id tab)))
                                  all)))
                      (and index (< index first))))
                  (reverse outside))
            (find (lambda (tab)
                    (let ((index (list-index
                                  (lambda (other)
                                    (eqv? (tab-id other) (tab-id tab)))
                                  all)))
                      (and index (> index last))))
                  outside)
            (car outside))))))

(define (workspace-unload-survivor workspace id)
  "Return the tab that becomes active when the tab @var{id} is unloaded.

This is the close survivor rule without closing the tab: the tab before it in
visible strip order becomes active, and the next tab takes over when the unloaded
tab was first.  Unloading a tab that is not active leaves the active tab where
it is.  The last tab is refused here too, because a workspace with no tab has
nowhere to put the window."
  (require-workspace 'workspace-unload-survivor workspace)
  (require-tab 'workspace-unload-survivor workspace id)
  (when (= (workspace-tab-count workspace) 1)
    (refuse 'workspace-unload-survivor
            (string-append
             "the workspace has one tab, and there is no tab to switch to "
             "while it is unloaded")))
  (let* ((active (workspace-active-tab workspace))
         (tabs (workspace-visible-tabs workspace)))
    (if (not (eqv? (tab-id active) id))
      active
      (let* ((order (if (memv id (map tab-id tabs))
                      tabs
                      (workspace-tabs workspace)))
             (position (list-index (lambda (other) (eqv? (tab-id other) id)) order)))
        (or (and (> position 0) (list-ref order (- position 1)))
            (list-ref order (if (< (+ position 1) (length order))
                              (+ position 1)
                              0)))))))

(define (workspace-remove-subtree! workspace id)
  "Close the node @var{id} and its whole subtree; return the active tab.

The close check runs first.  When the active tab was in the closing subtree the
survivor is chosen by `workspace-close-survivor' before the nodes are removed;
otherwise the active tab stays active.  An empty group ancestor left by the
removal is removed too.  Removing a branch bumps the revision once and leaves
every other branch untouched."
  (require-workspace 'workspace-remove-subtree! workspace)
  (let* ((node (require-node 'workspace-remove-subtree! workspace id))
         (old-parent (node-parent node))
         (active? (let ((active (workspace-active-tab workspace)))
                    (memv (tab-id active)
                          (map tab-id (workspace-subtree-tabs workspace id)))))
         (survivor (and active? (workspace-close-survivor workspace id)))
         (ids (map node-id (workspace-subtree-nodes workspace id)))
         (remaining (prune-empty-ancestor-groups
                     (filter (lambda (node)
                               (not (memv (node-id node) ids)))
                             (vector->list (%workspace-nodes workspace)))
                     old-parent)))
    (%set-workspace-nodes! workspace (list->vector remaining))
    (when active?
      (%set-workspace-active! workspace (tab-id survivor)))
    (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
    (workspace-active-tab workspace)))

(define (workspace-close! workspace id)
  "Close the node @var{id} and its subtree; return the tab that becomes active.

This is `workspace-remove-subtree!' under the name the old tab code used.  A
parent is allowed because its whole branch is closed and the session's reopen
stack keeps that branch; the subtree that would close every tab is refused."
  (require-workspace 'workspace-close! workspace)
  (workspace-remove-subtree! workspace id))

(define (workspace-touch! workspace)
  "Record that something the strip draws changed, and return @var{workspace}.

A tab's title, URL and load state live on its buffer, not on the tab, so the
session calls this after a page renames itself or a navigation commits.  It is
the only way the revision moves without a tab operation, and it exists so that a
reader can never mistake \"I looked at the strip\" for \"the strip changed\"."
  (require-workspace 'workspace-touch! workspace)
  (%set-workspace-revision! workspace (+ 1 (%workspace-revision workspace)))
  workspace)

;; ====== The strip ======

;; One row of the strip.  It is a value, not text: the horizontal layout and the
;; vertical layouts differ in how they draw a row, not in what a row is, and the
;; host's chrome bar is handed rows rather than strings.  A group row has kind
;; `group' and the tab rows below it carry the group's id, name and colour.
(define-record-type <strip-row>
  (%make-strip-row id title active? pinned? depth lifecycle kind collapsed?
                   has-children? color group-id group-name group-color)
  %strip-row?
  (id %strip-row-tab-id)
  (title %strip-row-title)
  (active? %strip-row-active?)
  (pinned? %strip-row-pinned?)
  (depth %strip-row-depth)
  (lifecycle %strip-row-lifecycle)
  (kind %strip-row-kind)
  (collapsed? %strip-row-collapsed?)
  (has-children? %strip-row-has-children?)
  (color %strip-row-color)
  (group-id %strip-row-group-id)
  (group-name %strip-row-group-name)
  (group-color %strip-row-group-color))

(define (strip-row? value)
  "Return @code{#t} when @var{value} is a strip row."
  (%strip-row? value))

(define (strip-row-tab-id row)
  "Return the id of the tab or group @var{row} draws.

Tab rows and group rows share one id space; the kind accessor says which one a
row is."
  (%strip-row-tab-id row))

(define (strip-row-title row)
  "Return the title @var{row} draws: the tab's title or the group's name."
  (%strip-row-title row))

(define (strip-row-active? row)
  "Return @code{#t} when @var{row} is the tab or collapsed group that is current."
  (%strip-row-active? row))

(define (strip-row-pinned? row)
  "Return @code{#t} when the tab @var{row} draws is pinned."
  (%strip-row-pinned? row))

(define (strip-row-depth row)
  "Return how far @var{row} is nested under a parent, 0 for a root."
  (%strip-row-depth row))

(define (strip-row-lifecycle row)
  "Return @var{row}'s tab lifecycle: @code{live}, @code{unloaded} or
@code{crashed}; a group row is @code{live}."
  (%strip-row-lifecycle row))

(define (strip-row-kind row)
  "Return @code{tab} or @code{group}, the kind of node @var{row} draws."
  (%strip-row-kind row))

(define (strip-row-collapsed? row)
  "Return @code{#t} when @var{row}'s children are collapsed."
  (%strip-row-collapsed? row))

(define (strip-row-has-children? row)
  "Return @code{#t} when @var{row} has at least one child node."
  (%strip-row-has-children? row))

(define (strip-row-color row)
  "Return @var{row}'s group colour name, or the empty string outside a group."
  (%strip-row-color row))

(define (strip-row-group-id row)
  "Return the id of @var{row}'s group (its own id for a group row), or @code{#f}."
  (%strip-row-group-id row))

(define (strip-row-group-name row)
  "Return the name of @var{row}'s group, or the empty string outside a group."
  (%strip-row-group-name row))

(define (strip-row-group-color row)
  "Return the colour name of @var{row}'s group, or the empty string."
  (%strip-row-group-color row))

(define (nearest-group workspace node)
  (let loop ((parent-id (node-parent node)))
    (and parent-id
         (let ((parent (workspace-node workspace parent-id)))
           (cond
             [(not parent) #f]
             [(%tab-group? parent) parent]
             [else (loop (node-parent parent))])))))

(define (node-has-children? nodes node)
  (pair? (filter (lambda (other)
                   (eqv? (node-parent other) (node-id node)))
                 nodes)))

(define (node-holds-tab? nodes node active-id)
  (and (or (and (%tab? node) (eqv? (%tab-id node) active-id))
           (find (lambda (other)
                   (and (%tab? other) (eqv? (%tab-id other) active-id)))
                 (walk-subtree nodes node)))
       #t))

(define (workspace-strip workspace)
  "Return @var{workspace}'s strip as a list of rows, top to bottom.

Each row is a `strip-row' carrying its kind (@code{tab} or @code{group}), its
id, the title (`tab-title' for a tab, the group's name for a group), whether it
is active, whether it is pinned, its depth, lifecycle, collapse flag, whether
it has children, colour and group facts.  A collapsed tab or group hides its
descendants.  Reading the strip changes nothing and bumps no revision."
  (require-workspace 'workspace-strip workspace)
  (let* ((nodes (workspace-node-list workspace))
         (active (%workspace-active workspace)))
    (map (lambda (node)
           (let* ((group (if (%tab-group? node) node (nearest-group workspace node)))
                  (collapsed? (node-collapsed? node))
                  (has? (node-has-children? nodes node))
                  (active? (if (%tab? node)
                             (eqv? (%tab-id node) active)
                             (and collapsed?
                                  (node-holds-tab? nodes node active)))))
             (%make-strip-row
              (node-id node)
              (if (%tab? node) (tab-title node) (%tab-group-name node))
              active?
              (if (%tab? node) (%tab-pinned? node) #f)
              (node-depth workspace node)
              (if (%tab? node) (%tab-lifecycle node) 'live)
              (node-kind node)
              collapsed?
              has?
              (if group (%tab-group-color group) "")
              (if group (%tab-group-id group) #f)
              (if group (%tab-group-name group) "")
              (if group (%tab-group-color group) ""))))
         (walk-visible nodes #f))))

(define (workspace-strip-revision workspace)
  "Return the number that orders @var{workspace}'s strip mutations.

It starts at 1 and moves on every add, activate, close, move, re-parent, pin,
rename, collapse and `workspace-touch!', and does not move when a reader asks
for the strip or when the active tab is activated again.  It is the ordering
number that travels with a snapshot; it is not a promise that a row changed,
because a report can touch a row and leave its text alone.  The publisher
compares the rows it would draw and sends nothing when they are equal."
  (require-workspace 'workspace-strip-revision workspace)
  (%workspace-revision workspace))
