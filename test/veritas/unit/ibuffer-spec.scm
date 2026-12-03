;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto ibuffer), the list of buffers as a buffer.
;;;
;;; The case that matters is that a line of the list is a buffer and not a
;;; place on the screen: the run a line is drawn with carries the buffer it
;;; names, so a mark, a visit and a deletion act on what a person is looking
;;; at even after the list has been sorted under their hands.

;;; Code:

(define-module (veritas unit ibuffer-spec)
  #:use-module (ice-9 format)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto command)
  #:use-module (navigisto ibuffer)
  #:use-module (navigisto init)
  #:use-module (navigisto tab)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (veritas support)
  #:use-module (veritas veritas)
  #:export (spec))

(define page-path "/tmp/navigisto-ibuffer-spec.html")

(define (lines-of buffer)
  "Return the lines of BUFFER as a list of strings."
  (buffer-lines (if (buffer? buffer) buffer (find-buffer '*Ibuffer*))))

(define (line-with buffer text)
  "Return the line of BUFFER that holds TEXT, or #f."
  (find (lambda (line) (contains? line text)) (buffer-lines buffer)))

(define (point-at! buffer text)
  "Put BUFFER's point on the line that holds TEXT, and return the line."
  (let ((start (let loop ((position 0))
                 (cond ((>= position (buffer-length buffer)) 0)
                       ((contains? (buffer-substring
                                    buffer position
                                    (buffer-line-end buffer position))
                                   text)
                        position)
                       (else (loop (+ 1 (buffer-line-end buffer position))))))))
    (buffer-point! buffer start)
    start))

(define (page-name)
  "Return the name the page's buffer has, which is the page's title."
  (format #f "~a" (buffer-name (tab-buffer (car (tab-list))))))

(define (prepare!)
  "Browse a page in a tab, and return the ibuffer buffer drawn for it.

Every case starts with no buffers and no tabs, because the list is the list
of every buffer: a case that inherited the buffers of the case before it
would be a case about a list nobody could predict."
  (for-each kill-buffer (buffer-list))
  (tab-reset!)
  (write-file-string page-path
                     "<html><head><title>Listed</title></head><body><p>words</p></body></html>")
  (init-browser! #:engine 'file)
  (browse-url page-path)
  (command-execute 'navigisto-ibuffer))

(define ibuffer-test-suite
  (suite "ibuffer test suite"
    #:shuffle? #f #:concurrent? #f
    (test "The List Is A Buffer Of Buffers"
      (prepare!)
      (let ((buffer (find-buffer '*Ibuffer*)))
        (assert-true (not (not buffer))
          #:name "The list has a buffer")
        (assert-equal #:expect 'ibuffer-mode #:got (buffer-major-mode buffer)
          #:name "Which is read in ibuffer-mode")
        (assert-true (contains? (car (buffer-lines buffer)) "Name")
          #:name "Its first line names the columns")
        (assert-true (contains? (car (buffer-lines buffer)) "Tab")
          #:name "One of which is the tab a buffer is in")
        (assert-true (not (null? (line-with buffer (page-name))))
          #:name "And every buffer has a line")))

    (test "A Line Names The Buffer It Is About"
      (prepare!)
      (let ((buffer (find-buffer '*Ibuffer*)))
        (point-at! buffer (page-name))
        (assert-equal #:expect (page-name) #:got (ibuffer-name-at-point)
          #:name "The buffer under the point is the buffer the line names")
        (let ((entry (ibuffer-entry-at-point)))
          (assert-true (not (not entry))
            #:name "And its row is a row of the list")
          (assert-equal #:expect "navigisto-mode"
            #:got (alist-ref entry 'mode 'none)
            #:name "Which says the mode it is read in"))))

    (test "Marking A Line Marks A Buffer"
      (prepare!)
      (let ((buffer (find-buffer '*Ibuffer*)))
        (point-at! buffer (page-name))
        (command-execute 'ibuffer-mark-delete)
        (assert-equal #:expect (list (page-name)) #:got (ibuffer-marked)
          #:name "The buffer the line names is marked for deletion")
        (assert-true (contains? (line-with buffer (page-name)) "D")
          #:name "And the line is flagged as marked")
        (point-at! buffer (page-name))
        (command-execute 'ibuffer-unmark)
        (assert-equal #:expect '() #:got (ibuffer-marked)
          #:name "Unmarking takes the mark away")))

    (test "The List Is Ordered By A Column"
      (prepare!)
      (let ((buffer (find-buffer '*Ibuffer*)))
        (command-execute 'ibuffer-sort)
        (assert-equal #:expect 'size #:got (ibuffer-sort-key)
          #:name "The sort key moves to the next column")
        (assert-true (contains? (car (drop (buffer-lines buffer) 1))
                                (page-name))
          #:name "The smallest buffer is the one at the top")
        (command-execute 'ibuffer-sort)
        (command-execute 'ibuffer-sort)
        (command-execute 'ibuffer-sort)
        (assert-equal #:expect 'name #:got (ibuffer-sort-key)
          #:name "And comes back round to the name")))

    (test "Executing A Deletion Closes What Was Marked"
      (prepare!)
      (for-each kill-buffer (buffer-list))
      (tab-reset!)
      (let* ((one (tab-new #:select? #t))
             (two (tab-new #:parent one #:select? #t)))
        (browse-url page-path)
        (command-execute 'navigisto-ibuffer)
        (let ((buffer (find-buffer '*Ibuffer*)))
          (point-at! buffer (format #f "~a" (buffer-name (tab-buffer two))))
          (command-execute 'ibuffer-mark-delete)
          (command-execute 'ibuffer-execute)
          (assert-equal #:expect (list one) #:got (tab-list)
            #:name "The marked tab is closed")
          (assert-equal #:expect '() #:got (ibuffer-marked)
            #:name "And nothing is marked afterwards"))))

    (test "Visiting A Buffer Reads It Where It Was Left"
      (prepare!)
      (let* ((tab (navigisto-current-tab))
             (buffer (tab-buffer tab))
             (ibuf (find-buffer '*Ibuffer*)))
        (buffer-local! buffer 'navigisto-window-start 1)
        (point-at! ibuf (format #f "~a" (buffer-name buffer)))
        (command-execute 'ibuffer-visit)
        (assert-equal #:expect buffer #:got (navigisto-current-buffer)
          #:name "The buffer the line named is the one the window shows")
        (assert-equal #:expect tab #:got (tab-current)
          #:name "And its tab is the tab being read")))))

(define (spec)
  (veritas-run ibuffer-test-suite))
