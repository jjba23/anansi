;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The documents the site publishes, and the pages they become.
;;
;; The corpus is the tree's own Markdown -- README.md, every chapter under
;; `docs/' and every ADR record -- read where it lies rather than copied, so the
;; page a visitor reads and the file a reader reads on GitHub cannot drift
;; apart: `maak site' renders the two from one source.
;;
;; Two things are computed here rather than in the renderer: the title a
;; document is filed under (its first heading, which the page shell prints, so
;; the body is rendered one step down the type scale), and where each of the
;; document's own relative links lands on the site (`hacking.md' is
;; `hacking.html', `../README.md' is `../readme.html', and a target that is not
;; published -- a directory, the `editors/' tree -- is pointed at the source on
;; GitHub instead of at a page that does not exist).
;;
;; Code:

(define-module (site docs)
  #:declarative? #t
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-9)
  #:use-module (site markdown)
  #:export (documents
            document?
            document-source
            document-title
            document-output
            document-kind
            document-body
            document-outline
            document-blurb
            published-paths))

;; ====== A document ======

(define-record-type <document>
  (make-document source title output kind body outline)
  document?
  ;; The path in the tree: "docs/design.md".
  (source document-source)
  ;; The heading the document opens with, without the "anansi — " the chapters
  ;; share and without the markup around a name.
  (title document-title)
  ;; The path in the site: "docs/design.html".
  (output document-output)
  ;; 'readme, 'chapter or 'adr.
  (kind document-kind)
  ;; The rendered body, which starts one step down the type scale.
  (body document-body)
  ;; ((level title anchor) ...), the body's own headings in order.
  (outline document-outline))

;; ====== Paths ======

(define (read-file path)
  "The text of PATH."
  (call-with-input-file path
                        (lambda (port) (get-string-all port))))

(define (markdown-files directory)
  "The Markdown files of DIRECTORY, sorted."
  (sort (filter (lambda (name) (string-suffix? ".md" name))
                (scandir directory
                         (lambda (name)
                           (not (member name '("." ".."))))))
        string<?))

(define (path-segments path)
  "PATH as a list of the names between its slashes."
  (string-split path #\/))

(define (normalize-path path)
  "PATH with `.` dropped and `..` resolved, as a path from the tree's root."
  (let loop ((segments (path-segments path))
             (out '()))
    (cond
      [(null? segments) (string-join (reverse out) "/")]
      [(string=? (car segments) ".")
       (loop (cdr segments) out)]
      [(string=? (car segments) "..")
       (loop (cdr segments)
             (if (pair? out) (cdr out) (cons ".." out)))]
      [else (loop (cdr segments) (cons (car segments) out))])))

(define (directory-of path)
  "The directory PATH sits in, or \"\" for one at the root."
  (let ((slash (string-rindex path #\/)))
    (if slash (substring path 0 slash) "")))

(define (relative-to directory path)
  "PATH as a link written from DIRECTORY, both paths from the tree's root."
  (let* ((from (filter (lambda (segment) (not (string-null? segment)))
                       (path-segments directory)))
         (to (filter (lambda (segment) (not (string-null? segment)))
                     (path-segments path))))
    (let loop ((from from) (to to) (up '()))
      (cond
        [(and (pair? from) (pair? to) (string=? (car from) (car to)))
         (loop (cdr from) (cdr to) up)]
        [(pair? from)
         (loop (cdr from) to (cons ".." up))]
        [else
          (string-join (append (reverse up) to) "/")]))))

(define (split-fragment url)
  "URL as two values: the path, and the `#...' fragment that follows it."
  (let ((hash (string-index url #\#)))
    (if hash
      (values (substring url 0 hash) (substring url hash))
      (values url ""))))

(define (external-link? url)
  "True when URL leaves the site: a scheme, a fragment, or nothing at all."
  (or (string-null? url)
    (string-prefix? "#" url)
    (string-contains url "://")
    (string-prefix? "mailto:" url)))

;; ====== Titles and blurbs ======

(define (strip-inline-markup text)
  "TEXT without the Markdown an inline span is written in.

A title is the heading's own words: the backticks around a name and the
asterisks around a word are markup, and a link is its text."
  (let* ((linked (regexp-substitute/global #f "\\[([^]]*)\\]\\([^)]*\\)"
                                           text 'pre 1 'post))
         (bare (string-concatenate
                (filter-map (lambda (ch)
                              (and (not (memv ch '(#\` #\*)))
                                (string (if (char=? ch #\newline)
                                          #\space
                                          ch))))
                            (string->list linked)))))
    (string-trim-both bare)))

(define (first-heading text)
  "The text of TEXT's first ATX heading, or #f."
  (let ((line (find (lambda (line) (string-prefix? "# " line))
                    (string-split text #\newline))))
    (and line (string-trim (substring line 2)))))

(define (without-first-heading text)
  "TEXT with its first heading line left out, since the page prints it."
  (let loop ((lines (string-split text #\newline))
             (dropped #f)
             (out '()))
    (cond
      [(null? lines) (string-join (reverse out) "\n")]
      [(and (not dropped) (string-prefix? "# " (car lines)))
       (loop (cdr lines) #t out)]
      [else (loop (cdr lines) dropped (cons (car lines) out))])))

(define (title-of text source)
  "The title TEXT's own heading gives it, without the project's name in it.

Every chapter of this tree opens with `# anansi — ...' and the site's navigation
has the project's name in its own header, so the chapter is filed under the part
that names it."
  (let* ((plain (strip-inline-markup (or (first-heading text) source)))
         (prefix (cond
                   [(string-prefix? "anansi — " plain) "anansi — "]
                   [(string-prefix? "anansi -- " plain) "anansi -- "]
                   [else #f])))
    (if prefix
      (string-trim (substring plain (string-length prefix)))
      plain)))

;; ====== Reading a page back ======

(define (element-body node)
  "The children of the SXML element NODE, without its attribute list."
  (if (and (pair? (cdr node))
        (pair? (cadr node))
        (eq? '@ (caar (cdr node))))
    (cddr node)
    (cdr node)))

(define (text-pieces node)
  "The runs of text NODE carries, in order."
  (cond
    [(string? node) (list node)]
    [(not (pair? node)) '()]
    [(symbol? (car node)) (append-map text-pieces (element-body node))]
    [else (append-map text-pieces node)]))

(define (sxml-text node)
  "The text of NODE as one line of prose."
  (string-join (filter (lambda (piece) (not (string-null? piece)))
                       (map string-trim (text-pieces node)))
               " "))

(define (first-paragraph node)
  "The first <p> element NODE holds, or #f."
  (cond
    [(or (string? node) (not (pair? node))) #f]
    [(symbol? (car node))
     (if (eq? 'p (car node))
       node
       (any first-paragraph (element-body node)))]
    [else (any first-paragraph node)]))

(define (document-blurb document)
  "The first paragraph of DOCUMENT, as one line of prose.

It is what a card about the document says and what the page's own description
is: read from the rendered body, so the site never says something about a
chapter that the chapter does not say itself."
  (let* ((paragraph (first-paragraph (document-body document)))
         (text (if paragraph (sxml-text paragraph) "")))
    (if (> (string-length text) 200)
      (string-append (substring text 0 197) "…")
      text)))

;; ====== The corpus ======

;; The chapters in the order a reader should meet them.  A chapter that is not
;; in this list is still published -- it is simply threaded after these, in
;; alphabetical order, so adding a file to `docs/' cannot leave it off the site.
(define %chapter-order
  '("design" "comparison" "architecture" "core" "host" "port-contract" "manual"
    "extensions" "hacking" "quality" "security" "repository" "roadmap"
    "glossary" "api" "release-notes"))

;; Where a page that is not a document links to: the source on GitHub, for a
;; relative target the site does not publish.
(define %source-base
  "https://github.com/jjba23/anansi/blob/trunk/")

(define (chapter-sources)
  "The chapters under `docs/', in reading order."
  (let* ((found (map (lambda (name)
                       (string-append "docs/" name))
                     (markdown-files "docs")))
         (named (filter-map (lambda (chapter)
                              (let ((source (string-append "docs/"
                                                           chapter
                                                           ".md")))
                                (and (member source found) source)))
                            %chapter-order)))
    (append named (filter (lambda (source)
                            (not (member source named)))
                          found))))

(define (adr-sources)
  "The ADR records, in number order."
  (map (lambda (name) (string-append "docs/adr/" name))
       (markdown-files "docs/adr")))

(define (adr-record? source)
  "True when SOURCE is a record rather than the index over them."
  (not (string=? "docs/adr/README.md" source)))

;; The site's own paths: where each source lands.  `README.md' is the site's
;; readme rather than its landing page -- the landing page is written, not
;; rendered from the readme -- and an index is an `index.html', the way a server
;; reads a directory.
(define (published-paths)
  "The source-to-page pairs of everything the site publishes."
  (append
   (list (cons "README.md" "readme.html"))
   (map (lambda (source)
          (cons source (string-append (substring source 0 (- (string-length source) 3))
                                      ".html")))
        (chapter-sources))
   (map (lambda (source)
          (cons source
                (if (adr-record? source)
                  (string-append (substring source 0 (- (string-length source) 3))
                                 ".html")
                  "docs/adr/index.html")))
        (adr-sources))))

(define (page-of path pairs)
  "The page PATH is published as, or #f."
  (let ((pair (assoc path pairs)))
    (and pair (cdr pair))))

(define (link-rewriter source pairs)
  "A procedure that rewrites SOURCE's relative links for the page it becomes.

@table @var
@item source
The document the link is written in -- the path its links are relative to.
@item pairs
The published source-to-page pairs.
@end table

A target the site publishes becomes the page's own path, written relative to
where the page sits; a target that is in the tree but is not a page (a
directory, an image, the licence) keeps the path the document wrote; and a
target that is neither is pointed at the source, because a page that links to
nothing is worse than a page that sends a reader to GitHub."
  (let ((home (directory-of source)))
    (lambda (url)
      (if (external-link? url)
        url
        (call-with-values
          (lambda () (split-fragment url))
          (lambda (target fragment)
            (let* ((path (normalize-path (string-append home "/" target)))
                   (page (page-of path pairs)))
              (cond
                [page
                  (string-append (relative-to home page) fragment)]
                [(file-exists? path)
                 url]
                [else
                  (string-append %source-base path fragment)]))))))))

(define (document-of source output kind pairs)
  "The document SOURCE becomes at OUTPUT, with its links rewritten."
  (let* ((text (read-file source))
         (body-text (without-first-heading text))
         (rewrite (link-rewriter source pairs)))
    (make-document
     source
     (title-of text source)
     output
     kind
     (markdown->sxml body-text #:link rewrite #:level-shift 1)
     ;; the outline is a reader's list of the sections, so a heading's own
     ;; markup is not part of the label
     (map (lambda (row)
            (list (car row)
                  (strip-inline-markup (cadr row))
                  (caddr row)))
          (markdown-outline body-text #:level-shift 1)))))

(define (documents)
  "Every document the site publishes: the readme, the chapters, the ADR records
and the index over them, in navigation order."
  (let ((pairs (published-paths)))
    (append
     (list (document-of "README.md"
                        "readme.html"
                        'readme
                        pairs))
     (map (lambda (source)
            (document-of source
                         (cdr (assoc source pairs))
                         'chapter
                         pairs))
          (chapter-sources))
     (list (document-of "docs/adr/README.md"
                        "docs/adr/index.html"
                        'adr-index
                        pairs))
     (map (lambda (source)
            (document-of source
                         (cdr (assoc source pairs))
                         'adr
                         pairs))
          (filter adr-record? (adr-sources))))))
