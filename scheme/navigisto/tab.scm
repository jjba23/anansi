;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A tab is a buffer that was opened as a page, and the tabs are a tree: a
;;; link followed in a new tab is a child of the tab it was followed from, the
;;; way a page opened from a page belongs to it.  The tree is what makes a
;;; reading session readable -- a dozen tabs of one search are one branch of
;;; it -- and it is why the panel draws a tree and not a row of buttons.
;;;
;;; A tab owns nothing but a buffer and a parent.  The page's text, its faces,
;;; its URL, its title and its history are the buffer's, so a tab is cheap, a
;;; buffer can be shown in two windows, and a buffer that is not a tab (a
;;; *help*, a list of bookmarks) is not a second kind of thing.
;;;
;;; The order of the tree is the order of creation, depth first: a child is
;;; listed under its parent where it was made, and nothing here sorts a
;;; person's reading for them.

;;; Code:

(define-module (navigisto tab)
  #:use-module (ice-9 format)
  #:use-module (navigisto buffer)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (<tab>
            tab?
            tab-id
            tab-buffer
            tab-buffer!
            tab-parent
            tab-parent!
            tab-list
            tab-roots
            tab-children
            tab-lines
            tab-depth
            tab-last?
            tab-current
            tab-current!
            tab-selectable?
            tab-new
            tab-close!
            tab-of-buffer
            tab-index
            tab-next
            tab-previous
            tab-title
            tab-name
            tab-url
            tab-reset!))

(define-record-type <tab>
  (make-tab id buffer parent)
  tab?
  (id tab-id)
  (buffer tab-buffer tab-buffer!)
  (parent tab-parent tab-parent!))

;;; The tabs in the order they were made, and the one a command acts on when
;;; no window says otherwise: a browser run with no window (a `--render', a
;;; spec) still has a page, and the page is a tab.
(define *tabs* '())
(define *next-id* 0)
(define *current* #f)

(define (tab-reset!)
  "Forget every tab, and return the empty list.

This is what a spec calls between cases: a tab is global state the way a
buffer is, and a test that left one behind would be a test the next one
inherits."
  (set! *tabs* '())
  (set! *next-id* 0)
  (set! *current* #f)
  *tabs*)

(define (tab-list)
  "Return every tab, in the order they were made."
  *tabs*)

(define (tab-roots)
  "Return the tabs that have no parent, in the order they were made."
  (filter (lambda (tab) (not (tab-parent tab))) *tabs*))

(define (tab-children tab)
  "Return the children of TAB, in the order they were made."
  (filter (lambda (child) (eq? (tab-parent child) tab)) *tabs*))

(define (tab-depth tab)
  "Return how many tabs are above TAB in the tree."
  (let loop ((parent (tab-parent tab)) (depth 0))
    (if parent (loop (tab-parent parent) (+ depth 1)) depth)))

(define (tab-last? tab)
  "Return #t when TAB is the last child of its parent.

A tree is drawn with its last branch closed, which is what makes two levels
of children read as two levels and not as one list with spaces."
  (let ((parent (tab-parent tab)))
    (and parent
      (let ((siblings (tab-children parent)))
        (and (pair? siblings) (eq? (car (reverse siblings)) tab))))))

(define (tab-lines)
  "Return every tab in reading order of the tree, as `(tab depth last?)'.

Depth first, children under their parent, because a person who opened three
tabs from one page is reading one branch of their browsing and not three
unrelated pages."
  (define (walk tab)
    (cons (list tab (tab-depth tab) (tab-last? tab))
          (append-map walk (tab-children tab))))
  (append-map walk (tab-roots)))

(define (tab-index tab)
  "Return where TAB is in the reading order of the tree, or #f."
  (let loop ((lines (tab-lines)) (index 0))
    (cond ((null? lines) #f)
          ((eq? (car (car lines)) tab) index)
          (else (loop (cdr lines) (+ index 1))))))

(define (tab-current)
  "Return the tab a command acts on, making one when there is none.

A browser that has no page yet still needs somewhere for the first page to
go, and a tab is where a page goes."
  (cond (*current* *current*)
        ((pair? *tabs*)
         (set! *current* (car *tabs*))
         *current*)
        (else (tab-new #:select? #t))))

(define (tab-current! tab)
  "Make TAB the tab a command acts on, and return it."
  (set! *current* tab)
  tab)

(define (tab-selectable? tab)
  "Return #t when TAB is one of the tabs this browser has."
  (and (tab? tab) (memq tab *tabs*) #t))

(define* (tab-new #:key (parent #f) (buffer #f) (select? #t) (name #f))
  "Return a new tab, a child of PARENT, showing BUFFER.

A tab made without a buffer makes one, and the buffer is registered so that
the buffer list can see it: a page that no list mentions would be a page a
person could only find again by remembering the tab it was in."
  (let* ((id *next-id*)
         (made (or buffer
                 (make-buffer (or name
                                (string->symbol
                                 (format #f "*tab-~a*" id))))))
         (tab (make-tab id made parent)))
    (buffer-register! made)
    (set! *next-id* (+ id 1))
    (set! *tabs* (append *tabs* (list tab)))
    (when select? (tab-current! tab))
    tab))

(define (tab-of-buffer buffer)
  "Return the tab that shows BUFFER, or #f when it shows none."
  (and buffer
    (find (lambda (tab) (eq? (tab-buffer tab) buffer)) *tabs*)))

(define (tab-close! tab)
  "Remove TAB, giving its children to its parent, and return the next tab.

A branch that is closed keeps its shape: the children of a closed tab are the
parent's children, because the pages a person opened from a page belong to
the page that is still there.  The last tab is not closed, because a frame
with no page in it is a window with nothing to read."
  (cond ((not (tab? tab)) #f)
        ((null? (cdr *tabs*)) #f)
        (else
          (let ((parent (tab-parent tab)))
            (for-each (lambda (child) (tab-parent! child parent))
                      (tab-children tab))
            (set! *tabs* (remove (lambda (each) (eq? each tab)) *tabs*))
            (when (eq? *current* tab)
              (tab-current! (or (and parent (tab-selectable? parent) parent)
                              (car *tabs*))))
            (let ((buffer (tab-buffer tab)))
              (when buffer (kill-buffer buffer)))
            (tab-current)))))

(define (tab-next)
  "Return the tab after the current one in the tree, wrapping around."
  (let* ((lines (map car (tab-lines)))
         (current (tab-current)))
    (cond ((null? lines) #f)
          ((null? (cdr lines)) (car lines))
          (else
            (let loop ((rest lines))
              (cond ((null? rest) (car lines))
                    ((eq? (car rest) current)
                     (if (null? (cdr rest)) (car lines) (cadr rest)))
                    (else (loop (cdr rest)))))))))

(define (tab-previous)
  "Return the tab before the current one in the tree, wrapping around."
  (let* ((lines (map car (tab-lines)))
         (current (tab-current)))
    (cond ((null? lines) #f)
          ((null? (cdr lines)) (car lines))
          (else
            ;; Forwards, keeping the tab that was last seen: the tab before
            ;; this one is the one that was read before it in the tree, and
            ;; the tree is read depth first and not backwards.
            (let loop ((rest lines) (previous #f))
              (cond ((null? rest) (last lines))
                    ((eq? (car rest) current) (or previous (last lines)))
                    (else (loop (cdr rest) (car rest)))))))))

(define (tab-title tab)
  "Return what TAB is called: its page's title, or its buffer's name."
  (let ((buffer (tab-buffer tab)))
    (if buffer
      (or (buffer-local buffer 'navigisto-title #f)
        (format #f "~a" (buffer-name buffer)))
      "")))

(define (tab-name tab)
  "Return the name of TAB's buffer, which is what a buffer list shows."
  (let ((buffer (tab-buffer tab)))
    (if buffer (format #f "~a" (buffer-name buffer)) "")))

(define (tab-url tab)
  "Return the URL TAB is on, or #f when it has not been anywhere yet."
  (let ((buffer (tab-buffer tab)))
    (and buffer (buffer-local buffer 'navigisto-url #f))))
