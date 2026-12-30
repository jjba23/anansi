;; anansi -- tabs and the workspace, spec for `(anansi tab)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M1-09's tabs: a tab owns a frame, a workspace holds a tab forest,
;; and the horizontal strip is a value that redraws only when its state changed
;; (M1-09).
;;
;; A tab is read through its focused buffer, so these properties build real
;; buffers and frames rather than stubbing a title: `tab-title' must never
;; disagree with the page the tab shows, and the way to prove that is to change
;; the buffer and read the tab.  The order properties are about the forest's
;; shape -- a child after its parent, a pinned root before the rest, a move that
;; leaves the rest of the tree alone -- because that shape is what the strip and
;; `tab-next' walk.
;;
;; No socket, no display, no thread: a workspace is a value.

(define-module (veritas unit tab)
  #:use-module (veritas veritas)
  #:use-module (anansi buffer)
  #:use-module (anansi window)
  #:use-module (anansi frame)
  #:use-module (anansi tab)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; ====== Tools ======

;; The sentence of the `tab-error' THUNK raised, or `#f' when it raised none.
(define (refusal-message thunk)
  (catch 'tab-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; A buffer with a URL, a title and a load state, so a tab row has something to
;; read.
(define* (page #:key (id "b1") (url "https://example.org/") (title "Example Domain")
               (state 'finished))
  (make-buffer #:id id #:url url #:title title #:load-state state))

;; A frame whose one pane shows BUFFER.
(define (frame-for buffer)
  (make-frame #:window (make-window #:buffer buffer)))

;; A workspace with one tab on a page.
(define (workspace-on buffer)
  (make-workspace #:frame (frame-for buffer)))

;; The ids of TABS, in the order given, which is what order assertions spell.
(define (ids tabs)
  (map tab-id tabs))

;; ====== The suite ======

(define tab-suite
  (suite "tabs: the forest, the strip and the redraw revision"
    (test "a tab names the page its focused buffer shows"
      (let* ((workspace (workspace-on (page)))
             (tab (workspace-active-tab workspace)))
        (assert-equal #:expect "Example Domain"
          #:got (tab-title tab)
          #:name "a reported title is the tab's title")
        (assert-equal #:expect 'finished
          #:got (tab-load-state tab)
          #:name "and its load state is the buffer's")))

    (test "a tab without a reported title falls back to its address, then to a name"
      (let* ((workspace (workspace-on (page #:title #f)))
             (tab (workspace-active-tab workspace)))
        (assert-equal #:expect "https://example.org/"
          #:got (tab-title tab)
          #:name "an untitled page is its URL")
        (set-buffer-url! (tab-buffer tab) #f)
        (assert-equal #:expect "New tab"
          #:got (tab-title tab)
          #:name "a tab with no page has a name rather than #f")))

    (test "a tab's title is read from the buffer every time"
      (let* ((buffer (page))
             (workspace (workspace-on buffer))
             (tab (workspace-active-tab workspace)))
        (set-buffer-title! buffer "Renamed")
        (assert-equal #:expect "Renamed"
          #:got (tab-title tab)
          #:name "the tab cannot disagree with the page it shows")))

    (test "a tab is a value and its refusals are its own"
      (let ((workspace (workspace-on (page))))
        (assert-true (tab? (workspace-active-tab workspace))
          #:name "the workspace holds tab records")
        (assert-matches #:pattern (make-regexp "owns a frame")
          #:got (refusal-message (lambda () (make-tab #:id 1 #:frame #f)))
          #:name "a tab without a frame is refused")
        (assert-matches #:pattern (make-regexp "positive whole number")
          #:got (refusal-message
                 (lambda () (make-tab #:id 0 #:frame (frame-for (page)))))
          #:name "and so is an id that is not one")))

    (test "a workspace starts with one active root at revision 1"
      (let ((workspace (workspace-on (page))))
        (assert-equal #:expect 1
          #:got (workspace-tab-count workspace)
          #:name "one tab")
        (assert-equal #:expect 1
          #:got (tab-id (workspace-active-tab workspace))
          #:name "which is active")
        (assert-equal #:expect 1
          #:got (workspace-strip-revision workspace)
          #:name "and the strip has a first revision")))

    (test "a new tab is a child of the tab it was opened from"
      (let* ((workspace (workspace-on (page)))
             (child (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (grandchild (workspace-add! workspace (tab-id child)
                                         (frame-for (page #:id "b3")))))
        (assert-equal #:expect '(1 2 3)
          #:got (ids (workspace-tabs workspace))
          #:name "the forest is walked parent first")
        (assert-equal #:expect 2
          #:got (workspace-tab-depth workspace grandchild)
          #:name "and depth counts the parents")
        (assert-equal #:expect 1
          #:got (tab-id (workspace-active-tab workspace))
          #:name "the new tab is not active until the session says so")
        (assert-matches #:pattern (make-regexp "holds no tab")
          #:got (refusal-message
                 (lambda () (workspace-add! workspace 99 (frame-for (page)))))
          #:name "a parent the workspace does not hold is refused")))

    (test "a pinned root comes before the rest, children after their parent"
      (let* ((workspace (workspace-on (page)))
             (second (workspace-add! workspace #f (frame-for (page #:id "b2"))))
             (third (workspace-add! workspace #f (frame-for (page #:id "b3"))))
             (child (workspace-add! workspace (tab-id second)
                                    (frame-for (page #:id "b4")))))
        (workspace-pin! workspace (tab-id third))
        (assert-equal #:expect '(3 1 2 4)
          #:got (ids (workspace-tabs workspace))
          #:name "the pinned root leads, and the other roots keep their order")
        (assert-true (tab-pinned? third) #:name "the flag says so")
        (assert-matches #:pattern (make-regexp "child of")
          #:got (refusal-message (lambda () (workspace-pin! workspace (tab-id child))))
          #:name "a child cannot be pinned in v0")))

    (test "a move keeps pinned roots in the pinned run and never crosses it"
      (let* ((workspace (workspace-on (page)))
             (second (workspace-add! workspace #f (frame-for (page #:id "b2"))))
             (third (workspace-add! workspace #f (frame-for (page #:id "b3")))))
        (workspace-pin! workspace (tab-id third))
        (workspace-pin! workspace (tab-id second))
        (assert-equal #:expect '(2 3 1)
          #:got (ids (workspace-tabs workspace))
          #:name "the pinned roots lead, each run in insertion order")
        (let ((revision (workspace-strip-revision workspace)))
          (workspace-move! workspace 1 -1)
          (assert-equal #:expect '(2 3 1)
            #:got (ids (workspace-tabs workspace))
            #:name "an unpinned root cannot move into the pinned run")
          (assert-equal #:expect revision
            #:got (workspace-strip-revision workspace)
            #:name "and the refused-by-position move bumps no revision"))
        (workspace-move! workspace (tab-id third) -1)
        (assert-equal #:expect '(3 2 1)
          #:got (ids (workspace-tabs workspace))
          #:name "a pinned root moves among pinned roots only")))

    (test "activating the same tab changes nothing; activating another is a change"
      (let* ((workspace (workspace-on (page)))
             (child (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (revision (workspace-strip-revision workspace)))
        (assert-equal #:expect (tab-id (workspace-active-tab workspace))
          #:got (tab-id (workspace-activate! workspace 1))
          #:name "activating the active tab answers it")
        (assert-equal #:expect revision
          #:got (workspace-strip-revision workspace)
          #:name "without asking for a redraw")
        (workspace-activate! workspace (tab-id child))
        (assert-equal #:expect (+ revision 1)
          #:got (workspace-strip-revision workspace)
          #:name "a real switch bumps the revision")
        (assert-matches #:pattern (make-regexp "holds no tab")
          #:got (refusal-message (lambda () (workspace-activate! workspace 99)))
          #:name "an unknown tab is refused by name")))

    (test "next and previous walk the strip order and wrap"
      (let* ((workspace (workspace-on (page)))
             (child (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (root (workspace-active-tab workspace)))
        (assert-equal #:expect (tab-id child)
          #:got (tab-id (workspace-next workspace))
          #:name "next goes to the child")
        (assert-equal #:expect (tab-id child)
          #:got (tab-id (workspace-previous workspace))
          #:name "previous wraps to the last tab")
        (workspace-activate! workspace (tab-id child))
        (assert-equal #:expect (tab-id root)
          #:got (tab-id (workspace-next workspace))
          #:name "and next from the last tab wraps to the first")
        (workspace-activate! workspace (tab-id child))
        (assert-equal #:expect (tab-id root)
          #:got (tab-id (workspace-next workspace))
          #:name "next wraps at the end")))

    (test "moving a tab reorders its siblings and leaves the rest alone"
      (let* ((workspace (workspace-on (page)))
             (one (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (two (workspace-add! workspace 1 (frame-for (page #:id "b3"))))
             (child (workspace-add! workspace (tab-id two)
                                    (frame-for (page #:id "b4"))))
             (sibling (workspace-add! workspace (tab-id two)
                                      (frame-for (page #:id "b5")))))
        (workspace-move! workspace (tab-id one) 1)
        (assert-equal #:expect '(1 3 4 5 2)
          #:got (ids (workspace-tabs workspace))
          #:name "a tab moves past its next sibling, and its child follows it")
        (workspace-move! workspace (tab-id two) 1)
        (assert-equal #:expect '(1 2 3 4 5)
          #:got (ids (workspace-tabs workspace))
          #:name "moving back restores the order")
        (let ((revision (workspace-strip-revision workspace)))
          (workspace-move! workspace (tab-id two) 99)
          (assert-equal #:expect '(1 2 3 4 5)
            #:got (ids (workspace-tabs workspace))
            #:name "a move past the end stops at the end")
          (assert-equal #:expect revision
            #:got (workspace-strip-revision workspace)
            #:name "and a move that changed nothing bumps nothing"))
        (workspace-move! workspace (tab-id sibling) -1)
        (assert-equal #:expect '(1 2 3 5 4)
          #:got (ids (workspace-tabs workspace))
          #:name "a child moves among its own siblings only")
        (assert-equal #:expect 2
          #:got (workspace-tab-depth workspace child)
          #:name "and the moved tab's child came with it")))

    (test "moving a root whose child sits before another root keeps every tab once"
      ;; The flat insertion order can interleave a root's child between two
      ;; roots -- open a child tab, then a sibling root from the parent.  A move
      ;; must reorder the roots without duplicating or dropping the child.
      (let* ((workspace (workspace-on (page)))
             (child (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (root (workspace-add! workspace #f (frame-for (page #:id "b3")))))
        (workspace-move! workspace (tab-id root) -1)
        (assert-equal #:expect '(3 1 2)
          #:got (ids (workspace-tabs workspace))
          #:name "the moved root comes first and its new sibling's child follows it")
        (assert-equal #:expect 3
          #:got (workspace-tab-count workspace)
          #:name "no tab was duplicated or lost")
        (assert-equal #:expect 1
          #:got (tab-parent child)
          #:name "the child still belongs to its own parent")))

    (test "closing a leaf activates the tab before it and bumps the revision"
      (let* ((workspace (workspace-on (page)))
             (second (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (third (workspace-add! workspace 1 (frame-for (page #:id "b3"))))
             (revision (workspace-strip-revision workspace)))
        (workspace-activate! workspace (tab-id third))
        (let ((active (workspace-close! workspace (tab-id third))))
          (assert-equal #:expect (tab-id second)
            #:got (tab-id active)
            #:name "the tab before the closed one takes over")
          (assert-equal #:expect '(1 2)
            #:got (ids (workspace-tabs workspace))
            #:name "and the closed tab is gone")
          (assert-equal #:expect (+ revision 2)
            #:got (workspace-strip-revision workspace)
            #:name "both the switch and the close moved the revision"))))

    (test "closing a parent closes its whole subtree and keeps a survivor"
      (let* ((workspace (workspace-on (page)))
             (second (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (parent (workspace-add! workspace 1 (frame-for (page #:id "b3"))))
             (child (workspace-add! workspace (tab-id parent)
                                    (frame-for (page #:id "b4")))))
        (workspace-activate! workspace (tab-id child))
        (assert-equal #:expect '(1 2 3 4)
          #:got (ids (workspace-tabs workspace))
          #:name "the branch is in tree order before closing")
        (assert-equal #:expect (tab-id second)
          #:got (tab-id (workspace-close-survivor workspace (tab-id parent)))
          #:name "the survivor is the nearest tab before the branch")
        (let ((active (workspace-close! workspace (tab-id parent))))
          (assert-equal #:expect 2
            #:got (tab-id active)
            #:name "the tab before the branch becomes active")
          (assert-equal #:expect '(1 2)
            #:got (ids (workspace-tabs workspace))
            #:name "the parent and its child are both gone"))
        (assert-equal #:expect 2
          #:got (workspace-tab-count workspace)
          #:name "a workspace can get back to two tabs")
        (assert-matches #:pattern (make-regexp "closing .* would close every tab")
          #:got (refusal-message (lambda () (workspace-close! workspace 1)))
          #:name "closing a branch holding every tab is refused")
        (workspace-close! workspace (tab-id second))
        (assert-matches #:pattern (make-regexp "one tab")
          #:got (refusal-message (lambda () (workspace-close! workspace 1)))
          #:name "but not to none")))

    (test "a tab's lifecycle starts live and changes only on a real change"
      (let* ((workspace (workspace-on (page)))
             (tab (workspace-active-tab workspace))
             (revision (workspace-strip-revision workspace)))
        (assert-equal #:expect 'live
          #:got (tab-lifecycle tab)
          #:name "a new tab has its views")
        (workspace-set-lifecycle! workspace (tab-id tab) 'unloaded)
        (assert-equal #:expect 'unloaded
          #:got (tab-lifecycle tab)
          #:name "unloading is a tab state")
        (assert-equal #:expect (+ revision 1)
          #:got (workspace-strip-revision workspace)
          #:name "and it changes the row, so the revision moves")
        (assert-equal #:expect 'unloaded
          #:got (strip-row-lifecycle (car (workspace-strip workspace)))
          #:name "the strip carries the state it draws")
        (workspace-set-lifecycle! workspace (tab-id tab) 'unloaded)
        (assert-equal #:expect (+ revision 1)
          #:got (workspace-strip-revision workspace)
          #:name "setting the same state bumps nothing")
        (workspace-set-lifecycle! workspace (tab-id tab) 'crashed)
        (assert-equal #:expect 'crashed
          #:got (strip-row-lifecycle (car (workspace-strip workspace)))
          #:name "a crash is the third state")))

    (test "a lifecycle outside the three is refused by name"
      (let ((workspace (workspace-on (page))))
        (assert-matches #:pattern (make-regexp "not a tab lifecycle")
          #:got (refusal-message
                 (lambda ()
                   (workspace-set-lifecycle! workspace 1 'sleeping)))
          #:name "an invented state is not stored")
        (assert-equal #:expect 'live
          #:got (tab-lifecycle (workspace-active-tab workspace))
          #:name "and the tab keeps the state it had")))

    (test "the strip row carries the title, active flag and depth"
      (let* ((workspace (workspace-on (page)))
             (child (workspace-add! workspace 1
                                    (frame-for (page #:id "b2" #:title "Child"))))
             (revision (workspace-strip-revision workspace))
             (rows (workspace-strip workspace)))
        (assert-equal #:expect '("Example Domain" "Child")
          #:got (map strip-row-title rows)
          #:name "rows are in forest order with their titles")
        (assert-equal #:expect '(#t #f)
          #:got (map strip-row-active? rows)
          #:name "the active tab is marked")
        (assert-equal #:expect '(0 1)
          #:got (map strip-row-depth rows)
          #:name "the child is one level down")
        (assert-equal #:expect revision
          #:got (workspace-strip-revision workspace)
          #:name "reading the strip did not ask for a redraw")
        (set-buffer-title! (tab-buffer child) "Renamed")
        (assert-equal #:expect "Renamed"
          #:got (strip-row-title (second (workspace-strip workspace)))
          #:name "a later strip reads the title through the tab")))

    (test "reading the strip does not bump the revision a publication checks"
      (let* ((workspace (workspace-on (page)))
             (before (workspace-strip-revision workspace)))
        (workspace-strip workspace)
        (assert-equal #:expect before
          #:got (workspace-strip-revision workspace)
          #:name "reading never redraws")
        (workspace-touch! workspace)
        (assert-equal #:expect (+ before 1)
          #:got (workspace-strip-revision workspace)
          #:name "a title change is recorded with touch")
        (assert-matches #:pattern (make-regexp "workspace")
          #:got (refusal-message (lambda () (workspace-strip-revision 'not-a-workspace)))
          #:name "and a non-workspace is refused by name")))

    (test "a buffer's tab is found through the windows of its frame"
      (let* ((buffer (page))
             (workspace (workspace-on buffer)))
        (assert-equal #:expect 1
          #:got (tab-id (workspace-tab-of-buffer workspace buffer))
          #:name "the tab showing the buffer is the one to touch")
        (assert-equal #:expect #f
          #:got (workspace-tab-of-buffer workspace (page #:id "b9"))
          #:name "a buffer no tab shows answers #f")))

    (test "closing a subtree picks the tab after it when nothing precedes it"
      (let* ((workspace (workspace-on (page)))
             (child (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (last (workspace-add! workspace #f (frame-for (page #:id "b3")))))
        (workspace-activate! workspace (tab-id child))
        (assert-equal #:expect (tab-id last)
          #:got (tab-id (workspace-close-survivor workspace 1))
          #:name "closing the first branch picks the nearest following tab")
        (let ((active (workspace-close! workspace 1)))
          (assert-equal #:expect (tab-id last)
            #:got (tab-id active)
            #:name "closing the first branch activates that following tab"))
        (assert-equal #:expect (tab-id last)
          #:got (tab-id (workspace-active-tab workspace))
          #:name "the surviving tab is the one shown")))

    (test "a tab name is strip data and a blank name clears it"
      (let* ((workspace (workspace-on (page)))
             (tab (workspace-active-tab workspace)))
        (workspace-rename-tab! workspace (tab-id tab) "  Work  ")
        (assert-equal #:expect "Work"
          #:got (tab-title tab)
          #:name "the custom name is trimmed and becomes the title")
        (assert-equal #:expect "Work"
          #:got (strip-row-title (car (workspace-strip workspace)))
          #:name "the strip row draws the custom name")
        (workspace-rename-tab! workspace (tab-id tab) "   ")
        (assert-equal #:expect "Example Domain"
          #:got (tab-title tab)
          #:name "a blank name falls back to the page title")))

    (test "a group names, colours and wraps a branch without moving its frame"
      (let* ((workspace (workspace-on (page)))
             (tab (workspace-active-tab workspace))
             (group (workspace-add-group! workspace #f "Work" #:color "purple"))
             (gid (tab-group-id group)))
        (workspace-reparent! workspace gid #f)
        (workspace-reparent! workspace (tab-id tab) gid)
        (assert-equal #:expect 2
          #:got gid
          #:name "the group gets the next shared node id")
        (assert-equal #:expect "purple"
          #:got (tab-group-color group)
          #:name "the colour is the named palette colour")
        (assert-equal #:expect '(group tab)
          #:got (map strip-row-kind (workspace-strip workspace))
          #:name "the strip lists the group row before its child")
        (let ((rows (workspace-strip workspace)))
          (assert-equal #:expect '(0 1)
            #:got (map strip-row-depth rows)
            #:name "the group is at depth zero and the tab one below")
          (assert-equal #:expect '("purple" "purple" "purple")
            #:got (list (strip-row-color (car rows))
                        (strip-row-color (cadr rows))
                        (strip-row-group-color (cadr rows)))
            #:name "the group and child rows carry the colour")
          (assert-equal #:expect "Work"
            #:got (strip-row-group-name (cadr rows))
            #:name "the child row carries the group name")
          (assert-equal #:expect gid
            #:got (strip-row-group-id (cadr rows))
            #:name "the child row carries the group id")
          (assert-equal #:expect "Work"
            #:got (strip-row-title (car rows))
            #:name "the group row title is the group name"))
        (workspace-rename-group! workspace gid "Reading")
        (assert-equal #:expect "Reading"
          #:got (tab-group-name group)
          #:name "a group can be renamed")
        (assert-matches #:pattern (make-regexp "needs a name")
          #:got (refusal-message
                 (lambda () (workspace-rename-group! workspace gid " ")))
          #:name "a blank group name is refused")
        (assert-matches #:pattern (make-regexp "colour is one of")
          #:got (refusal-message
                 (lambda ()
                   (make-tab-group #:id 9 #:name "Bad" #:color "chartreuse")))
          #:name "a colour outside the palette is refused")))

    (test "collapsing a node hides its descendants from the strip and the walk"
      (let* ((workspace (workspace-on (page)))
             (group (workspace-add-group! workspace #f "Work" #:color "blue"))
             (gid (tab-group-id group))
             (child (workspace-add! workspace gid
                                    (frame-for (page #:id "b2" #:title "Child")))))
        (workspace-activate! workspace (tab-id child))
        (assert-equal #:expect '(1 3)
          #:got (ids (workspace-visible-tabs workspace))
          #:name "the tab inside the group is visible while expanded")
        (workspace-toggle-collapse! workspace gid)
        (assert-equal #:expect '(tab group)
          #:got (map strip-row-kind (workspace-strip workspace))
          #:name "a collapsed group hides its child row")
        (assert-equal #:expect #t
          #:got (strip-row-collapsed? (cadr (workspace-strip workspace)))
          #:name "the group row says it is collapsed")
        (assert-equal #:expect #t
          #:got (strip-row-active? (cadr (workspace-strip workspace)))
          #:name "the collapsed group row is active when it holds the active tab")
        (assert-equal #:expect '(1)
          #:got (ids (workspace-visible-tabs workspace))
          #:name "the visible walk skips the hidden child")
        (assert-equal #:expect 2
          #:got (workspace-tab-count workspace)
          #:name "the hidden tab still exists in the workspace")
        (assert-equal #:expect 1
          #:got (tab-id (workspace-next workspace))
          #:name "tab-next walks only visible tabs")
        (workspace-toggle-collapse! workspace gid)
        (assert-equal #:expect '(1 3)
          #:got (ids (workspace-visible-tabs workspace))
          #:name "expanding shows the child again")
        (workspace-toggle-collapse! workspace (tab-id child))
        (assert-equal #:expect #t
          #:got (strip-row-collapsed? (list-ref (workspace-strip workspace) 2))
          #:name "a tab can be collapsed too")))

    (test "reparenting moves a branch under a group, before or after a sibling"
      (let* ((workspace (workspace-on (page)))
             (second (workspace-add! workspace #f (frame-for (page #:id "b2"))))
             (third (workspace-add! workspace #f (frame-for (page #:id "b3"))))
             (group (workspace-add-group! workspace #f "Work" #:color "green"))
             (gid (tab-group-id group)))
        (workspace-reparent! workspace (tab-id second) gid)
        (assert-equal #:expect (list (tab-id second))
          #:got (map tab-id (workspace-subtree-tabs workspace gid))
          #:name "the dragged tab becomes a child of the group")
        (assert-equal #:expect gid
          #:got (tab-parent second)
          #:name "the tab names the group as its parent")
        (workspace-reparent! workspace (tab-id third) gid
                             #:before (tab-id second))
        (assert-equal #:expect (list (tab-id third) (tab-id second))
          #:got (map tab-id (workspace-subtree-tabs workspace gid))
          #:name "before puts the dragged tab ahead of its sibling")
        (assert-matches #:pattern (make-regexp "inside itself")
          #:got (refusal-message
                 (lambda ()
                   (workspace-reparent! workspace gid (tab-id second))))
          #:name "a move into the moved branch's own subtree is refused")
        (workspace-reparent! workspace (tab-id second) #f #:before 1)
        (assert-equal #:expect (list (tab-id second) 1 gid (tab-id third))
          #:got (map (lambda (node)
                       (if (tab? node) (tab-id node) (tab-group-id node)))
                     (workspace-nodes workspace))
          #:name "reparenting to the root before a row restores root order")))

    (test "a pinned root cannot be grouped, and groups can be rebuilt whole"
      (let* ((workspace (workspace-on (page)))
             (root (workspace-active-tab workspace))
             (child (workspace-add! workspace #f (frame-for (page #:id "b2"))))
             (group (workspace-add-group! workspace #f "Work"
                                          #:color "orange" #:collapsed #t)))
        (workspace-pin! workspace (tab-id root))
        (assert-matches #:pattern (make-regexp "pinned tab")
          #:got (refusal-message
                 (lambda ()
                   (workspace-reparent! workspace (tab-id root)
                                        (tab-group-id group))))
          #:name "a pinned root stays outside groups")
        (let* ((nodes (workspace-nodes workspace))
               (specs (map (lambda (node)
                             (if (tab? node)
                               (list 'tab (tab-id node) (tab-parent node)
                                     (tab-frame node) (tab-pinned? node)
                                     (tab-lifecycle node) (tab-name node)
                                     (tab-collapsed? node))
                               (list 'group (tab-group-id node)
                                     (tab-group-parent node)
                                     (tab-group-name node)
                                     (tab-group-color node)
                                     (tab-group-collapsed? node))))
                           nodes))
               (rebuilt (workspace-rebuild-nodes specs (tab-id root))))
          (assert-equal #:expect (length nodes)
            #:got (length (workspace-nodes rebuilt))
            #:name "rebuild keeps every node")
          (assert-equal #:expect '("Work" "orange")
            #:got (list (tab-group-name (workspace-group rebuilt
                                                         (tab-group-id group)))
                        (tab-group-color (workspace-group rebuilt
                                                         (tab-group-id group))))
            #:name "rebuild keeps the group name and colour")
          (assert-equal #:expect #t
            #:got (tab-group-collapsed?
                   (workspace-group rebuilt (tab-group-id group)))
            #:name "rebuild keeps the collapse flag")
          (assert-matches #:pattern (make-regexp "parent loop")
            #:got (refusal-message
                   (lambda ()
                     (workspace-rebuild-nodes
                      (list (list 'tab 1 2 (frame-for (page)) #f 'live #f #f)
                            (list 'tab 2 1 (frame-for (page)) #f 'live #f #f))
                      1)))
            #:name "a parent loop is refused by name"))
        (assert-matches #:pattern (make-regexp "holds no tab")
          #:got (refusal-message
                 (lambda () (workspace-subtree-nodes workspace 99)))
          #:name "an unknown node is refused by name")))

    (test "a close survivor can be a tab hidden under a collapsed group"
      (let* ((workspace (workspace-on (page)))
             (root (workspace-active-tab workspace))
             (hidden (workspace-add! workspace #f (frame-for (page #:id "b2"))))
             (group (workspace-add-group! workspace #f "Hidden" #:color "blue"))
             (gid (tab-group-id group)))
        (workspace-reparent! workspace (tab-id hidden) gid)
        (workspace-toggle-collapse! workspace gid)
        (workspace-activate! workspace (tab-id root))
        (assert-equal #:expect (tab-id hidden)
          #:got (tab-id (workspace-close-survivor workspace (tab-id root)))
          #:name "the hidden tab is the survivor rather than no tab")
        (workspace-close! workspace (tab-id root))
        (assert-equal #:expect (tab-id hidden)
          #:got (tab-id (workspace-active-tab workspace))
          #:name "and becomes active when the visible root closes")))

    (test "empty groups are pruned and an empty group can be closed"
      (let* ((workspace (workspace-on (page)))
             (root (workspace-active-tab workspace))
             (tab (workspace-add! workspace #f (frame-for (page #:id "b2"))))
             (group (workspace-add-group! workspace #f "Work"))
             (gid (tab-group-id group)))
        (workspace-reparent! workspace (tab-id tab) gid)
        (assert-equal #:expect 1
          #:got (workspace-group-count workspace)
          #:name "the group holds the tab")
        (workspace-reparent! workspace (tab-id tab) #f)
        (assert-equal #:expect 0
          #:got (workspace-group-count workspace)
          #:name "moving the only tab out prunes the empty group")
        (let ((second (workspace-add-group! workspace #f "Second")))
          (workspace-reparent! workspace (tab-id tab) (tab-group-id second))
          (workspace-close-check! workspace (tab-id tab))
          (workspace-remove-subtree! workspace (tab-id tab))
          (assert-equal #:expect 0
            #:got (workspace-group-count workspace)
            #:name "closing the only tab prunes its empty group too"))
        (let ((empty (workspace-add-group! workspace #f "Empty")))
          (workspace-close-check! workspace (tab-group-id empty))
          (workspace-remove-subtree! workspace (tab-group-id empty))
          (assert-equal #:expect 0
            #:got (workspace-group-count workspace)
            #:name "an empty group can be closed on its own")
          (assert-equal #:expect (list (tab-id root))
            #:got (ids (workspace-tabs workspace))
            #:name "leaving the root tab alone"))))))

(define (spec)
  (veritas-run tab-suite))
