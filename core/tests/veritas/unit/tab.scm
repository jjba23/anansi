;; navigisto -- tabs and the workspace, spec for `(navigisto tab)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M1-09's tabs: a tab owns a frame, a workspace holds a tab forest,
;; and the horizontal strip is a value that redraws only when its state changed
;; (docs/milestones.org, M1-09).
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
  #:use-module (navigisto buffer)
  #:use-module (navigisto window)
  #:use-module (navigisto frame)
  #:use-module (navigisto tab)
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

    (test "closing a tab with children, or the last tab, is refused by name"
      (let* ((workspace (workspace-on (page)))
             (parent (workspace-add! workspace 1 (frame-for (page #:id "b2"))))
             (child (workspace-add! workspace (tab-id parent)
                                    (frame-for (page #:id "b3")))))
        (assert-matches #:pattern (make-regexp "has children")
          #:got (refusal-message
                 (lambda () (workspace-close! workspace (tab-id parent))))
          #:name "a parent is not silently closed with its subtree")
        (workspace-close! workspace (tab-id child))
        (workspace-close! workspace (tab-id parent))
        (assert-equal #:expect 1
          #:got (workspace-tab-count workspace)
          #:name "a workspace can get back to one tab")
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
          #:name "a buffer no tab shows answers #f")))))

(define (spec)
  (veritas-run tab-suite))
