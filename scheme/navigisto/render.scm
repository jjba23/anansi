;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; This turns the document an engine handed back into the text a person
;;; reads and the faces it is drawn with.  It is the browser's own reader
;;; mode: no engine draws any of it, which is why a page looks the same
;;; whether Chrome or Ladybird fetched it.
;;;
;;; It works in three passes, and each is a rule that a page needs.  The
;;; first turns the tree into words, spaces and line breaks, so that the
;;; indentation of the page's source is not the page's layout.  The second
;;; drops the whitespace a page should not show -- a space at the start of
;;; a line, two blank lines where one was meant.  The third fills the
;;; words to the width the page is drawn at.  The faces are carried by the
;;; words through all three, which is what keeps a link a link after it has
;;; been wrapped, and the URL on it is what `RET' follows.
;;;
;;; A table is the one element that cannot wait for the third pass: a
;;; column is as wide as the widest cell in it, and a cell wraps inside its
;;; column, so a table is laid out where it is read, at the width of the
;;; page, and handed to the third pass as lines that are already filled.
;;; That is the only place where the reader needs to know how wide the
;;; window is before it is done reading.

;;; Code:

(define-module (navigisto render)
  #:use-module (ice-9 format)
  #:use-module (ice-9 regex)
  #:use-module (navigisto buffer)
  #:use-module (navigisto dom)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (*link-refs*
            render-dom
            render-html
            render-into-buffer!
            render-links
            render-text
            render-node))

(define *link-refs* (make-parameter #f))

;;; A page lays itself out in pixels and this browser lays a page out in
;;; columns, so the two are counted against each other where a page says how
;;; wide a thing is: a cell of the window's monospace face is taken as eight
;;; pixels, and an indent is capped at twenty-four columns, because an indent
;;; wider than the window is a page with nothing left to read beside it.

(define *column-pixels* 8)
(define *indent-columns* 24)

;;; A token is `(word TEXT FACE PROPERTIES)', `(space)', `(newline)',
;;; `(rule)', `(gap)', `(indent COLUMNS)' or `(lines LINES)'.
;;;
;;; A gap is the place a link ends: the browser put nothing there, and
;;; whether a space is needed is a question about the words on either side,
;;; which `tidy-tokens' answers.  An indent is a gap a page asked for in
;;; pixels and the reader counts in columns.  Lines are a table already laid
;;; out: a table is the one element whose drawing needs the width of the
;;; page, so it is filled where it is read and handed on as lines of
;;; segments, which is what the window draws.

(define (word-token text face properties) (list 'word text face properties))
(define (space-token) (list 'space))
(define (newline-token) (list 'newline))
(define (rule-token) (list 'rule))
(define (gap-token) (list 'gap))
(define (indent-token columns) (list 'indent columns))
(define (lines-token lines) (list 'lines lines))

(define (inline-face tag)
  "Return the face an inline TAG is drawn in."
  (case tag
    ((b strong) 'bold)
    ((i em cite var) 'italic)
    ((u ins) 'underline)
    ((s del strike) 'strike-through)
    ((code kbd samp tt) 'code)
    ((mark) 'highlight)
    ((small sub sup) 'small-text)
    ((a) 'link)
    ((q) 'italic)
    ((abbr acronym) 'underline)
    (else 'default)))

(define (heading-face tag)
  (case tag
    ((h1) 'heading-1)
    ((h2) 'heading-2)
    ((h3) 'heading-3)
    (else 'heading-4)))

(define (marker depth ordered? index)
  "Return the marker a list item is drawn with at DEPTH."
  (let ((indent (make-string (* depth 2) #\space)))
    (if ordered?
      (format #f "~a~a. " indent index)
      (format #f "~a• " indent))))

(define (text-tokens text face properties)
  "Return TEXT as words and spaces, its runs of space collapsed to one.

A newline in a text node is space rather than a line break, because the
line breaks of a page are its block elements; a `pre' element is the one
element whose newlines are kept, and it is read by `pre-tokens'."
  (let ((collapsed (regexp-substitute/global #f "[ \t\r\n\f]+" text
                                             'pre " " 'post)))
    (let loop ((chars (string->list collapsed)) (current '()) (tokens '()))
      (cond ((null? chars)
             (reverse (if (null? current)
                        tokens
                        (cons (word-token (list->string (reverse current))
                                          face properties)
                              tokens))))
            ((char=? (car chars) #\space)
             (loop (cdr chars) '()
                   (cons (space-token)
                         (if (null? current)
                           tokens
                           (cons (word-token (list->string (reverse current))
                                             face properties)
                                 tokens)))))
            (else (loop (cdr chars) (cons (car chars) current) tokens))))))

(define (pre-tokens text face properties)
  "Return TEXT as words, spaces and newlines, with its layout kept."
  (let loop ((chars (string->list text)) (current '()) (tokens '()))
    (define (flush tokens)
      (if (null? current)
        tokens
        (cons (word-token (list->string (reverse current)) face properties)
              tokens)))
    (cond ((null? chars) (reverse (flush tokens)))
          ((char=? (car chars) #\newline)
           (loop (cdr chars) '()
                 (cons (newline-token) (cons (space-token) (flush tokens)))))
          ((char=? (car chars) #\space)
           (loop (cdr chars) '()
                 (cons (space-token) (flush tokens))))
          (else (loop (cdr chars) (cons (car chars) current) tokens)))))

;;; ---- Walking the tree --------------------------------------------------------

(define (url-of node base-url)
  "Return the URL the link NODE points at, read against BASE-URL, or #f."
  (let ((href (dom-attribute node 'href #f)))
    (and href (not (string-empty? href)) (resolve-url base-url href))))

(define (control-label node)
  "Return the text a control NODE is drawn with."
  (let ((value (dom-attribute node 'value #f))
        (alt (dom-attribute node 'alt #f))
        (name (dom-attribute node 'name #f)))
    (cond (alt alt)
          ((and value (not (string-empty? value))) value)
          ((and (pair? (element-children node))
             (not (string-empty? (string-trim-both (dom-text node)))))
           (string-trim-both (dom-text node)))
          (name name)
          (else "control"))))

(define (hidden-control? node)
  "Return #t when NODE is a control the page keeps out of sight.

A hidden field is a value the page sends back to the server and not a box
a person fills in, so a browser that drew one would be drawing the part of
the page its author took out."
  (and (eq? (element-tag node) 'input)
    (let ((type (dom-attribute node 'type #f)))
      (and (string? type) (string=? "hidden" (string-downcase type))))))

(define (description-of node)
  "Return the words that describe NODE, or #f when it describes nothing.

An image is described by its `alt' text, and a page that gave none gave
a picture this browser cannot read out loud: drawing a word of its own
in the picture's place would be putting a word in the page.  The
undescribed images are the ones a layout is made of -- the spacers, the
arrows and the logos -- and a page reads better without them.  A
`title' is the description an image gives when it gives no `alt'."
  (define (said? text)
    (and (string? text) (not (string-empty? (string-trim-both text)))))
  (let ((alt (dom-attribute node 'alt #f))
        (title (dom-attribute node 'title #f)))
    (cond ((said? alt) (string-trim-both alt))
          ((said? title) (string-trim-both title))
          (else #f))))

(define (image-gap node)
  "Return the columns of gap an image asks for, or #f when it asks for none.

An image one pixel high is the spacer an old page lays itself out with: it
draws nothing and it takes the width its author gave it, which is how a
table of 2007 indents a comment under the one it answers.  The reader
counts eight pixels to a column -- a cell of the window's face -- so the
forty pixel spacer in front of a reply is five columns of indent.  A deep
thread is capped, because an indent wider than the page is an indent with
nothing left to read beside it."
  (let* ((width (dom-attribute node 'width #f))
         (height (dom-attribute node 'height #f))
         (pixels (and (string? width) (string->number width)))
         (rows (and (string? height) (string->number height))))
    (and pixels rows (> pixels 0) (<= rows 1)
      (let ((columns (min *indent-columns*
                          (quotient (+ pixels (quotient *column-pixels* 2))
                                    *column-pixels*))))
        ;; A pixel is not a column: a spacer narrower than half a cell is
        ;; a spacer a person does not see, and drawing it would be putting
        ;; a gap in a page that has none.
        (and (> columns 0) columns)))))

(define (blank-tokens? tokens)
  "Return #t when TOKENS hold nothing a person would see.

Whether a block is drawn is this question and not `null?': a block that
holds a line break, a gap or the space after a link holds tokens and no
words."
  (every (lambda (token) (memq (car token) '(space gap newline indent)))
         tokens))

(define (gap-tokens tokens)
  "Return the columns of gap TOKENS are, or #f when they hold a word.

A cell of a table that holds nothing but a spacer is the gap between the
cell before it and the cell after it, and a table laid out in columns
draws it as an indent rather than as a column of its own."
  (and (pair? tokens)
    (blank-tokens? tokens)
    (let ((columns (filter-map (lambda (token)
                                 (and (eq? (car token) 'indent)
                                   (cadr token)))
                               tokens)))
      (and (pair? columns) (apply + columns)))))

(define (block-tokens inner)
  "Return INNER on lines of its own, or nothing when it says nothing.

A block that draws no text is a block a page does not show: an empty
`div' holding an icon, a row of a table with no cells, a `span' wrapped
around an image nobody described.  Its line breaks are the page's
source, and drawing them would be drawing the gaps between the page's
elements."
  (if (blank-tokens? inner)
    '()
    (append (list (newline-token)) inner (list (newline-token)))))

(define (trim-line-breaks tokens)
  "Return TOKENS without the line breaks at either end.

A cell of a table draws what it holds on the line of the row that holds
it, so the breaks a block inside the cell asked for would be breaks
before the row began."
  (define (breaks? token) (eq? (car token) 'newline))
  (reverse (drop-while breaks? (reverse (drop-while breaks? tokens)))))

(define (cell-tokens cell context link-count)
  "Return the tokens the words of the table cell CELL draw.

A cell is read as the words it holds and not as the rule that used to
separate it from the cell before: a row of a table is laid out in columns
by `lay-out-table' and the rules are only what a table that cannot be laid
out falls back to.  A heading cell is bold unless it says otherwise, which
is what a browser draws a `th' as."
  (let* ((tag (element-tag cell))
         (face (if (eq? tag 'th) 'bold (alist-ref context 'face 'default)))
         (properties (alist-ref context 'properties '()))
         (inner (make-element 'span '() (element-children cell))))
    (trim-line-breaks
     (render-node inner
                  (alist-set (alist-set context 'face face)
                             'properties properties)
                  link-count))))

(define* (render-node node context #:optional (link-count (list 0)))
  "Return the tokens NODE draws, in reading order.

CONTEXT is an alist of the face in force, the properties in force, the
base URL, the depth of a list and the width the page is drawn at, which
a table needs because its columns are as wide as the page leaves them.
LINK-COUNT is a one-element list holding how many links were drawn,
which is what numbers them."
  (let ((base-url (alist-ref context 'base-url ""))
        (face (alist-ref context 'face 'default))
        (properties (alist-ref context 'properties '()))
        (depth (alist-ref context 'depth 0))
        (ordered? (alist-ref context 'ordered #f))
        (index (alist-ref context 'index 1))
        (width (alist-ref context 'width 80)))
    (cond
      ((text? node) (text-tokens (text-string node) face properties))
      ((not (element? node)) '())
      (else
        (let ((tag (element-tag node))
              (children (element-children node)))
          (define (walk child) (render-node child context link-count))
          (define (walk-with child face properties)
            (render-node child (alist-set (alist-set context 'face face)
                                          'properties properties)
                         link-count))
          (define (walk-children)
            (append-map (lambda (child) (render-node child context link-count))
                        children))
          (define (walk-inline)
            (let ((face (inline-face tag)))
              (append-map (lambda (child)
                            (if (and (element? child)
                                  (block-element? (element-tag child)))
                              (render-node child context link-count)
                              (walk-with child face properties)))
                          children)))
          (cond
            ((eq? tag 'document) (walk-children))
            ((skipped-element? tag) '())
            ((eq? tag 'title) '())
            ((eq? tag 'br) (list (newline-token)))
            ((eq? tag 'hr) (list (newline-token) (rule-token) (newline-token)))
            ((memq tag '(h1 h2 h3 h4 h5 h6))
             (block-tokens (walk-with (make-element 'span '() children)
                                      (heading-face tag) '())))
            ((eq? tag 'pre)
             (block-tokens (pre-tokens (dom-text node) 'verbatim '())))
            ((eq? tag 'blockquote)
             (block-tokens
              (append (list (space-token) (space-token))
                      (map (lambda (child)
                             (render-node
                              child
                              (alist-set context 'face 'italic)
                              link-count))
                           children))))
            ((memq tag '(ul ol))
             (let ((items (filter (lambda (child)
                                    (and (element? child)
                                      (eq? (element-tag child) 'li)))
                                  children)))
               (block-tokens
                (append-map
                 (lambda (item index)
                   (render-node
                    item
                    (alist-set
                     (alist-set (alist-set context 'depth (+ depth 1))
                                'ordered (eq? tag 'ol))
                     'index index)
                    link-count))
                 items (iota (length items) 1)))))
            ((eq? tag 'li)
             (let ((inner (walk-with (make-element 'span '() children)
                                     face properties)))
               (if (blank-tokens? inner)
                 '()
                 (append (list (word-token (marker depth ordered? index)
                                           'list-marker '()))
                         inner
                         (list (newline-token))))))
            ((eq? tag 'table)
             (or (table-tokens node context link-count width)
               ;; A table that is not a table of columns -- a page that
               ;; drew itself with one, a cell that holds another -- is
               ;; read the way it is written, with the rules between the
               ;; cells of its rows.
               (block-tokens (walk-children))))
            ((memq tag '(thead tbody tfoot))
             (block-tokens (walk-children)))
            ((eq? tag 'tr)
             (block-tokens (append-map walk children)))
            ((memq tag '(td th))
             (let ((inner (cell-tokens node context link-count)))
               (cond ((gap-tokens inner) inner)
                     ((blank-tokens? inner) '())
                     ;; A cell that holds a table holds rows, and the rows
                     ;; draw their own columns: a rule for the cell as well
                     ;; would be a rule around the same column twice, which
                     ;; is what a page laid out with a table within a table
                     ;; is made of.
                     ((dom-find node 'table) inner)
                     (else
                       ;; The cell's rule follows the space that separates it
                       ;; from the cell before, and a space that begins a row
                       ;; is the one a line start drops: a row reads
                       ;; `| a | b'.
                       (append (list (space-token)
                                     (word-token "| " 'list-marker '()))
                               inner)))))
            ((eq? tag 'img)
             (let ((description (description-of node))
                   (gap (image-gap node)))
               (cond (description
                       (list (word-token (format #f "[~a]" description)
                                         'image-placeholder '())))
                     (gap (list (indent-token gap)))
                     (else '()))))
            ((memq tag '(input button select textarea option optgroup label))
             (if (hidden-control? node)
               '()
               (list (word-token (format #f "[~a]" (control-label node))
                                 'button '()))))
            ((eq? tag 'a)
             (let* ((url (url-of node base-url))
                    (number (if url (begin (set-car! link-count
                                                     (+ 1 (car link-count)))
                                      (car link-count))
                              #f))
                    (link-face (if url 'link 'default))
                    (properties (if url
                                  (list (cons 'navigisto-url url)
                                        (cons 'navigisto-link number))
                                  properties)))
               (let ((inner (walk-with (make-element 'span '() children)
                                       link-face properties)))
                 ;; A link draws its words and a gap after them: whether
                 ;; the gap is a space is `tidy-tokens''s question, since
                 ;; two links written next to each other need one and a
                 ;; link before a closing bracket does not.
                 (if (and (*link-refs*) url (pair? inner))
                   (append inner
                           (list (word-token (format #f "[~a]" number)
                                             'link '())
                                 (space-token)))
                   (append inner (list (gap-token)))))))
            ((eq? tag 'span) (walk-children))
            ((block-element? tag) (block-tokens (walk-children)))
            (else (walk-inline))))))))

;;; ---- Dropping the whitespace a page does not show ----------------------------

(define (letter-or-digit? ch)
  (or (char-alphabetic? ch) (char-numeric? ch)))

(define (begins-a-word? text)
  "Return #t when TEXT starts with the sort of character a space separates."
  (and (not (string-empty? text)) (letter-or-digit? (string-ref text 0))))

(define (ends-a-word? text)
  "Return #t when TEXT ends with the sort of character a space separates."
  (and (not (string-empty? text))
    (letter-or-digit? (string-ref text (- (string-length text) 1)))))

(define (next-word tokens)
  "Return the first word of TOKENS on this line, or #f when there is none.

The walk stops at a line break, because a word on the next line does not
need the space a gap is asking about."
  (cond ((null? tokens) #f)
        ((eq? (car (car tokens)) 'word) (car tokens))
        ((eq? (car (car tokens)) 'newline) #f)
        (else (next-word (cdr tokens)))))

(define (gap-between before after)
  "Return the space a gap needs, given the words on either side of it.

Two words written without a space between them -- a link and the word
after it -- are drawn apart, because `News' next to `new' is a word
nobody wrote.  A word next to a bracket or a full stop is not: a page
that writes `(the site)' has a link inside the brackets, and a space
before the closing one would be the browser's."
  (if (and before (eq? (car before) 'word) (ends-a-word? (cadr before))
        after (begins-a-word? (cadr after)))
    (list (space-token))
    '()))

(define (tidy-tokens tokens)
  "Return TOKENS without the spaces and blank lines a page does not show.

A space at the start of a line is dropped, two line breaks in a row are
one, and a space before a line break is dropped with it: an HTML source
that separates its blocks with blank lines is a page of gaps, which is not
what the source's indentation meant.  A gap -- the boundary of a link --
becomes a space only where two words would otherwise run together.  An
indent is a gap a page asked for, and a laid-out table is already a
picture of one, so both are kept as they came."
  (let loop ((tokens tokens) (answer '()) (at-line-start #t))
    (cond ((null? tokens) (reverse answer))
          ((eq? (car (car tokens)) 'space)
           (if at-line-start
             (loop (cdr tokens) answer #t)
             (loop (cdr tokens) (cons (space-token) answer) #f)))
          ((eq? (car (car tokens)) 'gap)
           (loop (cdr tokens)
                 (append (reverse (gap-between (and (pair? answer) (car answer))
                                               (next-word (cdr tokens))))
                         answer)
                 at-line-start))
          ((eq? (car (car tokens)) 'indent)
           (loop (cdr tokens) (cons (car tokens) answer) #f))
          ((eq? (car (car tokens)) 'lines)
           (loop (cdr tokens) (cons (car tokens) answer) #t))
          ((eq? (car (car tokens)) 'newline)
           (loop (cdr tokens)
                 (if (and (pair? answer)
                       (eq? (car (car answer)) 'newline))
                   answer
                   (cons (newline-token) answer))
                 #t))
          (else (loop (cdr tokens) (cons (car tokens) answer) #f)))))

(define (finish-line line answer)
  "Return ANSWER with the segments of LINE drawn as one line of text.

LINE holds a line's segments reversed, and ANSWER the finished lines
reversed, which is what makes finishing a line a cons rather than a walk
back to where the line started."
  (if (null? line)
    answer
    (cons (list "\n" 'default '()) (append line answer))))

(define (fill-tokens tokens width)
  "Return TOKENS filled to WIDTH, as segments of text, face and properties.

A word longer than the width is cut rather than pushed past the edge,
because a URL in a paragraph is usually longer than a terminal is wide, and
a page whose links run off the edge is a page whose ends nobody reads.
The space before a wrapped word is dropped with the line, since a space at
the end of a line is a terminal's space rather than a page's."
  (define (push-word line text face properties space)
    (cons (list text face properties)
          (if (= space 1)
            (cons (list " " face properties) line)
            line)))
  (let loop ((tokens tokens) (line '()) (column 0) (pending? #f) (answer '()))
    (define (kind) (and (pair? tokens) (car (car tokens))))
    (cond ((null? tokens) (reverse (append line answer)))
          ((eq? (kind) 'newline)
           (loop (cdr tokens) '() 0 #f (finish-line line answer)))
          ((eq? (kind) 'space)
           (loop (cdr tokens) line column #t answer))
          ((eq? (kind) 'indent)
           ;; A gap a page asked for: the columns it takes are the page's,
           ;; and what is left of the line is what is left to read.
           (let ((spaces (min (cadr (car tokens)) (max 0 (- width column)))))
             (loop (cdr tokens)
                   (if (> spaces 0)
                     (cons (list (make-string spaces #\space) 'default '())
                           line)
                     line)
                   (+ column spaces) #f answer)))
          ((eq? (kind) 'lines)
           ;; A table that was laid out where it was read: its lines are
           ;; already filled, so they are drawn as they are.
           (let ((finished (append-map
                            (lambda (laid)
                              (append laid (list (list "\n" 'default '()))))
                            (cadr (car tokens)))))
             (loop (cdr tokens) '() 0 #f
                   (append (reverse finished) (finish-line line answer)))))
          ((eq? (kind) 'rule)
           (loop (cdr tokens) '() 0 #f
                 (finish-line (list (list (make-string (max 1 width) #\─)
                                          'list-marker '()))
                              answer)))
          (else
            (let* ((token (car tokens))
                   (text (cadr token))
                   (face (caddr token))
                   (properties (cadddr token))
                   (space (if (and pending? (not (null? line))) 1 0))
                   (needed (+ column space (string-length text))))
              (cond ((<= needed width)
                     (loop (cdr tokens) (push-word line text face properties space)
                           needed #f answer))
                    ((and (> (string-length text) width) (null? line))
                     ;; A word that cannot fit a line of its own is cut,
                     ;; and the rest of it starts the next line.
                     (let ((head (substring text 0 width))
                           (tail (substring text width (string-length text))))
                       (loop (cons (list 'word tail face properties) (cdr tokens))
                             '() 0 #f
                             (finish-line (push-word line head face properties 0)
                                          answer))))
                    (else
                      (loop tokens '() 0 #f (finish-line line answer)))))))))

(define (segments->runs segments)
  "Return the runs SEGMENTS are drawn with, adjacent ones merged."
  (let loop ((segments segments) (offset 0) (runs '()))
    (if (null? segments)
      (reverse runs)
      (let* ((segment (car segments))
             (text (car segment))
             (face (cadr segment))
             (properties (caddr segment))
             (length (string-length text))
             (last-run (and (pair? runs) (car runs))))
        (if (and last-run
              (= (run-end last-run) offset)
              (eq? (run-face last-run) face)
              (equal? (run-properties last-run) properties))
          (loop (cdr segments) (+ offset length)
                (cons (make-run (run-start last-run) (+ offset length)
                                #:face face #:properties properties)
                      (cdr runs)))
          (loop (cdr segments) (+ offset length)
                (cons (make-run offset (+ offset length)
                                #:face face #:properties properties)
                      runs)))))))

;;; ---- Laying a table out in columns ------------------------------------------
;;;
;;; A table is the one element whose drawing needs the width of the page.  A
;;; browser lays one out in columns: a column is as wide as the widest cell in
;;; it, a cell taller than a line pushes the cells beside it down, a cell that
;;; says `align="right"' puts its words at the right of its column, and the
;;; last column takes what is left of the line.  That is what is written here.
;;;
;;; What comes out is a `lines' token, which is a picture of the table rather
;;; than a description of it: the cells are filled here, at the width of their
;;; columns, and the faces and URLs they were drawn with travel with them, so
;;; a link in a cell is still a link the window can follow.
;;;
;;; A table that is not a table of columns answers #f, and the page is read
;;; the way it is written: that is a table holding a table, which is how a
;;; page of 2007 -- Hacker News among them -- draws itself rather than its
;;; data.

(define (table-rows node)
  "Return the rows of table NODE in order, or #f when it is not rows.

A table is read as rows when everything inside it is one: a `tr' of the
table or of one of its row groups.  Anything else -- a caption, a page
written inside a table -- is a table the reader cannot lay out, and it
says so by answering #f."
  (let loop ((children (element-children node)) (rows '()))
    (cond ((null? children) (and (pair? rows) (reverse rows)))
          ((text? (car children))
           (if (string-empty? (string-trim-both (text-string (car children))))
             (loop (cdr children) rows)
             #f))
          ((not (element? (car children))) (loop (cdr children) rows))
          (else
            (case (element-tag (car children))
              ((tr) (loop (cdr children) (cons (car children) rows)))
              ((thead tbody tfoot)
               (let ((inner (table-rows (car children))))
                 (and inner (loop (cdr children) (append (reverse inner) rows)))))
              (else #f))))))

(define (row-cells row)
  "Return the cells of ROW in order, or #f when it holds anything else."
  (let loop ((children (element-children row)) (cells '()))
    (cond ((null? children) (reverse cells))
          ((text? (car children))
           (if (string-empty? (string-trim-both (text-string (car children))))
             (loop (cdr children) cells)
             #f))
          ((not (element? (car children))) (loop (cdr children) cells))
          ((memq (element-tag (car children)) '(td th))
           (loop (cdr children) (cons (car children) cells)))
          (else #f))))

(define (cell-align cell)
  "Return how the words of CELL are put in its column.

A cell says where its words go, and a heading cell that says nothing puts
them in the middle, which is what a browser does with a `th'."
  (let ((align (dom-attribute cell 'align #f)))
    (cond ((not (string? align))
           (if (eq? (element-tag cell) 'th) 'center 'left))
          ((string=? "right" (string-downcase align)) 'right)
          ((string=? "center" (string-downcase align)) 'center)
          (else 'left))))

(define (tokens-columns tokens)
  "Return the columns TOKENS take when they are drawn on one line.

The line breaks of a cell are counted as the spaces of one long line,
because this answers how much a column would like to be, and a column is
as wide as the longest thing in it."
  (let loop ((tokens tokens) (column 0) (space? #f))
    (cond ((null? tokens) column)
          ((eq? (car (car tokens)) 'word)
           (loop (cdr tokens)
                 (+ column (if space? 1 0) (string-length (cadr (car tokens))))
                 #f))
          ((eq? (car (car tokens)) 'indent)
           (loop (cdr tokens) (+ column (cadr (car tokens))) #f))
          ((memq (car (car tokens)) '(space gap newline))
           (loop (cdr tokens) column #t))
          (else (loop (cdr tokens) column space?)))))

(define (tokens-minimum tokens)
  "Return the narrowest TOKENS can be drawn, which is its longest word."
  (apply max 0
         (map (lambda (token)
                (case (car token)
                  ((word) (string-length (cadr token)))
                  ((indent) (cadr token))
                  (else 0)))
              tokens)))

(define (column-share preferred minimum budget)
  "Return each column's width within BUDGET, or #f when they do not fit.

Every column is as wide as its longest word first, because a column
narrower than that is a column of cut words; what is left of the budget
then goes to the columns that asked for more, in reading order, and the
last column takes the rest of the line."
  (let ((needed (apply + 0 minimum)))
    (and (<= needed budget)
      (let loop ((index 0) (left (- budget needed)) (widths minimum))
        (if (or (>= index (length widths)) (<= left 0))
          widths
          (let* ((wide (list-ref widths index))
                 (want (max 0 (- (list-ref preferred index) wide)))
                 (given (min want left)))
            (loop (+ index 1) (- left given)
                  (append (take widths index)
                          (list (+ wide given))
                          (drop widths (+ index 1))))))))))

(define (lines-of-segments segments)
  "Return the lines SEGMENTS draw, split at the line breaks between them."
  (let loop ((segments segments) (line '()) (lines '()))
    (cond ((null? segments)
           (reverse (if (null? line) lines (cons (reverse line) lines))))
          ((string=? "\n" (car (car segments)))
           (loop (cdr segments) '() (cons (reverse line) lines)))
          (else (loop (cdr segments) (cons (car segments) line) lines)))))

(define (cell-lines tokens width)
  "Return TOKENS laid out as lines of segments, no line wider than WIDTH."
  (if (<= width 0)
    '()
    (reverse (drop-while null?
                         (reverse (lines-of-segments
                                   (fill-tokens (tidy-tokens tokens) width)))))))

(define (spaces-only? text)
  "Return #t when TEXT is nothing but spaces."
  (string-every (lambda (ch) (char=? ch #\space)) text))

(define (pad-line line width align)
  "Return LINE padded to WIDTH columns, its words put where ALIGN says."
  (let* ((used (apply + 0 (map (lambda (segment) (string-length (car segment)))
                               line)))
         (room (max 0 (- width used)))
         (left (case align
                 ((right) room)
                 ((center) (quotient room 2))
                 (else 0)))
         (right (- room left))
         (spaces (lambda (count)
                   (if (> count 0)
                     (list (list (make-string count #\space) 'default '()))
                     '()))))
    (append (spaces left) line (spaces right))))

(define (placed-column cell)
  (car (car cell)))

(define (placed-span cell)
  (cadr (car cell)))

(define (placed-align cell)
  (caddr (car cell)))

(define (placed-tokens cell)
  (cdr cell))

(define (cell-span cell)
  "Return how many columns the cell CELL says it takes up.

A page says a cell is two columns wide with `colspan', which is how a
table of 2007 puts the words under a title in the column of the title
rather than in the column beside it."
  (let ((span (dom-attribute cell 'colspan #f)))
    (if (and (string? span) (string->number span)
          (> (string->number span) 0))
      (string->number span)
      1)))

(define (place-cells cells context link-count)
  "Return the cells of a row at the columns they start in, in order.

A placed cell is `((COLUMN SPAN ALIGN) . TOKENS)', where COLUMN is the
column the cell starts in and SPAN is how many columns it covers."
  (let loop ((cells cells) (column 0) (placed '()))
    (if (null? cells)
      (reverse placed)
      (let ((cell (car cells)))
        (loop (cdr cells)
              (+ column (cell-span cell))
              (cons (cons (list column (cell-span cell) (cell-align cell))
                          (cell-tokens cell context link-count))
                    placed))))))

(define (strip-gaps cells)
  "Return the columns of gap a row's first cells ask for, and its other cells.

A cell that holds only a spacer is the gap in front of the row and not a
column of it: a page that indents its comments with a table indents every
row by a different amount, and a column of gaps would indent them all by
the same one."
  (let loop ((cells cells) (columns 0))
    (if (and (pair? cells) (gap-tokens (placed-tokens (car cells))))
      (loop (cdr cells) (+ columns (gap-tokens (placed-tokens (car cells)))))
      (cons columns cells))))

(define (covers? cell column)
  "Return #t when the placed CELL covers COLUMN."
  (and (<= (placed-column cell) column)
    (< column (+ (placed-column cell) (placed-span cell)))))

(define (row-columns row)
  "Return how many columns of the table ROW asks for."
  (apply max 0
         (map (lambda (cell) (+ (placed-column cell) (placed-span cell)))
              (cdr row))))

(define (kept-columns rows)
  "Return the indexes of the columns that hold a word in some row.

A column of the table that is empty in every row is a column a page keeps
for a picture or an icon, and the reader does not draw it: what is left is
the table a person reads."
  (let* ((count (apply max 0 (map row-columns rows))))
    (let loop ((column 0) (kept '()))
      (if (>= column count)
        (reverse kept)
        (let ((empty? (every (lambda (row)
                               (let ((cell (find (lambda (one)
                                                   (covers? one column))
                                                 (cdr row))))
                                 (or (not cell)
                                   (blank-tokens? (placed-tokens cell)))))
                             rows)))
          (loop (+ column 1) (if empty? kept (cons column kept))))))))

(define (kept-cell cell kept)
  "Return CELL at the kept column it starts in, or #f when it covers none.

A cell that spans columns shares them with the cells beside it, so it is
counted once, at the first column it covers that is drawn: its width is
what those columns add up to."
  (let* ((start (placed-column cell))
         (end (+ start (placed-span cell)))
         (first (length (take-while (lambda (column) (< column start)) kept)))
         (inside (filter (lambda (column) (and (>= column start)
                                            (< column end)))
                         kept)))
    (and (pair? inside)
      (cons (list first (length inside) (placed-align cell))
            (placed-tokens cell)))))

(define (kept-rows rows kept)
  "Return ROWS with their cells at the kept columns."
  (map (lambda (row)
         (cons (car row)
               (filter-map (lambda (cell) (kept-cell cell kept)) (cdr row))))
       rows))

(define (cells-at rows index)
  "Return the cells of ROWS that start at the kept column INDEX."
  (filter-map (lambda (row)
                (find (lambda (cell) (= (placed-column cell) index))
                      (cdr row)))
              rows))

(define (row-widths rows width)
  "Return the width of every kept column but the last, or #f when there is no room.

The room the columns can have is the width of the page, less the widest
indent, less a space between each pair of columns, less the longest word
of the last column, which has to fit somewhere."
  (let* ((count (apply max 0
                       (map (lambda (row) (length (cdr row))) rows)))
         (gutter (max 0 (- count 1)))
         (indent (apply max 0 (map car rows)))
         (indexes (iota (- count 1)))
         (preferred (map (lambda (index)
                           (apply max 0
                                  (map (lambda (cell)
                                         (tokens-columns (placed-tokens cell)))
                                       (cells-at rows index))))
                         indexes))
         (minimum (map (lambda (index)
                         (apply max 0
                                (map (lambda (cell)
                                       (tokens-minimum (placed-tokens cell)))
                                     (cells-at rows index))))
                       indexes))
         (last-minimum (apply max 0
                              (map (lambda (row)
                                     (let ((cell (find
                                                  (lambda (one)
                                                    (= (placed-column one)
                                                       (- count 1)))
                                                  (cdr row))))
                                       (or (and cell
                                             (tokens-minimum
                                              (placed-tokens cell)))
                                         0)))
                                   rows))))
    (column-share preferred minimum
                  (- width indent gutter last-minimum))))

(define (compose-row indent cells widths)
  "Return the lines of one row, each cell padded to its width and aligned.

The indent is drawn on every line of the row and not only the first: a
cell that wraps is still the cell it is, and a comment's reply is indented
under the words it answers and not only under the first of them."
  (let* ((laid (map (lambda (cell)
                      (let* ((span (placed-span cell))
                             (columns (apply + 0
                                             (take (drop widths
                                                         (placed-column cell))
                                                   span)))
                             (width (+ columns (max 0 (- span 1)))))
                        (list cell width (cell-lines (placed-tokens cell) width))))
                    cells))
         (height (apply max 1 (map (lambda (one) (length (caddr one))) laid))))
    (map (lambda (index)
           ;; A line ends where its words end: the padding of the last cell
           ;; is the rest of the line, and the rest of the line is not drawn.
           (reverse
            (drop-while
             (lambda (segment) (spaces-only? (car segment)))
             (reverse
              (append
               (if (> indent 0)
                 (list (list (make-string indent #\space) 'default '()))
                 '())
               (append-map (lambda (one)
                             (let ((cell (car one))
                                   (width (cadr one))
                                   (lines (caddr one)))
                               (append (pad-line (if (< index (length lines))
                                                   (list-ref lines index)
                                                   '())
                                                 width (placed-align cell))
                                       (list (list " " 'default '())))))
                           laid))))))
         (iota height))))

(define (compose-table rows widths width)
  "Return the lines of a table whose cells are ROWS, laid out in columns.

The last column is as wide as what is in it and no wider, unless what is
in it is wider than the page: a title is filled to the page and a column of
short cells is not padded out to it, because a heading put in the middle of
a column that took the rest of the line would be drawn in the middle of the
page.

A row with no words in it -- the spacer a page keeps between two stories --
is no line at all, which is what a browser draws for it too."
  (let loop ((rows rows) (lines '()))
    (cond ((null? rows) (reverse lines))
          ((every (lambda (cell) (blank-tokens? (placed-tokens cell)))
                  (cdr (car rows)))
           (loop (cdr rows) lines))
          (else
            (let* ((indent (car (car rows)))
                   (cells (cdr (car rows)))
                   (count (+ (length widths) 1))
                   (gutter (max 0 (- count 1)))
                   (last-cell (find (lambda (cell)
                                      (= (placed-column cell) (- count 1)))
                                    cells))
                   (last-tokens (and last-cell (placed-tokens last-cell)))
                   (available (- width indent (apply + 0 widths) gutter))
                   (last-width (if last-tokens
                                 (min available
                                      (max (tokens-minimum last-tokens)
                                           (tokens-columns last-tokens)))
                                 available)))
              (and (or (not last-tokens)
                     (>= last-width (tokens-minimum last-tokens)))
                (loop (cdr rows)
                      (append (reverse (compose-row indent cells
                                                    (append widths
                                                            (list last-width))))
                              lines))))))))

(define* (table-tokens node context link-count width)
  "Return table NODE laid out in columns as tokens, or #f when it is not one.

A cell that holds a table makes the table around it a page drawn with a
table rather than a table of data, and answers #f so that the page inside
it is the thing that is laid out, at the width the page has and not at the
width of a column."
  (let* ((rows (table-rows node))
         (cells (and rows (map row-cells rows))))
    (and cells
      (not (any (lambda (row) (not row)) cells))
      (not (any (lambda (row) (any (lambda (cell) (dom-find cell 'table)) row))
                cells))
      (let* ((placed (map (lambda (row)
                            (place-cells row context link-count))
                          cells))
             (rows-gapped (map strip-gaps placed))
             (kept (kept-columns rows-gapped)))
        (and (pair? kept)
          (let* ((rows-cells (kept-rows rows-gapped kept))
                 (widths (row-widths rows-cells width)))
            (and widths
              (let ((lines (compose-table rows-cells widths width)))
                (and (pair? lines) (list (lines-token lines)))))))))))

(define* (render-dom dom #:key (width 80) (base-url ""))
  "Return the text DOM is read as, and the runs it is drawn with.

The text always ends with a newline, because a window that shows the last
line of a page with no newline after it cannot scroll past it, and the
last line of a page is the one a person is most likely to be reading."
  (let* ((drawn (render-node dom (list (cons 'base-url base-url)
                                       (cons 'width (max 1 width)))))
         (tokens (tidy-tokens drawn))
         (segments (fill-tokens tokens (max 1 width)))
         (text (apply string-append (map car segments))))
    (let ((final (if (string-suffix? "\n" text)
                   text
                   (string-append text "\n"))))
      (values final (segments->runs segments)))))

(define (render-links dom)
  "Return the URLs the page's links point at, in reading order, once each."
  (delete-duplicates
   (filter-map (lambda (element)
                 (let ((href (dom-attribute element 'href #f)))
                   (and href (not (string-empty? href)) href)))
               (dom-find-all dom 'a))
   string=?))

(define* (render-html html #:key (width 80) (base-url ""))
  "Return the text and runs HTML is read as, and the title of its page."
  (let ((dom (html->dom html)))
    (call-with-values (lambda () (render-dom dom #:width width
                                             #:base-url base-url))
      (lambda (text runs) (values text runs (dom-title dom))))))

(define* (render-into-buffer! buffer html #:key (width 80) (base-url ""))
  "Draw HTML into BUFFER, and return the title of the page it drew.

The buffer is erased first, which is what makes a reload the page rather
than the page after the one before it."
  (let ((result (call-with-values
                  (lambda () (render-html html #:width width
                                          #:base-url base-url))
                  (lambda (text runs title) (list text runs title)))))
    (buffer-erase buffer)
    (buffer-insert-runs buffer (car result) (cadr result))
    (caddr result)))

(define* (render-text html #:key (width 80) (base-url ""))
  "Return only the text HTML is read as, which is what `--render' prints."
  (call-with-values (lambda () (render-html html #:width width
                                            #:base-url base-url))
    (lambda (text runs title) text)))
