;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The document an engine hands back is HTML, and this reads it into a
;;; tree of elements and text.  It is tolerant rather than strict: a page
;;; on the web is not a document somebody validated, and a browser that
;;; refused a page with an unclosed paragraph would refuse much of the web.
;;; So a close tag closes everything it was opened inside, an unclosed tag
;;; is closed where its parent closes, and a close tag with nothing left
;;; to close is dropped.
;;;
;;; The raw-text elements -- script, style, noscript and template -- are
;;; read as text and left out of what is drawn, because a page's script is
;;; not a page's words.  The title is read too, and is what names the
;;; buffer the page is drawn into.

;;; Code:

(define-module (navigisto dom)
  #:use-module (ice-9 format)
  #:use-module (ice-9 regex)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:export (make-element
            element?
            element-tag
            element-attributes
            element-children
            make-text
            text?
            text-string
            html->dom
            dom-text
            dom-find-all
            dom-find
            dom-title
            dom-attribute
            dom-empty?
            dom->string
            block-element?
            skipped-element?))

(define-record-type <element>
  (make-element tag attributes children)
  element?
  (tag element-tag)
  (attributes element-attributes)
  (children element-children))

(define-record-type <text>
  (make-text string)
  text?
  (string text-string))

(define *void-elements*
  '(area base br col embed hr img input link meta param source track wbr))

(define *raw-text-elements* '(script style noscript template))

(define *skipped-elements*
  '(script style noscript template svg canvas iframe object head))

(define (block-element? tag)
  "Return #t when TAG is drawn on a line of its own."
  (memq tag '(html body div p h1 h2 h3 h4 h5 h6 ul ol dl li dt dd table thead
                   tbody tfoot tr td th pre blockquote hr br section article
                   header footer nav aside main figure figcaption form
                   fieldset address details summary center caption legend
                   optgroup option select textarea noscript)))

(define (skipped-element? tag)
  "Return #t when TAG's text is not part of what the page says."
  (memq tag *skipped-elements*))

;;; ---- Character references ----------------------------------------------------

(define *named-references*
  '(("&lt;" . "<")
    ("&gt;" . ">")
    ("&quot;" . "\"")
    ("&apos;" . "'")
    ("&#39;" . "'")
    ("&nbsp;" . " ")
    ("&amp;" . "&")))

(define (decode-entities text)
  "Return TEXT with its character references written out.

A named reference other than the seven that matter is left as it was,
since drawing `&copy;' as `&copy;' is a page a person can still read,
and guessing at every name HTML has is a table this browser would carry
for no page it reads out loud."
  (let ((decoded (fold (lambda (pair text)
                         (string-replace-all text (car pair) (cdr pair)))
                       text
                       *named-references*)))
    ;; The loop binds the text it has left rather than rebinding the name
    ;; of the text it started with: a reader can tell which string each
    ;; branch returns, and sift can see that nothing shadows a sibling.
    (let loop ((remaining decoded) (start 0))
      (let ((match (string-match "&#(x?)([0-9a-fA-F]+);" remaining start)))
        ;; `if' with else, not `unless' with a discarded first branch:
        ;; the text left when there is no match is the answer.
        (if match
          (let* ((hex (not (string=? "" (match:substring match 1))))
                 (digits (match:substring match 2))
                 (code (string->number digits (if hex 16 10)))
                 (char (and code (< 0 code 1114112)
                         (integer->char code))))
            (if char
              (loop (string-append
                     (substring remaining 0 (match:start match))
                     (string char)
                     (substring remaining (match:end match)))
                    (match:start match))
              (loop remaining (match:end match))))
          remaining)))))

;;; ---- Reading the markup -----------------------------------------------------

(define (space-character? ch)
  (memv ch (list #\space #\tab #\newline #\return (integer->char 12))))

(define (skip-space text index)
  "Return the index of the first character of TEXT after INDEX that is not space."
  (let loop ((index index))
    (if (and (< index (string-length text))
          (space-character? (string-ref text index)))
      (loop (+ index 1))
      index)))

(define (name-character? ch)
  (or (char-alphabetic? ch) (char-numeric? ch)
    (memv ch '(#\- #\_ #\: #\.))))

(define (read-name text index)
  "Return the tag or attribute name at INDEX, and the index after it."
  (let loop ((at index))
    (if (and (< at (string-length text)) (name-character? (string-ref text at)))
      (loop (+ at 1))
      (values (string-downcase (substring text index at)) at))))

(define (read-attribute-value text index)
  "Return the quoted or unquoted value at INDEX, and the index after it."
  (let ((ch (and (< index (string-length text)) (string-ref text index))))
    (if (memv ch '(#\" #\'))
      (let ((end (string-index (substring text (+ index 1)) ch)))
        (if end
          (values (substring text (+ index 1) (+ index 1 end))
                  (+ index end 2))
          (values (substring text (+ index 1) (string-length text))
                  (string-length text))))
      (let loop ((at index))
        (if (and (< at (string-length text))
              (not (space-character? (string-ref text at)))
              (not (memv (string-ref text at) '(#\> #\/))))
          (loop (+ at 1))
          (values (substring text index at) at))))))

(define (read-attribute text index attributes)
  "Read the attribute at INDEX, and return its end and ATTRIBUTES with it.

A boolean attribute -- `disabled' written with no value -- is bound to the
empty string, which is what a browser reads it as: being there is what it
means, and `(dom-attribute element 'disabled #f)' answers `\"\"'."
  (call-with-values (lambda () (read-name text index))
    (lambda (name next)
      (let ((after-name (skip-space text next)))
        (if (and (< after-name (string-length text))
              (char=? (string-ref text after-name) #\=))
          (call-with-values
            (lambda ()
              (read-attribute-value text (skip-space text (+ after-name 1))))
            (lambda (value after)
              (values after (cons (cons (string->symbol name)
                                        (decode-entities value))
                                  attributes))))
          (values next (cons (cons (string->symbol name) "") attributes)))))))

(define (read-attributes text index)
  "Read the attributes from INDEX to the end of the tag, and the index after."
  (let loop ((at index) (attributes '()))
    (let ((skipped (skip-space text at)))
      (cond ((>= skipped (string-length text))
             (values (reverse attributes) skipped))
            ((memv (string-ref text skipped) '(#\> #\/))
             (values (reverse attributes) skipped))
            ((not (char-alphabetic? (string-ref text skipped)))
             ;; Something that is not a name -- a stray quote, a number --
             ;; is skipped rather than read as an attribute, so one broken
             ;; character does not lose the rest of the tag.
             (loop (+ skipped 1) attributes))
            (else
              (call-with-values
                (lambda () (read-attribute text skipped attributes))
                loop))))))

(define (after-gt text index)
  "Return the index of TEXT after the next `>', or its length when there is none."
  (let ((gt (string-index (substring text index) #\>)))
    (if gt (+ index gt 1) (string-length text))))

(define (read-raw-text html name index)
  "Return `(raw TAG TEXT)' read from INDEX, and the index after its close.

The text is not decoded and not read as markup: it is a script or a style,
and the only thing that ends it is its own close tag."
  (let ((close (string-contains (string-downcase html)
                                (string-append "</" name)
                                index)))
    (if close
      (values (list 'raw (string->symbol name) (substring html index close))
              (after-gt html close))
      (values (list 'raw (string->symbol name)
                    (substring html index (string-length html)))
              (string-length html)))))

(define (read-tag html index)
  "Read the markup that starts at the `<' of INDEX, and return its end.

The answer is `(open TAG ATTRIBUTES)', `(close TAG)', `(raw TAG TEXT)` for
a raw-text element, `(text TEXT)` for a `<' that is not markup, and
`(comment)' for a comment, with the index after what was read."
  (let ((at (+ index 1)))
    (cond ((>= at (string-length html))
           (values (list 'text "<") (string-length html)))
          ((memv (string-ref html at) '(#\! #\?))
           (values (list 'comment) (after-gt html at)))
          ((char=? (string-ref html at) #\/)
           (call-with-values (lambda () (read-name html (+ at 1)))
             (lambda (name next)
               (values (list 'close (string->symbol name))
                       (after-gt html next)))))
          ((not (char-alphabetic? (string-ref html at)))
           (values (list 'text "<") at))
          (else
            (call-with-values (lambda () (read-name html at))
              (lambda (name next)
                (call-with-values (lambda () (read-attributes html next))
                  (lambda (attributes after)
                    (let ((tag (string->symbol name))
                          (self-closing? (and (< after (string-length html))
                                           (char=? (string-ref html after) #\/))))
                      (cond ((or self-closing? (memq tag *void-elements*))
                             (values (list 'open tag attributes)
                                     (after-gt html after)))
                            ((memq tag *raw-text-elements*)
                             (read-raw-text html name (after-gt html after)))
                            (else
                              (values (list 'open tag attributes)
                                      (after-gt html after)))))))))))))

;;; ---- Building the tree -------------------------------------------------------
;;;
;;; The stack holds frames `(TAG ATTRIBUTES CHILDREN-REVERSED)': the
;;; children are kept reversed because that is what a push is, and reversed
;;; once when the frame is closed.  The bottom frame is the document, which
;;; is never closed into anything, and is what the tree is rooted at.

(define (frame->element frame)
  (make-element (car frame) (cadr frame) (reverse (caddr frame))))

(define (push-text stack text)
  "Return STACK with TEXT added to the frame that is open."
  (if (null? stack)
    stack
    (let ((frame (car stack)))
      (cons (list (car frame) (cadr frame) (cons text (caddr frame)))
            (cdr stack)))))

;; The block elements that end a paragraph.  HTML says an open `p' is
;; closed by the next one of these, which is why `<p>one<p>two' is two
;; paragraphs and not a paragraph holding another.
(define *closes-paragraph*
  '(address article aside blockquote div dl fieldset figcaption figure
            footer form h1 h2 h3 h4 h5 h6 header hgroup hr main menu nav ol p
            pre section table ul))

(define (close-open-paragraph stack tag)
  "Return STACK with an open paragraph closed before TAG opens."
  (if (and (memq tag *closes-paragraph*)
        (pair? stack)
        (eq? (car (car stack)) 'p))
    (close-top stack)
    stack))

;; The start tags that end an element they cannot be inside, which is the
;; table half of the same rule: HTML closes an open row with the next row, and
;; a cell with the next cell.  A page leans on it -- Hacker News writes
;; `<tr style="height:6px"/>', and the slash in it is a slash HTML ignores --
;; so a reader that opened a row inside a row would read the table of the page
;; as one cell holding everything.
(define *closes-before*
  '((tr . (tr td th))
    (td . (td th))
    (th . (td th))
    (li . (li))
    (dt . (dt dd))
    (dd . (dt dd))
    (option . (option))
    (optgroup . (optgroup option))))

(define (close-before stack tag)
  "Return STACK with the elements the start tag TAG cannot be inside closed."
  (let ((closes (assq-ref *closes-before* tag)))
    (if (and (pair? closes) (pair? stack)
          (memq (car (car stack)) closes))
      (close-before (close-top stack) tag)
      stack)))

(define (push-void stack tag attributes)
  "Return STACK with the void element TAG added to the frame that is open.

A void element is whole the moment its tag is read -- there is nothing
inside a `br' -- so it is added to the frame above it rather than opened.
Opening it would make everything that follows a `br' a child of the
`br', and a browser that drew the children of a line break would lose
the rest of a paragraph at its first newline."
  (if (null? stack)
    stack
    (let ((frame (car stack)))
      (cons (list (car frame) (cadr frame)
                  (cons (make-element tag attributes '()) (caddr frame)))
            (cdr stack)))))

(define (push-open stack tag attributes)
  "Return STACK with the element TAG opened, or added when TAG is void."
  (if (memq tag *void-elements*)
    (push-void stack tag attributes)
    (cons (list tag attributes '())
          (close-open-paragraph (close-before stack tag) tag))))

(define (close-top stack)
  "Return STACK with the frame that is open closed into the one below it."
  (if (< (length stack) 2)
    stack
    (let ((frame (car stack))
          (parent (cadr stack)))
      (cons (list (car parent) (cadr parent)
                  (cons (frame->element frame) (caddr parent)))
            (cddr stack)))))

(define (close-tag stack tag)
  "Return STACK with TAG closed, and everything opened inside it closed too."
  (cond ((null? stack) stack)
        ((eq? (car (car stack)) tag)
         (if (< (length stack) 2)
           stack ;; the document is not closed by a close tag
           (close-top stack)))
        ((< (length stack) 2) stack) ;; a stray close tag closes nothing
        (else (close-tag (close-top stack) tag))))

(define (close-all stack)
  "Return STACK with every frame closed into the document."
  (if (null? stack)
    (list (list 'document '() '()))
    (if (< (length stack) 2)
      stack
      (close-all (close-top stack)))))

(define (html->dom html)
  "Return the tree HTML reads as, rooted at a `document' element.

A document with no markup at all is a document of one text child, which is
what a plain text file read through a browser is."
  (let loop ((index 0) (position 0) (stack (list (list 'document '() '()))))
    (cond ((>= index (string-length html))
           (let* ((text (substring html position (string-length html)))
                  (stack (if (string-empty? text)
                           stack
                           (push-text stack
                                      (make-text (decode-entities text))))))
             (frame->element (car (close-all stack)))))
          ((char=? (string-ref html index) #\<)
           (call-with-values (lambda () (read-tag html index))
             (lambda (token after)
               (let* ((gap (substring html position index))
                      (stack (if (string-empty? gap)
                               stack
                               (push-text stack (make-text
                                                 (decode-entities gap))))))
                 (let* ((after (max after (+ index 1))))
                   (case (car token)
                     ((comment) (loop after after stack))
                     ((text) (loop after after
                                   (push-text stack (make-text (cadr token)))))
                     ((close) (loop after after
                                    (close-tag stack (cadr token))))
                     ((raw)
                      (loop after after
                            (close-tag (push-text (push-open stack (cadr token)
                                                             '())
                                                  (make-text (caddr token)))
                                       (cadr token))))
                     (else
                       (loop after after
                             (push-open stack (cadr token) (caddr token))))))))))
          (else
            (let ((next (or (string-index (substring html index) #\<)
                          (- (string-length html) index))))
              (loop (+ index next) position stack))))))

;;; ---- Reading a tree ---------------------------------------------------------

(define (dom-text node)
  "Return the text of NODE, leaving out what a page does not read out loud.

The script, style, template and svg subtrees are left out: their text is
code or artwork, and a browser that drew it would be drawing a page
nobody sees."
  (cond ((text? node) (text-string node))
        ((element? node)
         (if (skipped-element? (element-tag node))
           ""
           (apply string-append (map dom-text (element-children node)))))
        (else "")))

(define (dom-find-all node tag)
  "Return every element TAG inside NODE, in reading order."
  (cond ((text? node) '())
        ((eq? (element-tag node) tag)
         (cons node (append-map (lambda (child) (dom-find-all child tag))
                                (element-children node))))
        (else (append-map (lambda (child) (dom-find-all child tag))
                          (element-children node)))))

(define (dom-find node tag)
  "Return the first element TAG inside NODE, or #f when there is none."
  (let ((all (dom-find-all node tag)))
    (and (pair? all) (car all))))

(define (dom-title node)
  "Return the title NODE names its page, or #f when it names none."
  (let ((title (dom-find node 'title)))
    (and title (let ((text (string-trim-both (dom-text title))))
                 (if (string-empty? text) #f text)))))

(define (dom-attribute element name default)
  "Return the attribute NAME of ELEMENT, or DEFAULT when it has none."
  (alist-ref (element-attributes element) name default))

(define (dom-empty? node)
  "Return #t when NODE holds no text a person would read."
  (string-empty? (string-trim-both (dom-text node))))

;;; ---- Writing a tree ---------------------------------------------------------

(define (attributes->string element)
  "Return the attributes of ELEMENT written as a tag's attributes."
  (apply string-append
         (map (lambda (pair)
                (format #f " ~a=\"~a\"" (car pair)
                        (string-replace-all
                         (string-replace-all (format #f "~a" (cdr pair)) "&" "&amp;")
                         "\"" "&quot;")))
              (element-attributes element))))

(define (dom->string node)
  "Return NODE written as HTML, which is what `C-u C-x =' shows a page as."
  (cond ((text? node)
         (let ((text (text-string node)))
           (string-replace-all (string-replace-all text "&" "&amp;") "<" "&lt;")))
        ((element? node)
         (let ((tag (element-tag node)))
           (if (eq? tag 'document)
             (apply string-append (map dom->string (element-children node)))
             (if (null? (element-children node))
               (format #f "<~a~a>" tag (attributes->string node))
               (format #f "<~a~a>~a</~a>" tag
                       (attributes->string node)
                       (apply string-append
                              (map dom->string (element-children node)))
                       tag)))))
        (else "")))
