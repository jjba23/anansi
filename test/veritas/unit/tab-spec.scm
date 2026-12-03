;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto tab), the tree of pages.
;;;
;;; The case that matters is the shape of the tree: a tab opened from a tab is
;;; its child, a closed tab gives its children to its parent, and the tree is
;;; read depth first.  A panel that drew a flat list of tabs would look the
;;; same on the day it was written and stop being a tree on the first branch.

;;; Code:

(define-module (veritas unit tab-spec)
  #:use-module (navigisto buffer)
  #:use-module (navigisto tab)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (veritas veritas)
  #:export (spec))

(define (shape)
  "Return the tree as `(title depth last?)', which is how it is drawn."
  (map (lambda (line)
         (list (tab-name (car line)) (cadr line) (caddr line)))
       (tab-lines)))

(define tab-test-suite
  (suite "tab test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Tab Is A Buffer With A Place"
      (tab-reset!)
      (let ((tab (tab-new #:select? #f)))
        (assert-true (tab? tab)
          #:name "A tab made is a tab")
        (assert-true (buffer? (tab-buffer tab))
          #:name "It shows a buffer")
        (assert-equal #:expect #f #:got (tab-parent tab)
          #:name "A first tab hangs from nothing")
        (assert-equal #:expect 0 #:got (tab-depth tab)
          #:name "And is at the top of the tree")
        (assert-true (not (not (find-buffer (buffer-name (tab-buffer tab)))))
          #:name "Its buffer is a buffer the browser lists")))

    (test "A Tab Opened From A Tab Is Its Child"
      (tab-reset!)
      (let* ((parent (tab-new #:select? #f))
             (child (tab-new #:parent parent #:select? #f))
             (grandchild (tab-new #:parent child #:select? #f)))
        (assert-equal #:expect (list parent child grandchild) #:got (tab-list)
          #:name "The tabs are in the order they were made")
        (assert-equal #:expect '(0 1 2)
          #:got (map tab-depth (list parent child grandchild))
          #:name "And each is one deeper than the one it came from")
        (assert-equal #:expect (list parent) #:got (tab-roots)
          #:name "Only the first has no parent")
        (assert-equal #:expect (list child) #:got (tab-children parent)
          #:name "And its child is its child")))

    (test "The Tree Is Read Depth First"
      (tab-reset!)
      (let* ((one (tab-new #:select? #f))
             (two (tab-new #:parent one #:select? #f))
             (three (tab-new #:parent one #:select? #f))
             (four (tab-new #:select? #f)))
        (assert-equal #:expect (list one two three four)
          #:got (map car (tab-lines))
          #:name "The children are read under their parent")
        (assert-equal #:expect '(1 1)
          #:got (map cadr (cdr (take (tab-lines) 3)))
          #:name "And both are one level down")))

    (test "A Branch Says Which Of It Is Last"
      (tab-reset!)
      (let* ((one (tab-new #:select? #f))
             (two (tab-new #:parent one #:select? #f))
             (three (tab-new #:parent one #:select? #f)))
        (assert-equal #:expect #f #:got (tab-last? two)
          #:name "A tab with a sibling after it is not last")
        (assert-equal #:expect #t #:got (tab-last? three)
          #:name "And the one with none after it is")))

    (test "A Closed Tab Gives Its Children To Its Parent"
      (tab-reset!)
      (let* ((one (tab-new #:select? #f))
             (two (tab-new #:parent one #:select? #f))
             (three (tab-new #:parent two #:select? #f))
             (four (tab-new #:parent two #:select? #f)))
        (tab-current! two)
        (tab-close! two)
        (assert-equal #:expect (list one three four) #:got (tab-list)
          #:name "The closed tab is gone and its children remain")
        (assert-equal #:expect (list one one)
          #:got (map tab-parent (list three four))
          #:name "And they are the parent's, not the closed tab's")
        (assert-equal #:expect '(0 1 1)
          #:got (map tab-depth (list one three four))
          #:name "So the branch is one level shallower")
        (assert-equal #:expect one #:got (tab-current)
          #:name "And the tab that is read is the one above it")))

    (test "The Last Tab Is Not Closed"
      (tab-reset!)
      (let ((only (tab-new #:select? #t)))
        (assert-equal #:expect #f #:got (tab-close! only)
          #:name "Closing the only tab closes nothing")
        (assert-equal #:expect (list only) #:got (tab-list)
          #:name "And the tab is still there")))

    (test "The Next And Previous Tabs Walk The Tree"
      (tab-reset!)
      (let* ((one (tab-new #:select? #f))
             (two (tab-new #:parent one #:select? #f))
             (three (tab-new #:select? #f)))
        (tab-current! one)
        (assert-equal #:expect two #:got (tab-next)
          #:name "The next tab is the child of this one")
        (tab-current! three)
        (assert-equal #:expect one #:got (tab-next)
          #:name "And the last tab's next is the first")
        (assert-equal #:expect two #:got (tab-previous)
          #:name "The previous of the first tab is the last of the tree")))

    (test "A Tab Is Found By The Buffer It Shows"
      (tab-reset!)
      (tab-new #:select? #f)
      (let* ((two (tab-new #:select? #f))
             (buffer (tab-buffer two)))
        (assert-equal #:expect two #:got (tab-of-buffer buffer)
          #:name "A buffer's tab is the tab that shows it")
        (assert-equal #:expect #f
          #:got (tab-of-buffer (make-buffer 'not-a-tab))
          #:name "And a buffer that is not a page is no tab's")))

    (test "A Tab Is Called What Its Page Is Called"
      (tab-reset!)
      (let ((tab (tab-new #:select? #f)))
        (buffer-local! (tab-buffer tab) 'navigisto-title "A page")
        (assert-equal #:expect "A page" #:got (tab-title tab)
          #:name "A tab with a title is called by it")
        (buffer-local! (tab-buffer tab) 'navigisto-url "file:///tmp/one.html")
        (assert-equal #:expect "file:///tmp/one.html" #:got (tab-url tab)
          #:name "And it knows where it is")))

    (test "The Current Tab Is Made When There Is None"
      (tab-reset!)
      (tab-current)
      (assert-equal #:expect 1 #:got (length (tab-list))
        #:name "The first tab is made when a command asks for one")
      (assert-true (eq? (tab-current) (car (tab-list)))
        #:name "And it is the current tab"))))

(define (spec)
  (veritas-run tab-test-suite))
