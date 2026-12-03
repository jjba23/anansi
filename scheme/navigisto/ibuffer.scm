;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Ibuffer is the list of buffers as a buffer: every page, every tab, every
;;; *help*, one line each, with the columns that matter -- what it is called,
;;; which tab it is, how big it is, the mode it is read in and where it is.
;;;
;;; It is a buffer and not a dialog, which is the whole point of having done
;;; the work above it: the list is read with the keys a page is read with, a
;;; line is a buffer a person can visit, and marking a line for deletion is
;;; marking a buffer for deletion.  Nothing here is a new mechanism; it is the
;;; existing ones -- a buffer, a major mode, a keymap, commands -- pointed at
;;; the list of buffers.
;;;
;;; The line's runs carry the buffer it names, so what a command acts on is
;;; what is under the point and not what is at the same place on the screen:
;;; a list that sorted itself under a person's hands would still delete the
;;; buffer they were looking at.

;;; Code:

(define-module (navigisto ibuffer)
  #:use-module (ice-9 format)
  #:use-module (navigisto browse)
  #:use-module (navigisto buffer)
  #:use-module (navigisto command)
  #:use-module (navigisto keymap)
  #:use-module (navigisto mode)
  #:use-module (navigisto tab)
  #:use-module (navigisto util)
  #:use-module (navigisto window)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (ibuffer-buffer
            ibuffer-buffers
            ibuffer-text
            ibuffer-refresh!
            ibuffer-sort-key
            ibuffer-marked
            ibuffer-marked!
            ibuffer-line-at
            ibuffer-entry-at-point
            ibuffer-name-at-point
            navigisto-ibuffer))

;;; How the list is ordered, and what is marked for deletion.  Both are the
;;; list's own state -- a variable of the browser, not of a buffer -- because a
;;; buffer is emptied and drawn again every time the list is refreshed.
(define *sort-key* 'name)
(define *marked* '())

(define (ibuffer-sort-key)
  "Return what the list is ordered by: `name', `size', `mode' or `url'."
  *sort-key*)

(define (ibuffer-marked)
  "Return the names of the buffers marked for deletion, in the order marked."
  *marked*)

(define (ibuffer-marked! names)
  "Make NAMES the buffers marked for deletion, and return them."
  (set! *marked* names)
  *marked*)

(define (ibuffer-buffer)
  "Return the buffer the list is drawn in, making it when there is none."
  (get-buffer-create '*Ibuffer*))

(define (ibuffer-current-buffer)
  "Return the buffer the point is in, or #f when there is none."
  (navigisto-current-buffer))

;;; ---- The list ---------------------------------------------------------------

(define (buffer-size buffer)
  "Return how many characters BUFFER holds."
  (buffer-length buffer))

(define (buffer-url buffer)
  "Return the URL BUFFER is on, or the empty string when it is on none."
  (or (buffer-local buffer 'navigisto-url #f) ""))

(define (ibuffer-entry buffer)
  "Return what the list says about BUFFER, as an alist.

Every column is computed here and drawn later: a list whose meaning was
computed while it was being drawn could not be sorted, and a list that cannot
be sorted is a list a person scrolls."
  (let ((tab (tab-of-buffer buffer)))
    (list (cons 'name (format #f "~a" (buffer-name buffer)))
          (cons 'buffer buffer)
          (cons 'tab (and tab (tab-index tab)))
          (cons 'size (buffer-size buffer))
          (cons 'mode (format #f "~a" (buffer-major-mode buffer)))
          (cons 'url (buffer-url buffer))
          (cons 'current (eq? buffer (navigisto-current-buffer)))
          (cons 'modified (buffer-modified? buffer))
          (cons 'read-only (buffer-read-only? buffer))
          (cons 'marked (and (member (format #f "~a" (buffer-name buffer))
                                     *marked*)
                          #t)))))

(define (ibuffer-buffers)
  "Return the list's rows, one alist per buffer, in the order it is read."
  (let* ((entries (map ibuffer-entry (buffer-list)))
         (sorted (sort entries (ibuffer-order))))
    sorted))

(define (ibuffer-order)
  "Return the comparison the list is sorted by, kept from its sort key."
  (define (by-name one two)
    (string<? (alist-ref one 'name "") (alist-ref two 'name "")))
  (case *sort-key*
    ((size)
     (lambda (one two)
       (let ((a (alist-ref one 'size 0))
             (b (alist-ref two 'size 0)))
         (if (= a b) (by-name one two) (< a b)))))
    ((mode)
     (lambda (one two)
       (let ((a (alist-ref one 'mode ""))
             (b (alist-ref two 'mode "")))
         (if (string=? a b) (by-name one two) (string<? a b)))))
    ((url)
     (lambda (one two)
       (let ((a (alist-ref one 'url ""))
             (b (alist-ref two 'url "")))
         (if (string=? a b) (by-name one two) (string<? a b)))))
    (else by-name)))

(define (ibuffer-flag entry)
  "Return the flag column of ENTRY: deleted, current, modified, read-only."
  (string-append
   (cond ((alist-ref entry 'marked #f) "D")
         ((alist-ref entry 'current #f) ">")
         (else " "))
   (if (alist-ref entry 'modified #f) "*" " ")
   (if (alist-ref entry 'read-only #f) "%" " ")))

(define (ibuffer-text)
  "Return the text of the list and the runs that name the buffers on it.

A line's runs all carry the buffer the line is about, so the point anywhere
on a line is the point on that buffer: what `d' deletes is the buffer a
person is looking at."
  (let* ((entries (ibuffer-buffers))
         (name-width (max 16 (apply max 0 (map (lambda (entry)
                                                 (string-length
                                                  (alist-ref entry 'name "")))
                                               entries))))
         (mode-width 17)
         (header (format #f "~a ~a ~3a ~6a ~a ~a"
                         "   "
                         (pad-string "Name" name-width)
                         "Tab" "Size" (pad-string "Mode" mode-width)
                         "URL")))
    (let loop ((rows entries)
               (text (string-append header "\n"))
               (runs '()))
      (cond ((null? rows)
             (list text (reverse runs)))
            (else
              (let* ((entry (car rows))
                     (name (alist-ref entry 'name ""))
                     (flags (ibuffer-flag entry))
                     (tab (alist-ref entry 'tab #f))
                     (middle (format #f "~a ~a ~3a ~6a ~a ~a"
                                     flags
                                     (pad-string name name-width)
                                     (if (alist-ref entry 'tab #f)
                                       (number->string
                                        (alist-ref entry 'tab 0))
                                       "-")
                                     (alist-ref entry 'size 0)
                                     (pad-string (alist-ref entry 'mode "")
                                                 mode-width)
                                     (alist-ref entry 'url "")))
                     (start (string-length text))
                     (name-start (+ start 4))
                     (name-end (+ name-start (string-length name)))
                     (end (+ start (string-length middle) 1))
                     (properties (list (cons 'ibuffer-name name))))
                (loop (cdr rows)
                      (string-append text middle "\n")
                      (cons (make-run name-end end #:face 'default
                                      #:properties properties)
                            (cons (make-run name-start name-end #:face 'bold
                                            #:properties properties)
                                  (cons (make-run start name-start
                                                  #:face 'list-marker
                                                  #:properties properties)
                                        runs))))))))))

(define (ibuffer-name-in buffer)
  "Return the buffer the line of BUFFER's point names, or #f."
  (and buffer
    (buffer-property-at buffer
                        (buffer-line-start buffer (buffer-point buffer))
                        'ibuffer-name)))

(define (ibuffer-refresh!)
  "Draw the list again, and return its buffer.

The point is put back on the line of the buffer it was on, because a list
refreshed out from under a person is a list that moves the line they were
about to delete."
  (let* ((buffer (ibuffer-buffer))
         (here (ibuffer-name-in buffer))
         (line (buffer-line-number buffer (buffer-point buffer))))
    ;; The mode is on before the list is written, because the list says what
    ;; mode every buffer is in -- its own included.
    (unless (eq? (buffer-major-mode buffer) 'ibuffer-mode)
      (enable-mode! buffer 'ibuffer-mode))
    (let* ((written (ibuffer-text))
           (text (car written))
           (runs (cadr written)))
      (buffer-erase buffer)
      (buffer-insert-runs buffer text runs))
    (buffer-point! buffer
                   (or (and here (ibuffer-line-of here buffer 0))
                     (buffer-goto-line
                      buffer
                      (max 1 (min line (length (buffer-lines buffer)))))))
    buffer))

(define (ibuffer-line-of name buffer fallback)
  "Return where the line that names NAME begins in BUFFER, or FALLBACK."
  (let loop ((position 0))
    (cond ((>= position (buffer-length buffer)) fallback)
          ((equal? name (buffer-property-at buffer position 'ibuffer-name))
           position)
          (else (loop (+ 1 (buffer-line-end buffer position)))))))

(define (ibuffer-name-at-point)
  "Return the name of the buffer the line at the point names, or #f."
  (let ((buffer (ibuffer-current-buffer)))
    (and buffer
      (buffer-property-at buffer
                          (buffer-line-start buffer (buffer-point buffer))
                          'ibuffer-name))))

(define (ibuffer-entry-at-point)
  "Return the entry the line at the point names, or #f."
  (let ((name (ibuffer-name-at-point)))
    (and name
      (find (lambda (entry) (equal? (alist-ref entry 'name "") name))
            (ibuffer-buffers)))))

;;; ---- Commands ---------------------------------------------------------------

(define (ibuffer-move! count)
  "Move the point COUNT lines of the list, and return where it is."
  (let ((buffer (ibuffer-current-buffer)))
    (when buffer
      (let* ((line (buffer-line-number buffer (buffer-point buffer)))
             (target (max 1 (min (+ line count)
                                 (- (length (buffer-lines buffer)) 1))))
             (start (buffer-goto-line buffer target)))
        (buffer-point! buffer start)
        (navigisto-ensure-visible!)))
    #t))

(define (ibuffer-visit! other?)
  "Show the buffer the line at the point names, and return it.

A visited buffer is read where it was left, and a buffer that is a tab's
makes that tab the current one: the list is a way into a reading and not a
list of things to look at."
  (let ((entry (ibuffer-entry-at-point)))
    (when entry
      (let* ((buffer (alist-ref entry 'buffer #f))
             (start (or (buffer-local buffer 'navigisto-window-start 1) 1)))
        (if other?
          (navigisto-show-buffer! buffer)
          (let* ((window (navigisto-selected-window))
                 (shown (window-scroll-to (window-set-buffer window buffer)
                                          start)))
            (navigisto-window-replace! window shown)
            (let ((tab (tab-of-buffer buffer)))
              (when tab (tab-current! tab)))))
        (navigisto-message (format #f "~a" (alist-ref entry 'name "")))
        buffer))))

(define (ibuffer-mark! mark?)
  "Mark the buffer the line at the point names for deletion, or unmark it.

The list is drawn again so the flag is the buffer's and not a mark drawn over
a line: a mark that lived only on the screen would be a mark the next refresh
forgot."
  (let ((buffer (ibuffer-current-buffer))
        (name (ibuffer-name-at-point)))
    (when name
      (set! *marked*
            (if mark?
              (cons name (remove (lambda (each) (equal? each name)) *marked*))
              (remove (lambda (each) (equal? each name)) *marked*)))
      (let ((line (buffer-line-number buffer (buffer-point buffer))))
        (ibuffer-refresh!)
        (buffer-point! (ibuffer-buffer)
                       (buffer-goto-line (ibuffer-buffer) (max 1 line))))
      (navigisto-message
       (format #f "~a ~a" (if mark? "Marked" "Unmarked") name)))))

(define-command (ibuffer-next-line)
                "Move the point to the next buffer of the list."
                (interactive (list))
                (ibuffer-move! 1))

(define-command (ibuffer-previous-line)
                "Move the point to the buffer before this one of the list."
                (interactive (list))
                (ibuffer-move! -1))

(define-command (ibuffer-visit)
                "Read the buffer the line at the point names."
                (interactive (list))
                (ibuffer-visit! #f))

(define-command (ibuffer-visit-other-window)
                "Read the buffer the line at the point names beside the page."
                (interactive (list))
                (ibuffer-visit! #t))

(define-command (ibuffer-mark-delete)
                "Mark the buffer the line at the point names for deletion."
                (interactive (list))
                (ibuffer-mark! #t)
                (ibuffer-move! 1))

(define-command (ibuffer-unmark)
                "Unmark the buffer the line at the point names."
                (interactive (list))
                (ibuffer-mark! #f))

(define-command (ibuffer-unmark-all)
                "Unmark every buffer of the list."
                (interactive (list))
                (ibuffer-marked! '())
                (ibuffer-refresh!)
                (navigisto-message "Nothing is marked."))

(define-command (ibuffer-execute)
                "Delete the buffers marked for deletion, and draw the list again."
                (interactive (list))
                (let* ((marked *marked*)
                       (doomed (filter-map (lambda (name)
                                             (find-buffer (string->symbol name)))
                                           marked)))
                  (ibuffer-marked! '())
                  (for-each
                   (lambda (name)
                     ;; A mark is a name because a name is what a list shows;
                     ;; a lookup is a symbol because that is what a buffer is
                     ;; called.
                     (let* ((buffer (find-buffer (string->symbol name)))
                            (tab (and buffer (tab-of-buffer buffer))))
                       (cond ((not buffer) #f)
                             ;; A page is closed by closing the tab it is
                             ;; in, because a tab that vanished from the list
                             ;; and stayed in the panel would be two owners of
                             ;; one page.
                             (tab (tab-close! tab))
                             (else (kill-buffer buffer)))))
                   marked)
                  ;; A window that showed a buffer that is gone shows the page
                  ;; that took its place: a window with a page no list mentions
                  ;; is a reading a person cannot get back to.
                  (let ((page (navigisto-buffer)))
                    (for-each (lambda (buffer)
                                (when page (navigisto-replace-buffer! buffer page)))
                              doomed))
                  (ibuffer-refresh!)
                  (navigisto-message
                   (format #f "~a deleted" (length marked)))))

(define-command (ibuffer-sort)
                "Order the list by the next column, and draw it again."
                (interactive (list))
                (set! *sort-key* (case *sort-key*
                                   ((name) 'size)
                                   ((size) 'mode)
                                   ((mode) 'url)
                                   (else 'name)))
                (ibuffer-refresh!)
                (navigisto-message (format #f "Sorted by ~a" *sort-key*)))

(define-command (ibuffer-refresh)
                "Draw the list again."
                (interactive (list))
                (ibuffer-refresh!)
                (navigisto-message
                 (format #f "~a buffers" (length (buffer-list)))))

(define-command (ibuffer-quit)
                "Stop reading the list and read the page again."
                (interactive (list))
                (let ((page (navigisto-buffer)))
                  (when page
                    (let* ((window (navigisto-selected-window))
                           (start (or (buffer-local page 'navigisto-window-start 1)
                                    1))
                           (shown (window-scroll-to (window-set-buffer window page)
                                                    start)))
                      (navigisto-window-replace! window shown)))))

;;; ---- The mode the list is read in -------------------------------------------

(define *ibuffer-keymap* (make-keymap #:name 'ibuffer-mode-keymap))
(define-key! *ibuffer-keymap* "n" 'ibuffer-next-line)
(define-key! *ibuffer-keymap* "p" 'ibuffer-previous-line)
(define-key! *ibuffer-keymap* "<down>" 'ibuffer-next-line)
(define-key! *ibuffer-keymap* "<up>" 'ibuffer-previous-line)
(define-key! *ibuffer-keymap* "<return>" 'ibuffer-visit)
(define-key! *ibuffer-keymap* "o" 'ibuffer-visit-other-window)
(define-key! *ibuffer-keymap* "d" 'ibuffer-mark-delete)
(define-key! *ibuffer-keymap* "u" 'ibuffer-unmark)
(define-key! *ibuffer-keymap* "U" 'ibuffer-unmark-all)
(define-key! *ibuffer-keymap* "x" 'ibuffer-execute)
(define-key! *ibuffer-keymap* "s" 'ibuffer-sort)
(define-key! *ibuffer-keymap* "g" 'ibuffer-refresh)
(define-key! *ibuffer-keymap* "q" 'ibuffer-quit)
(define-major-mode! 'ibuffer-mode #:keymap *ibuffer-keymap*)

(define-command (navigisto-ibuffer)
                "Read the list of buffers, beside the page."
                (interactive (list))
                (let ((buffer (ibuffer-refresh!)))
                  (navigisto-show-buffer! buffer #:select? #t)
                  ;; Drawn again now that the list is the buffer the point is
                  ;; in, so the flag that says which buffer is being read says
                  ;; the truth.
                  (ibuffer-refresh!)
                  (navigisto-message
                   (format #f "~a buffers" (length (buffer-list))))))
