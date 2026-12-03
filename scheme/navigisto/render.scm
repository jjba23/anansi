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

;;; A token is `(word TEXT FACE PROPERTIES)', `(space)', `(newline)' or
;;; `(rule)'.

(define (word-token text face properties) (list 'word text face properties))
(define (space-token) (list 'space))
(define (newline-token) (list 'newline))
(define (rule-token) (list 'rule))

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

(define* (render-node node context #:optional (link-count (list 0)))
  "Return the tokens NODE draws, in reading order.

CONTEXT is an alist of the face in force, the properties in force, the
base URL and the depth of a list.  LINK-COUNT is a one-element list
holding how many links were drawn, which is what numbers them."
  (let ((base-url (alist-ref context 'base-url ""))
        (face (alist-ref context 'face 'default))
        (properties (alist-ref context 'properties '()))
        (depth (alist-ref context 'depth 0))
        (ordered? (alist-ref context 'ordered #f))
        (index (alist-ref context 'index 1)))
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
             (append (list (newline-token))
                     (walk-with (make-element 'span '() children)
                                (heading-face tag) '())
                     (list (newline-token))))
            ((eq? tag 'pre)
             (append (list (newline-token))
                     (pre-tokens (dom-text node) 'verbatim '())
                     (list (newline-token))))
            ((eq? tag 'blockquote)
             (append (list (newline-token) (space-token) (space-token))
                     (map (lambda (child)
                            (render-node
                             child
                             (alist-set context 'face 'italic)
                             link-count))
                          children)
                     (list (newline-token))))
            ((memq tag '(ul ol))
             (let ((items (filter (lambda (child)
                                    (and (element? child)
                                      (eq? (element-tag child) 'li)))
                                  children)))
               (append (list (newline-token))
                       (append-map
                        (lambda (item index)
                          (render-node
                           item
                           (alist-set
                            (alist-set (alist-set context 'depth (+ depth 1))
                                       'ordered (eq? tag 'ol))
                            'index index)
                           link-count))
                        items (iota (length items) 1))
                       (list (newline-token)))))
            ((eq? tag 'li)
             (append (list (word-token (marker depth ordered? index)
                                       'list-marker '()))
                     (walk-with (make-element 'span '() children) face properties)
                     (list (newline-token))))
            ((memq tag '(table thead tbody tfoot))
             (append (list (newline-token)) (walk-children)
                     (list (newline-token))))
            ((eq? tag 'tr)
             (append (list (newline-token))
                     (append-map walk children)))
            ((memq tag '(td th))
             (append (list (word-token "| " 'list-marker '()))
                     (walk-with (make-element 'span '() children)
                                (if (eq? tag 'th) 'bold face) properties)))
            ((eq? tag 'img)
             (list (word-token (format #f "[~a]" (control-label node))
                               'image-placeholder '())))
            ((memq tag '(input button select textarea option optgroup label))
             (list (word-token (format #f "[~a]" (control-label node))
                               'button '())))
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
                 (if (and (*link-refs*) url (pair? inner))
                   (append inner
                           (list (word-token (format #f "[~a]" number)
                                             'link '())
                                 (space-token)))
                   (append inner (list (space-token)))))))
            ((eq? tag 'span) (walk-children))
            ((block-element? tag)
             (append (list (newline-token)) (walk-children)
                     (list (newline-token))))
            (else (walk-inline))))))))

;;; ---- Dropping the whitespace a page does not show ----------------------------

(define (tidy-tokens tokens)
  "Return TOKENS without the spaces and blank lines a page does not show.

A space at the start of a line is dropped, two line breaks in a row are
one, and a space before a line break is dropped with it: an HTML source
that separates its blocks with blank lines is a page of gaps, which is not
what the source's indentation meant."
  (let loop ((tokens tokens) (answer '()) (at-line-start #t))
    (cond ((null? tokens) (reverse answer))
          ((eq? (car (car tokens)) 'space)
           (if at-line-start
             (loop (cdr tokens) answer #t)
             (loop (cdr tokens) (cons (space-token) answer) #f)))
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

(define* (render-dom dom #:key (width 80) (base-url ""))
  "Return the text DOM is read as, and the runs it is drawn with.

The text always ends with a newline, because a window that shows the last
line of a page with no newline after it cannot scroll past it, and the
last line of a page is the one a person is most likely to be reading."
  (let* ((drawn (render-node dom (list (cons 'base-url base-url))))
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
