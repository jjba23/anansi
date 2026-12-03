;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; A buffer is a named piece of text with faces on it, and a point in it.
;;; It is what a page becomes once the renderer has drawn it: the text a
;;; person reads, the links they can follow, and the position they are at.
;;;
;;; The text is a string and the faces are runs beside it, which is what
;;; makes a rendered page cheap to scroll: a page is drawn once into a
;;; buffer, and a keystroke reads a run rather than re-rendering the page.
;;; A run always covers the text -- every insertion records one, even for
;;; plain text -- so no character is ever without a face to draw it, and a
;;; gap can never be mistaken for the default face at the wrong place.
;;;
;;; Buffers are mutable, as they are in Emacs: a page is read into one and
;;; a command changes it.  The values it is built from -- runs, faces,
;;; properties -- are not, so a renderer hands over what it drew and keeps
;;; no reference to the buffer that took it.

;;; Code:

(define-module (navigisto buffer)
  #:use-module (ice-9 format)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (make-run
            run?
            run-start
            run-end
            run-face
            run-properties
            run-length
            make-buffer
            buffer?
            buffer-name
            buffer-name!
            buffer-text
            buffer-runs
            buffer-point
            buffer-point!
            buffer-mark
            buffer-mark!
            buffer-major-mode
            buffer-major-mode!
            buffer-minor-modes
            buffer-minor-modes!
            buffer-locals
            buffer-local
            buffer-local!
            buffer-read-only?
            buffer-modified?
            buffer-modified!
            find-buffer
            get-buffer-create
            buffer-register!
            buffer-list
            kill-buffer
            current-buffer
            with-current-buffer
            buffer-insert
            buffer-insert-runs
            buffer-delete-region
            buffer-erase
            buffer-substring
            buffer-length
            buffer-runs-in
            buffer-face-at
            buffer-property-at
            buffer-next-property
            buffer-previous-property
            buffer-lines
            buffer-line-number
            buffer-line-start
            buffer-line-end
            buffer-goto-line
            buffer-strip-faces))

(define-record-type <run>
  (%make-run start end face properties)
  run?
  (start run-start)
  (end run-end)
  (face run-face)
  (properties run-properties))

(define* (make-run start end #:key (face 'default) (properties '()))
  "Return the run covering START up to END, drawn in FACE.

PROPERTIES is a plist a command reads back with `buffer-property-at';
the renderer puts the URL of a link there, which is what `RET' follows."
  (%make-run start end face properties))

(define (run-length run)
  "Return how many characters RUN covers."
  (- (run-end run) (run-start run)))

(define-record-type <buffer>
  (%make-buffer name text runs point mark major-mode minor-modes locals
                read-only modified)
  buffer?
  (name buffer-name set-buffer-name!)
  (text buffer-text set-buffer-text!)
  (runs buffer-runs set-buffer-runs!)
  (point buffer-point buffer-point!)
  (mark buffer-mark buffer-mark!)
  (major-mode buffer-major-mode buffer-major-mode!)
  (minor-modes buffer-minor-modes buffer-minor-modes!)
  (locals buffer-locals set-buffer-locals!)
  (read-only buffer-read-only?)
  (modified buffer-modified? buffer-modified!))

(define *buffers* '())

(define current-buffer (make-parameter #f))

(define* (make-buffer name #:key (text "") (runs '()) (major-mode 'fundamental-mode))
  "Return a new buffer called NAME holding TEXT drawn with RUNS.

A new buffer's point is at the start, which is where a page is read from
when it is drawn into a window."
  (%make-buffer name text
                (if (and (string-empty? text) (null? runs))
                  '()
                  (if (null? runs)
                    (list (make-run 0 (string-length text)))
                    runs))
                0 #f major-mode '() '() #f #f))

(define (next-buffer-name name)
  "Return NAME, or the first NAME<n> nothing is called.

A page called the same as another page is two pages with one name, and a
list of buffers that showed two lines the same would be a list a person
could not use to choose between them."
  (let loop ((count 1))
    (let* ((candidate (if (= count 1)
                        (format #f "~a" name)
                        (format #f "~a<~a>" name count)))
           (symbol (string->symbol candidate)))
      (if (find-buffer symbol) (loop (+ count 1)) symbol))))

(define (buffer-name! buffer name)
  "Call BUFFER NAME, and return it.

A buffer's name is how a person finds it in a list of buffers, so the name of
a page is the title of the page: a list of four buffers called `*tab 3*' is a
list of four pages nobody can tell apart."
  (set-buffer-name! buffer (next-buffer-name name))
  buffer)

(define (find-buffer name)
  "Return the buffer called NAME, or #f when there is none."
  (find (lambda (buffer) (eq? (buffer-name buffer) name)) *buffers*))

(define (buffer-register! buffer)
  "Add BUFFER to the list of buffers, and return it.

A buffer made by a caller that did not ask the browser for one -- a tab's
page, a help buffer -- is a buffer like any other: a list that only knew
about the buffers it had made itself would be a list a person could not use
to find the page they were reading."
  (unless (memq buffer *buffers*)
    (set! *buffers* (append *buffers* (list buffer))))
  buffer)

(define (get-buffer-create name)
  "Return the buffer called NAME, making one when there is none."
  (or (find-buffer name)
    (buffer-register! (make-buffer name))))

(define (buffer-list)
  "Return every buffer, in the order they were made."
  *buffers*)

(define (kill-buffer buffer)
  "Remove BUFFER from the list, and return the buffers that remain.

The buffer itself is a value and is not emptied: a command that killed a
buffer still holds it, and reading it after killing it is reading a page
that is no longer on screen rather than one that was erased."
  (set! *buffers* (remove (lambda (each) (eq? each buffer)) *buffers*))
  *buffers*)

(define (with-current-buffer buffer thunk)
  "Call THUNK with BUFFER as the current buffer, and return what it returned."
  (parameterize ((current-buffer buffer)) (thunk)))

(define (buffer-local buffer key default)
  "Return the value KEY names in BUFFER's locals, or DEFAULT."
  (alist-ref (buffer-locals buffer) key default))

(define (buffer-local! buffer key value)
  "Bind KEY to VALUE in BUFFER's locals, and return BUFFER."
  (set-buffer-locals! buffer (alist-set (buffer-locals buffer) key value))
  buffer)

(define (buffer-length buffer)
  "Return how many characters BUFFER holds."
  (string-length (buffer-text buffer)))

;;; ---- Inserting and deleting --------------------------------------------------

(define (shift-run run offset)
  "Return RUN moved by OFFSET characters."
  (%make-run (+ (run-start run) offset)
             (+ (run-end run) offset)
             (run-face run)
             (run-properties run)))

(define (run-split-at run position)
  "Return the two runs RUN becomes when it is cut at POSITION, or #f.

A run that ends at POSITION is not cut, and one that starts there is not
either: the answer is #f so the caller knows there is nothing to split."
  (if (and (> position (run-start run)) (< position (run-end run)))
    (list (%make-run (run-start run) position
                     (run-face run) (run-properties run))
          (%make-run position (run-end run)
                     (run-face run) (run-properties run)))
    #f))

(define (buffer-replace! buffer text)
  "Replace the whole of BUFFER's text with TEXT, and return BUFFER.

The runs are replaced by one plain run, because text that arrived without
runs has no faces to keep: a renderer that wanted faces calls
`buffer-insert-runs' instead."
  (set-buffer-text! buffer text)
  (set-buffer-runs! buffer (if (string-empty? text)
                             '()
                             (list (make-run 0 (string-length text)))))
  (buffer-point! buffer (min (buffer-point buffer) (string-length text)))
  (buffer-modified! buffer #t)
  buffer)

(define* (buffer-insert buffer text #:key (face 'default) (properties '()))
  "Insert TEXT at BUFFER's point, drawn in FACE, and return BUFFER.

The point ends after what was inserted, which is what makes an insertion
in the minibuffer put the cursor where the person is about to type."
  (let* ((point (buffer-point buffer))
         (old (buffer-text buffer))
         (new-text (string-append (substring old 0 point)
                                  text
                                  (substring old point (string-length old))))
         (length (string-length text))
         (before '())
         (after '())
         (cut #f))
    (for-each (lambda (run)
                (cond ((<= (run-end run) point)
                       (set! before (append before (list run))))
                      ((>= (run-start run) point)
                       (set! after (append after (list run))))
                      (else (set! cut (run-split-at run point)))))
              (buffer-runs buffer))
    (set-buffer-text! buffer new-text)
    (set-buffer-runs! buffer
                      (append before
                              (if cut (list (car cut)) '())
                              (list (make-run point (+ point length)
                                              #:face face
                                              #:properties properties))
                              (if cut (list (shift-run (cadr cut) length)) '())
                              (map (lambda (run) (shift-run run length)) after)))
    (buffer-point! buffer (+ point length))
    (buffer-modified! buffer #t)
    buffer))

(define (buffer-insert-runs buffer text runs)
  "Insert TEXT at BUFFER's point drawn with RUNS, and return BUFFER.

RUNS are relative to TEXT, as the renderer produces them, so a renderer
does not have to know where in the buffer the page starts."
  (let* ((point (buffer-point buffer))
         (old (buffer-text buffer))
         (new-text (string-append (substring old 0 point)
                                  text
                                  (substring old point (string-length old))))
         (length (string-length text))
         (before '())
         (after '())
         (cut #f))
    (for-each (lambda (run)
                (cond ((<= (run-end run) point)
                       (set! before (append before (list run))))
                      ((>= (run-start run) point)
                       (set! after (append after (list run))))
                      (else (set! cut (run-split-at run point)))))
              (buffer-runs buffer))
    (set-buffer-text! buffer new-text)
    (set-buffer-runs! buffer
                      (append before
                              (if cut (list (car cut)) '())
                              (map (lambda (run)
                                     (shift-run run point))
                                   runs)
                              (if cut (list (shift-run (cadr cut) length)) '())
                              (map (lambda (run) (shift-run run length)) after)))
    (buffer-point! buffer (+ point length))
    (buffer-modified! buffer #t)
    buffer))

(define (buffer-delete-region buffer start end)
  "Remove START up to END from BUFFER, and return BUFFER.

The point is moved to START when it was inside the region, which is where
a person expects the cursor after deleting around it."
  (let* ((start (max 0 (min start (buffer-length buffer))))
         (end (max start (min end (buffer-length buffer))))
         (length (- end start))
         (old (buffer-text buffer))
         (new-text (string-append (substring old 0 start)
                                  (substring old end (string-length old))))
         (runs '()))
    (for-each
     (lambda (run)
       (let ((from (run-start run))
             (to (run-end run)))
         (cond ((<= to start)
                (set! runs (append runs (list run))))
               ((>= from end)
                (set! runs (append runs (list (shift-run run (- length))))))
               (else
                 ;; The part of the run before the region survives where it
                 ;; starts before it, and the part after it moves back by the
                 ;; length of what was removed.
                 (when (< from start)
                   (set! runs (append runs
                                      (list (%make-run from start
                                                       (run-face run)
                                                       (run-properties run))))))
                 (when (> to end)
                   (set! runs (append runs
                                      (list (%make-run start
                                                       (- to length)
                                                       (run-face run)
                                                       (run-properties run))))))))))
     (buffer-runs buffer))
    (set-buffer-text! buffer new-text)
    (set-buffer-runs! buffer runs)
    (let ((point (buffer-point buffer)))
      (buffer-point! buffer (if (<= point start)
                              point
                              (if (< point end) start (- point length)))))
    (buffer-modified! buffer #t)
    buffer))

(define (buffer-erase buffer)
  "Remove everything BUFFER holds, and return BUFFER."
  (buffer-replace! buffer "")
  (buffer-point! buffer 0)
  buffer)

(define (buffer-substring buffer start end)
  "Return the text of BUFFER between START and END."
  (let* ((start (max 0 (min start (buffer-length buffer))))
         (end (max 0 (min end (buffer-length buffer)))))
    (substring (buffer-text buffer) start end)))

(define (buffer-strip-faces buffer)
  "Return BUFFER's text with every face dropped, as a page's text alone."
  (buffer-text buffer))

;;; ---- Reading what is at a position ------------------------------------------

(define (buffer-runs-in buffer start end)
  "Return the runs of BUFFER inside START up to END, gaps filled with plain runs.

A caller that draws a window's lines is given runs that cover them, so a
gap can never be drawn as nothing rather than as the default face."
  (let* ((start (max 0 (min start (buffer-length buffer))))
         (end (max 0 (min end (buffer-length buffer)))))
    (let loop ((runs (buffer-runs buffer)) (position start) (answer '()))
      (cond ((>= position end) (reverse answer))
            ((null? runs)
             (loop '() end
                   (cons (make-run position end) answer)))
            ((<= (run-end (car runs)) position)
             (loop (cdr runs) position answer))
            (else
              (let* ((run (car runs))
                     (from (max start (run-start run)))
                     (to (min end (run-end run))))
                (cond ((> from position)
                       ;; The gap before the run is the default face.
                       (loop runs from
                             (cons (make-run position from) answer)))
                      ((>= to from)
                       (loop (cdr runs) to
                             (cons (make-run from to
                                             #:face (run-face run)
                                             #:properties (run-properties run))
                                   answer)))
                      (else (loop (cdr runs) position answer)))))))))

(define (buffer-face-at buffer position)
  "Return the face drawn at POSITION, or the default face at the end."
  (let ((runs (buffer-runs-in buffer position
                              (min (buffer-length buffer) (+ position 1)))))
    (if (null? runs) 'default (run-face (car runs)))))

(define (buffer-property-at buffer position property)
  "Return PROPERTY at POSITION, or #f when the text there has none."
  (let ((runs (buffer-runs-in buffer position
                              (min (buffer-length buffer) (+ position 1)))))
    (if (null? runs)
      #f
      (alist-ref (run-properties (car runs)) property #f))))

(define (buffer-next-property buffer property position)
  "Return the position of the next PROPERTY at or after POSITION, or #f.

The search is over the runs and not the characters, so a page of a
thousand links is a scan of its links rather than of its letters."
  (let ((runs (buffer-runs-in buffer position (buffer-length buffer))))
    (let ((run (find (lambda (run)
                       (alist-ref (run-properties run) property #f))
                     runs)))
      (and run (run-start run)))))

(define (buffer-previous-property buffer property position)
  "Return the position of the last PROPERTY before POSITION, or #f."
  (let ((runs (buffer-runs-in buffer 0 (min (buffer-length buffer) position))))
    (let ((run (find (lambda (run)
                       (alist-ref (run-properties run) property #f))
                     (reverse runs))))
      (and run (run-start run)))))

;;; ---- Lines ------------------------------------------------------------------

(define (buffer-lines buffer)
  "Return BUFFER's text split at its newlines."
  (string-split-lines (buffer-text buffer)))

(define (buffer-line-start buffer position)
  "Return the position of the first character of the line holding POSITION."
  (let ((text (buffer-text buffer)))
    (let loop ((index (min position (string-length text))))
      (if (or (= index 0) (char=? (string-ref text (- index 1)) #\newline))
        index
        (loop (- index 1))))))

(define (buffer-line-end buffer position)
  "Return the position of the newline that ends the line holding POSITION."
  (let ((text (buffer-text buffer)))
    (let loop ((index (min position (string-length text))))
      (if (or (= index (string-length text))
            (char=? (string-ref text index) #\newline))
        index
        (loop (+ index 1))))))

(define (buffer-line-number buffer position)
  "Return which line POSITION is on, counting from one."
  (let ((text (buffer-substring buffer 0 (min position (buffer-length buffer)))))
    (+ 1 (length (filter (lambda (ch) (char=? ch #\newline))
                         (string->list text))))))

(define (buffer-goto-line buffer line)
  "Return the position of the first character of LINE, counting from one."
  (let loop ((index 0) (line line))
    (cond ((<= line 1) index)
          ((>= index (buffer-length buffer)) (buffer-length buffer))
          ((char=? (string-ref (buffer-text buffer) index) #\newline)
           (loop (+ index 1) (- line 1)))
          (else (loop (+ index 1) line)))))
