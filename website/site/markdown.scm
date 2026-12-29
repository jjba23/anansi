;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Markdown -> SXML for the documents this site publishes.
;;
;; The site renders README.md, the chapters under `docs/' and the ADR records:
;; the same files a reader reads on GitHub.  So this is not a general-purpose
;; CommonMark implementation -- it is the part of Markdown this corpus actually
;; writes (ATX headings, backtick fences, pipe tables, `-' and `1.' lists, `>'
;; quotations, and the inline spans the chapters use), written against the
;; corpus, and it emits hygguile components so a chapter is the same design as
;; the rest of the site.
;;
;; Three things about the corpus decide how it works.
;;
;; First, 1300 of its backticks are Scheme's `` `x' '' quoting left over from an
;; older Org file: the closing mark is an apostrophe, not a backtick.  A code
;; span is therefore a matched pair of backticks, the way CommonMark says, and a
;; backtick with no partner is a backtick -- so a reader sees the characters the
;; author wrote rather than a span that swallowed the rest of the paragraph.
;; The `` `x' '' form itself is kept verbatim, which is what it is.
;;
;; Second, an emphasis or a link spans a soft line break, so a paragraph is
;; parsed as one run of text rather than line by line.
;;
;; Third, `hygguile' writes the text of an element as it is: `sxml->xml'
;; escapes only when it is asked to, which is what lets a page carry the
;; entities it means.  A document is not markup, so everything this file emits
;; is escaped here, and the two raw HTML lines README.md carries are the only
;; thing passed through.
;;
;; Code:

(define-module (site markdown)
  #:declarative? #t
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-14)
  #:use-module (hygguile hygguile)
  #:export (markdown->sxml
            markdown-outline
            escape-html
            slugify))

;; ====== Text ======

(define (escape-html text)
  "TEXT with the three characters that open markup written as references.

`sxml->xml' writes an element's text as it is, so a document that carries a
`<' of its own -- a generic in a shell snippet, an HTML tag in a key -- has to
be written as a reference before it reaches the serializer."
  (string-concatenate
   (map (lambda (ch)
          (case ch
            [(#\&) "&amp;"]
            [(#\<) "&lt;"]
            [(#\>) "&gt;"]
            [else (string ch)]))
        (string->list text))))

(define (blank? line)
  "True when LINE carries nothing but white space."
  (string-every char-whitespace? line))

(define (leading-spaces line)
  "How many spaces LINE opens with."
  (let loop ((i 0))
    (if (and (< i (string-length line))
          (char=? (string-ref line i) #\space))
      (loop (+ i 1))
      i)))

(define (drop-leading line count)
  "LINE with up to COUNT of its leading spaces removed."
  (let loop ((i 0)
             (left count))
    (if (and (> left 0)
          (< i (string-length line))
          (char=? (string-ref line i) #\space))
      (loop (+ i 1) (- left 1))
      (substring line i))))

(define (split-lines text)
  "TEXT as a list of lines, without the line endings."
  (string-split (string-map (lambda (ch)
                              (if (char=? ch #\return) #\space ch))
                            text)
                #\newline))

;; ====== Anchors ======

(define (slugify text)
  "The anchor heading TEXT is known by.

Lower case, white space as dashes, and nothing an anchor cannot spell.  This is
the rule the documents' own `#...' links already follow: `# The window's own
lines' is `#the-windows-own-lines', and a heading that is nothing but a code
span keeps the name inside the backticks."
  (string-concatenate
   (filter-map (lambda (ch)
                 (cond
                   [(char-whitespace? ch) "-"]
                   [(or (char-alphabetic? ch)
                      (char-numeric? ch)
                      (memv ch '(#\- #\_)))
                    (string (char-downcase ch))]
                   [else #f]))
               (string->list text))))

;; The anchors a document has used so far, so that the second `## Checks' of a
;; chapter is `#checks-1' rather than the same id twice.
(define current-anchors
  (make-parameter #f))

(define (anchor-for heading)
  "The unique anchor HEADING carries in the document being rendered."
  (let* ((base (slugify (string-trim heading)))
         (table (current-anchors))
         (seen (and table (hash-ref table base 0))))
    (when table
      (hash-set! table base (+ seen 1)))
    (if (zero? seen)
      base
      (string-append base "-" (number->string seen)))))

;; ====== Inline spans ======

;; Scheme's `` `x' '' quoting, as the corpus writes it: a backtick, no backtick
;; inside, an apostrophe, and then the end of a word -- or of a possessive,
;; `` `(anansi privacy)'s '' -- rather than the middle of one.
;;
;; One character at least, since `` `'" '' is a backtick that opens the code
;; span around `()' rather than a quotation of nothing; and the trailing check
;; is what keeps `` `(make-proxy-context #:kind 'tor)` '' a code span: the
;; apostrophe in it stands inside the word `tor', and the span ends at a
;; backtick.
;;
;; The question is only ever asked at a backtick the scanner has *reached*, not
;; of the whole paragraph.  That is what tells the two apart: a match that began
;; at the backtick closing a code span would turn the prose's own apostrophe
;; into a closing mark, and the code span -- having lost its partner -- would
;; swallow the rest of the paragraph.
(define org-quote-re
  (make-regexp "`([^`\n]+)'(s?)([^A-Za-z0-9]|$)"))

(define (scan-org-quote text start)
  "The `` `x' '' run opening at START, and the index past it, or #f."
  (let ((matched (regexp-exec org-quote-re text start)))
    (and matched
      (= start (match:start matched))
      (cons (match:substring matched 0)
            (match:end matched)))))

;; A soft line break is a space to an HTML reader, and a run of spaces is one
;; space; collapsing them here is what lets a span cross a line.
(define (normalize-inline text)
  "TEXT with its line breaks and runs of white space as single spaces."
  (string-join (string-tokenize text
                                (char-set-complement char-set:whitespace))
               " "))

(define (run-length text from ch)
  "How many CH characters TEXT carries in a row, starting at FROM."
  (let loop ((i from))
    (if (and (< i (string-length text))
          (char=? (string-ref text i) ch))
      (loop (+ i 1))
      (- i from))))

(define (find-run text from ch width)
  "The index at which TEXT holds a run of exactly WIDTH CH characters.

The scan starts at FROM and skips over runs of another width, which is what
makes a code span a matched pair."
  (let loop ((i from))
    (cond
      [(>= i (string-length text)) #f]
      [(char=? (string-ref text i) ch)
       (let ((width-here (run-length text i ch)))
         (if (= width-here width)
           i
           (loop (+ i width-here))))]
      [else (loop (+ i 1))])))

(define (scan-code-span text start)
  "The code span opening at START, or #f.

Returns the content and the index just past the closing backticks.  A backtick
run with no partner of the same width is not a code span, so the caller writes
it as the character it is."
  (let* ((width (run-length text start #\`))
         (close (find-run text (+ start width) #\` width)))
    (and close
      (cons (let* ((content (substring text (+ start width) close))
                   (length (string-length content)))
              ;; CommonMark drops one space from each end when the content
              ;; has one and is not nothing but spaces.
              (if (and (> length 1)
                    (char=? (string-ref content 0) #\space)
                    (char=? (string-ref content (- length 1)) #\space)
                    (not (string-every char-whitespace? content)))
                (substring content 1 (- length 1))
                content))
            (+ close width)))))

(define (matching-bracket text from open close)
  "The index of the CLOSE bracket that matches the OPEN bracket at FROM, or #f."
  (let loop ((i from)
             (depth 0))
    (cond
      [(>= i (string-length text)) #f]
      [(char=? (string-ref text i) #\\)
       (loop (+ i 2) depth)]
      [(char=? (string-ref text i) open)
       (loop (+ i 1) (+ depth 1))]
      [(char=? (string-ref text i) close)
       (if (= depth 1)
         i
         (loop (+ i 1) (- depth 1)))]
      [else (loop (+ i 1) depth)])))

(define (link-target target)
  "The URL of a link TARGET, without an optional title beside it."
  (let* ((trimmed (string-trim-both target))
         (space (string-index trimmed #\space)))
    (if (and space (string-index trimmed #\"))
      (string-trim-both (substring trimmed 0 space))
      trimmed)))

(define (scan-link text start)
  "The link whose `[' stands at START, or #f.

Returns the link's text, its URL and the index just past the closing `)'.
Brackets and parentheses nest, because a badge is an image inside a link and a
link's own text can carry parentheses of its own."
  (let* ((text-close (matching-bracket text start #\[ #\]))
         (open-paren (and text-close (+ text-close 1))))
    (and open-paren
      (< open-paren (string-length text))
      (char=? (string-ref text open-paren) #\()
      (let ((close (matching-bracket text open-paren #\( #\))))
        (and close
          (list (substring text (+ start 1) text-close)
                (link-target (string-trim (substring text
                                                     (+ open-paren 1)
                                                     close)))
                (+ close 1)))))))

(define (scan-emphasis text start)
  "The emphasis or strong span opening at START, or #f.

Returns the kind (`em' or `strong'), the content, and the index just past the
closing delimiters.  Two asterisks make a strong span, one makes emphasis, and
the closer has to be a run of the same width that is not opened by a space."
  (let* ((width (min 2 (run-length text start #\*)))
         (from (+ start width))
         (close (find-run text from #\* width)))
    (and close
      (not (string-null? (substring text from close)))
      (char-not-whitespace? (string-ref text from))
      (char-not-whitespace? (string-ref text (- close 1)))
      (list (if (= width 2) 'strong 'em)
            (substring text from close)
            (+ close width)))))

(define (char-not-whitespace? ch)
  "True when CH is not white space."
  (not (char-whitespace? ch)))

(define raw-tag-re
  (make-regexp "</?[A-Za-z][A-Za-z0-9-]*([^>]*)>"))

(define (scan-raw-tag text start)
  "The HTML tag written at START, and the index just past it, or #f.

README.md carries two of these (an `<img>' and a `<span>'), and they are the
only markup a document is allowed to write itself.  `^' is not used in the
pattern because a scan from an offset would still anchor it at the beginning of
the paragraph, so the match has to say where it starts."
  (let ((matched (regexp-exec raw-tag-re text start)))
    (and matched
      (= start (match:start matched))
      (let ((tag (match:substring matched 0)))
        (cons tag (+ start (string-length tag)))))))

(define (scan-inline text)
  "TEXT as a list of SXML nodes."
  (let ((length (string-length text)))
    (let loop ((i 0)
               (chunk '())
               (nodes '()))
      (define (flush)
        ;; The characters gathered since the last span, escaped.
        (if (null? chunk)
          nodes
          (cons (escape-html (list->string (reverse chunk)))
                nodes)))
      (define (emit node next)
        (loop next '() (cons node (flush))))
      (define (emit-text string next)
        ;; A span that is written out as the characters it is, rather than as
        ;; an element: Scheme's `` `x' '' quotation is one, and so is a backtick
        ;; with no partner.
        (if (string-null? string)
          (loop next chunk nodes)
          (emit (escape-html string) next)))
      (cond
        [(>= i length) (reverse (flush))]
        [(char=? (string-ref text i) #\\)
         (if (< (+ i 1) length)
           (loop (+ i 2) (cons (string-ref text (+ i 1)) chunk) nodes)
           (loop (+ i 1) (cons (string-ref text i) chunk) nodes))]
        [(char=? (string-ref text i) #\`)
         (let ((quoted (scan-org-quote text i)))
           (if quoted
             (emit-text (car quoted) (cdr quoted))
             (let ((span (scan-code-span text i)))
               (if span
                 (emit (code (escape-html (car span)))
                       (cdr span))
                 (loop (+ i 1) (cons #\` chunk) nodes)))))]
        [(and (char=? (string-ref text i) #\!)
           (< (+ i 1) length)
           (char=? (string-ref text (+ i 1)) #\[))
         (let ((link (scan-link text (+ i 1))))
           (if link
             (emit (image-node (cadr link) (car link))
                   (caddr link))
             (loop (+ i 1) (cons #\! chunk) nodes)))]
        [(char=? (string-ref text i) #\[)
         (let ((link (scan-link text i)))
           (if link
             (emit (a (scan-inline (car link))
                      #:href (link-target-of (cadr link)))
                   (caddr link))
             (loop (+ i 1) (cons #\[ chunk) nodes)))]
        [(char=? (string-ref text i) #\*)
         (let ((span (scan-emphasis text i)))
           (if span
             (emit (let ((content (scan-inline (cadr span))))
                     (if (eq? (car span) 'strong)
                       (strong content)
                       (em content
                           #:color '(text-onyx-500 dark:text-stone-300)
                           #:weight '(font-normal)
                           #:size '(text-lg)
                           #:leading '(leading-6))))
                   (caddr span))
             (loop (+ i 1) (cons #\* chunk) nodes)))]
        [(char=? (string-ref text i) #\<)
         (let ((tag (scan-raw-tag text i)))
           (if tag
             (emit (car tag) (cdr tag))
             (loop (+ i 1) (cons #\< chunk) nodes)))]
        [else (loop (+ i 1) (cons (string-ref text i) chunk) nodes)]))))

(define current-link-rewrite
  (make-parameter (lambda (url) url)))

(define (link-target-of url)
  "URL as the page links it: the rewrite the document was rendered with."
  ((current-link-rewrite) url))

;; A badge is an inline image and a screenshot is a block: the two are told
;; apart by the file, and a vector drawing is always the first.
(define (image-node url alt)
  "The <img> node URL and ALT render to."
  (if (string-suffix? ".svg" url)
    `(img (@ (src ,url)
             (alt ,alt)
             (class ,(mk-class '(inline-block
                                 align-middle
                                 h-6
                                 w-auto))))
          "")
    (img #:src url
         #:alt alt
         #:img-classes '(max-w-full h-auto))))

(define (inline-nodes text)
  "TEXT, one paragraph's worth of inline Markdown, as a list of SXML nodes."
  (scan-inline (normalize-inline text)))

;; ====== Blocks ======

(define atx-re
  (make-regexp "^[ ]{0,3}(#{1,6})[ ]+(.*)$"))

(define fence-re
  (make-regexp "^([ ]*)(`{3,})[ ]*([^ ]*)[ ]*$"))

(define quote-re
  (make-regexp "^[ ]{0,3}>(.*)$"))

(define bullet-re
  (make-regexp "^([ ]*)([-+*])([ ]+)(.*)$"))

(define ordered-re
  (make-regexp "^([ ]*)([0-9]{1,9})([.)])([ ]+)(.*)$"))

(define table-separator-re
  (make-regexp "^[ ]*\\|?[ ]*:?-+:?[ ]*(\\|[ ]*:?-+:?[ ]*)*\\|?[ ]*$"))

(define thematic-re
  (make-regexp "^[ ]{0,3}((-{3,})|(\\*{3,})|(_{3,}))[ ]*$"))

(define (atx-line? line)
  "True when LINE is a heading."
  (regexp-exec atx-re line))

(define (fence-line? line)
  "True when LINE opens a fenced code block."
  (regexp-exec fence-re line))

(define (quote-line? line)
  "True when LINE opens a quotation."
  (regexp-exec quote-re line))

(define (table-row? line)
  "True when LINE looks like a row of a pipe table."
  (string-index line #\|))

(define (table-separator? line)
  "True when LINE is the rule under a table's header row."
  (and (string-index line #\-)
    (regexp-exec table-separator-re line)))

;; A list marker, as the numbers a list is built from: the indentation it sits
;; at, whether it is ordered, the number it starts at when it is, the column its
;; content begins in, and the content of the line.
(define (list-marker line)
  "The list item LINE opens, or #f.

Returns a list of the marker's indentation, its kind (`bullet' or `ordered'),
its start number, the column its content begins in and that content."
  (let ((bullet (regexp-exec bullet-re line)))
    (if bullet
      (let ((indent (string-length (match:substring bullet 1)))
            (spaces (match:substring bullet 3)))
        (list indent
              'bullet
              1
              (+ indent 1 (string-length spaces))
              (match:substring bullet 4)))
      (let ((ordered (regexp-exec ordered-re line)))
        (and ordered
          (let ((indent (string-length (match:substring ordered 1)))
                (number (match:substring ordered 2))
                (spaces (match:substring ordered 4)))
            (list indent
                  'ordered
                  (string->number number)
                  (+ indent (string-length number) 1
                     (string-length spaces))
                  (match:substring ordered 5))))))))

;; The block parsers.  Each one takes the remaining lines and returns a pair of
;; the nodes it rendered and the lines it did not consume, so the loop below is
;; one block at a time with no lookahead shared between them.

(define (paragraph-node text)
  "The paragraph node for TEXT."
  (p (inline-nodes text)
     #:size '(text-lg)
     #:leading '(leading-6)))

(define (heading-size level)
  "The type scale a heading of LEVEL sits at.

The scale starts one step smaller on a phone and grows at the small
breakpoint, so a long chapter title does not fill the viewport before its
first paragraph."
  (case level
    [(1) '(text-4xl)]
    [(2) '(text-2xl sm:text-3xl)]
    [(3) '(text-xl sm:text-2xl)]
    [else '(text-lg sm:text-xl)]))

(define (heading-margin level)
  "The space a heading of LEVEL keeps above and below it."
  (case level
    [(1) '(mt-12 mb-4)]
    [(2) '(mt-10 mb-3)]
    [else '(mt-8 mb-2)]))

(define (heading-node level text)
  "The heading node: its anchor, its type and its inline content."
  `(,(string->symbol (string-append "h" (number->string level)))
    (@ (id ,(anchor-for text))
       (class ,(mk-class (append (heading-size level)
                                 '(font-bold
                                   font-sans
                                   text-onyx-300
                                   dark:text-stone-300
                                   scroll-mt-32)
                                 (heading-margin level)))))
    ,@(inline-nodes text)))

(define (parse-heading lines)
  "Consume a heading: (nodes . rest)."
  (let* ((matched (regexp-exec atx-re (car lines)))
         (level (string-length (match:substring matched 1)))
         (text (string-trim (match:substring matched 2))))
    (cons (list (heading-node (+ level (current-level-shift)) text))
          (cdr lines))))

;; How far a document's headings move down the scale: a chapter's own title is
;; the page's `<h1>', so the first heading of the body is an `<h2>'.
(define current-level-shift
  (make-parameter 0))

(define (fence-closes? line fence)
  "True when LINE closes a fence opened with FENCE."
  (let ((trimmed (string-trim-both line)))
    (and (string-prefix? fence trimmed)
      (string-every (lambda (ch) (char=? ch #\`)) trimmed))))

(define (code-block text language)
  "The code block node for TEXT, labelled with LANGUAGE when it has one."
  `(div (@ (class ,(mk-class '(flex flex-col gap-1 my-4))))
        ,@(if (string-null? language)
            '()
            (list `(span (@ (class ,(mk-class '(text-xs
                                                font-light
                                                font-mono
                                                text-onyx-300
                                                dark:text-stone-500))))
                         ,(escape-html language))))
        ,(pre (escape-html text)
              #:size '(text-sm)
              #:leading '(leading-5))))

(define (parse-fence lines)
  "Consume a fenced code block: (nodes . rest)."
  (let* ((matched (regexp-exec fence-re (car lines)))
         (indent (string-length (match:substring matched 1)))
         (fence (match:substring matched 2))
         (language (match:substring matched 3)))
    (let loop ((rest (cdr lines))
               (body '()))
      (cond
        [(null? rest)
         (cons (list (code-block (string-join (reverse body) "\n") language))
               '())]
        [(fence-closes? (car rest) fence)
         (cons (list (code-block (string-join (reverse body) "\n") language))
               (cdr rest))]
        [else (loop (cdr rest)
                    (cons (drop-leading (car rest) indent) body))]))))

(define (table-cells line)
  "The cells of a table row LINE, trimmed."
  (let* ((trimmed (string-trim line))
         (parts (string-split trimmed #\|))
         (without-open (if (and (pair? parts)
                             (string-null? (car parts)))
                         (cdr parts)
                         parts))
         (without-close (let ((reversed (reverse without-open)))
                          (if (and (pair? reversed)
                                (string-null? (car reversed)))
                            (reverse (cdr reversed))
                            without-open))))
    (map string-trim without-close)))

(define (column-alignment cell)
  "The alignment a separator CELL asks for."
  (cond
    [(and (string-prefix? ":" cell) (string-suffix? ":" cell)) 'center]
    [(string-suffix? ":" cell) 'right]
    [else 'left]))

(define (row-cells row width)
  "ROW with exactly WIDTH cells, short rows padded with nothing."
  (let loop ((cells row)
             (left width)
             (out '()))
    (cond
      [(= left 0) (reverse out)]
      [(null? cells) (loop '() (- left 1) (cons "" out))]
      [else (loop (cdr cells) (- left 1) (cons (car cells) out))])))

(define (alignment-key alignment)
  "The `#:align' value a cell takes, or #f for the statement of nothing."
  (if (eq? alignment 'left)
    #f
    alignment))

(define (table-node header alignments rows)
  "The table node for HEADER, its ALIGNMENTS and its ROWS."
  (let ((width (length alignments)))
    (table
     (list (thead (list (tr (map (lambda (cell alignment)
                                   (th (inline-nodes cell)
                                       #:scope 'col
                                       #:align (alignment-key alignment)))
                                 (row-cells header width)
                                 alignments))))
           (tbody (map (lambda (row)
                         (tr (map (lambda (cell alignment)
                                    (td (inline-nodes cell)
                                        #:align (alignment-key alignment)))
                                  (row-cells row width)
                                  alignments)))
                       rows)))
     #:table-classes '(w-full min-w-full border-collapse text-left text-md))))

(define (parse-table lines)
  "Consume a pipe table: (nodes . rest)."
  (let* ((header (table-cells (car lines)))
         (alignments (map column-alignment (table-cells (cadr lines)))))
    (let loop ((rest (cddr lines))
               (rows '()))
      (if (and (pair? rest)
            (not (blank? (car rest)))
            (table-row? (car rest)))
        (loop (cdr rest) (cons (table-cells (car rest)) rows))
        (cons (list (table-node header alignments (reverse rows)))
              rest)))))

(define (parse-quote lines)
  "Consume a quotation: (nodes . rest).

A bare `>' inside one is the blank line between two paragraphs of the same
quotation, which is how README.md writes its three-paragraph preamble."
  (let loop ((rest lines)
             (body '()))
    (if (and (pair? rest) (quote-line? (car rest)))
      (let ((text (string-trim (match:substring (regexp-exec quote-re
                                                             (car rest))
                                                1))))
        (loop (cdr rest) (cons text body)))
      (cons (list (quote-node (parse-blocks (reverse body))))
            rest))))

(define (quote-node nodes)
  "The quotation node for NODES."
  `(blockquote (@ (class ,(mk-class '(hg-quote
                                      my-6
                                      flex
                                      flex-col
                                      gap-2
                                      max-w-prose
                                      pl-4
                                      border-l-4
                                      border-stone-500/50
                                      dark:border-onyx-100/50))))
               ,@nodes))

(define (parse-list lines)
  "Consume a list: (nodes . rest)."
  (let* ((first (list-marker (car lines)))
         (indent (car first))
         (kind (cadr first))
         (start (caddr first)))
    (let loop ((rest lines)
               (items '()))
      (let ((marker (and (pair? rest)
                      (not (blank? (car rest)))
                      (list-marker (car rest)))))
        (cond
          [(and marker
             (eq? (cadr marker) kind)
             (= (car marker) indent))
           (let ((collected (collect-item rest marker)))
             (loop (cdr collected)
                   (cons (list-item-node (parse-blocks (car collected)))
                         items)))]
          ;; Blank lines between two items of the same list belong to it: a
          ;; loose list is still one list.
          [(and (pair? rest)
             (blank? (car rest))
             (let ((next (first-non-blank (cdr rest))))
               (and next
                 (let ((next-marker (list-marker next)))
                   (and next-marker
                     (eq? (cadr next-marker) kind)
                     (= (car next-marker) indent))))))
           (loop (cdr rest) items)]
          [else
            (cons (list (list-node kind start (reverse items))) rest)])))))

(define (first-non-blank lines)
  "The first line of LINES that carries something, or #f."
  (find (lambda (line) (not (blank? line))) lines))

(define (list-node kind start items)
  "The list node KIND and START put ITEMS in."
  (let ((tag (if (eq? kind 'ordered) 'ol 'ul))
        (classes (if (eq? kind 'ordered)
                   '(list-decimal list-inside my-4 flex flex-col gap-2
                                  text-onyx-500 dark:text-stone-300
                                  text-lg font-medium leading-6)
                   '(list-disc list-inside my-4 flex flex-col gap-2
                               text-onyx-500 dark:text-stone-300
                               text-lg font-medium leading-6))))
    `(,tag (@ ,@(if (and (eq? kind 'ordered) (not (= start 1)))
                  (list (list 'start (number->string start)))
                  '())
              (class ,(mk-class classes)))
      ,@items)))

(define (list-item-node blocks)
  "The list item BLOCKS render to.

An item that holds one paragraph keeps its text directly, so a bullet is a line
of prose rather than a paragraph in a box; an item with several blocks keeps
them, because that is what the author wrote."
  `(li (@ (class ,(mk-class '(pl-1))))
       ,@blocks))

(define (item-ends? line content-column item-indent)
  "True when LINE closes the list item whose content begins at CONTENT-COLUMN."
  (let ((marker (list-marker line)))
    (or (and marker (<= (car marker) item-indent))
      (and (< (leading-spaces line) content-column)
        (or (atx-line? line)
          (fence-line? line)
          (quote-line? line))))))

(define (collect-item lines marker)
  "Collect the lines of the item MARKER opens: (lines . rest)."
  (let ((content-column (list-ref marker 3))
        (indent (car marker))
        (payload (list-ref marker 4)))
    (let loop ((rest (cdr lines))
               (out (list payload)))
      (if (null? rest)
        (cons (reverse out) '())
        (let ((line (car rest)))
          (cond
            [(blank? line)
             ;; A blank line belongs to the item only when something that
             ;; does belongs after it.
             (let ((next (first-non-blank rest)))
               (if (and next
                     (>= (leading-spaces next) content-column))
                 (loop (cdr rest) (cons "" out))
                 (cons (reverse out) rest)))]
            [(>= (leading-spaces line) content-column)
             (loop (cdr rest)
                   (cons (drop-leading line content-column) out))]
            [(and (list-marker line)
               (> (leading-spaces line) indent))
             ;; A nested list indented less than the item's content column is
             ;; still the item's own list.
             (loop (cdr rest) (cons line out))]
            [(item-ends? line content-column indent)
             (cons (reverse out) rest)]
            [else
              ;; A wrapped line of the item's own paragraph: CommonMark calls
              ;; it a lazy continuation, and the corpus writes a few.
              (loop (cdr rest) (cons (string-trim line) out))]))))))

(define (thematic-line? line)
  "True when LINE is a thematic break."
  (regexp-exec thematic-re line))

(define (interrupts-paragraph? lines)
  "True when LINES opens a block that ends the paragraph before it."
  (let ((line (car lines)))
    (or (atx-line? line)
      (fence-line? line)
      (quote-line? line)
      (thematic-line? line)
      (let ((marker (list-marker line)))
        (and marker
          ;; A list can interrupt a paragraph, but `300.' in the middle of
          ;; one is a wrapped line that happens to start with a number.
          (or (eq? (cadr marker) 'bullet)
            (= (caddr marker) 1))))
      (and (table-row? line)
        (pair? (cdr lines))
        (table-separator? (cadr lines))))))

(define (parse-paragraph lines)
  "Consume a paragraph: (nodes . rest)."
  (let loop ((rest (cdr lines))
             (out (list (car lines))))
    (if (or (null? rest)
          (blank? (car rest))
          (interrupts-paragraph? rest))
      ;; The paragraph keeps its own line breaks until the inline scan has
      ;; read them: a `` `x' '' run closes on the line it opened on.
      (cons (list (paragraph-node (string-join (map string-trim
                                                    (reverse out))
                                               "\n")))
            rest)
      (loop (cdr rest) (cons (car rest) out)))))

(define (parse-blocks lines)
  "The SXML nodes LINES render to."
  (let loop ((lines lines)
             (nodes '()))
    (cond
      [(null? lines) (reverse nodes)]
      [(blank? (car lines)) (loop (cdr lines) nodes)]
      [else
        (consume lines
                 (lambda (parsed rest)
                   (loop rest (append (reverse parsed) nodes))))])))

(define (consume lines keep)
  "Parse the block LINES opens and hand its nodes and the rest to KEEP."
  (let ((line (car lines)))
    (cond
      [(fence-line? line)
       (let ((parsed (parse-fence lines)))
         (keep (car parsed) (cdr parsed)))]
      [(atx-line? line)
       (let ((parsed (parse-heading lines)))
         (keep (car parsed) (cdr parsed)))]
      [(quote-line? line)
       (let ((parsed (parse-quote lines)))
         (keep (car parsed) (cdr parsed)))]
      [(thematic-line? line)
       (keep (list (hr)) (cdr lines))]
      [(and (table-row? line)
         (pair? (cdr lines))
         (table-separator? (cadr lines)))
       (let ((parsed (parse-table lines)))
         (keep (car parsed) (cdr parsed)))]
      [(list-marker line)
       (let ((parsed (parse-list lines)))
         (keep (car parsed) (cdr parsed)))]
      [else
        (let ((parsed (parse-paragraph lines)))
          (keep (car parsed) (cdr parsed)))])))

;; ====== The entry point ======

(define* (markdown->sxml text
                         #:key
                         (link (lambda (url) url))
                         (level-shift 0))
  "Render the Markdown document TEXT as a list of SXML nodes.

@table @var
@item link
A procedure from a link's URL to the URL the page should carry, for a site that
publishes a `README.md' as HTML: the documents link to each other by file name.
@item level-shift
How far every heading moves down the type scale.  A chapter's own title is the
page's `h1', so its body starts at `h2'.
@end table

The anchors the headings carry are unique within one call, so two sections of
the same chapter that share a heading text are still two places a link can
point at."
  (parameterize ((current-anchors (make-hash-table))
                 (current-link-rewrite link)
                 (current-level-shift level-shift))
    (parse-blocks (split-lines text))))

(define* (markdown-outline text #:key (level-shift 0))
  "The headings of TEXT, in order, as a list of `(level title anchor)' rows.

The outline is what a chapter's own table of contents is built from.  It is
read from the same lines the body is rendered from and the anchors are minted
the same way, in the same order, so a row cannot point at an id the page does
not carry."
  (parameterize ((current-anchors (make-hash-table)))
    (let loop ((lines (split-lines text))
               (outline '()))
      (cond
        [(null? lines) (reverse outline)]
        [(fence-line? (car lines))
         ;; A heading inside a code fence is code.
         (let* ((matched (regexp-exec fence-re (car lines)))
                (fence (match:substring matched 2)))
           (loop (let skip ((rest (cdr lines)))
                   (cond
                     [(null? rest) '()]
                     [(fence-closes? (car rest) fence) (cdr rest)]
                     [else (skip (cdr rest))]))
                 outline))]
        [(atx-line? (car lines))
         (let* ((matched (regexp-exec atx-re (car lines)))
                (level (string-length (match:substring matched 1)))
                (title (string-trim (match:substring matched 2))))
           (loop (cdr lines)
                 (cons (list (+ level level-shift)
                             title
                             (anchor-for title))
                       outline)))]
        [else (loop (cdr lines) outline)]))))
