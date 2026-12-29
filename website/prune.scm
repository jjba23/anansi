;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The site's stylesheet: Olive CSS, pruned to the classes the pages carry.
;;
;; Olive's complete sheet is nine megabytes and the pages of this site use a few
;; hundred of its rules.  `maak site' renders the pages and then runs this: the
;; same prune hygguile's own showcase takes, over the same library,
;; `(olive-css tree-shaking)', which reads `website/dist' -- the rendered markup
;; and the scripts it inlines -- and writes `website/dist/olive.min.css' with
;; the rules for the classes those pages actually name.
;;
;; The prune reads the built pages rather than the Scheme that writes them: a
;; class can be bound to a variable or built with `format', and the page in
;; `dist' is the only statement of what a reader's browser is handed.
;;
;; Two steps, and the first is why this finishes in seconds:
;;
;;   1. The sheet is cut down to the blocks that can survive.  `tree-shake-css'
;;      compares every class token of every one of the framework's million
;;      selectors against the used list -- minutes of Guile for one stylesheet --
;;      and a block whose selector names a class nothing uses cannot survive
;;      that comparison.  Cutting first gives the same answer quickly, and the
;;      cut sheet is still judged by the library rather than by a copy of its
;;      rules: the two prunes' output was compared byte for byte for this site.
;;   2. `tree-shake-css' prunes the cut sheet.  It reads the full selectors, so
;;      a rule that shares a block with a class the page uses is kept whole,
;;      `:where' and `:is' are descended into, and a grouping at-rule that loses
;;      every child is dropped.
;;
;; It also reads back what it wrote.  A class the pages use that Olive defines
;; and the pruned sheet lost is a visual regression the build is meant to
;; prevent, so it is a failure; a name no stylesheet defines at all is a hook
;; (`hg-*'), an icon (`ph-*') or markup, and is reported by count.
;;
;;   guile -L ../olive-css/src website/prune.scm
;;
;; A script, not a module: run it, and let its exit status be the answer.

(use-modules (ice-9 format)
             (ice-9 ftw)
             (ice-9 textual-ports)
             (rnrs bytevectors)
             (srfi srfi-1)
             (srfi srfi-13)
             (olive-css tree-shaking))

;; Where the sister project the stylesheet comes from lives: the sibling
;; checkout this tree's tasks default to, or the variable that names another.
(define (sibling variable fallback)
  "The checkout VARIABLE names, or the sibling FALLBACK beside this tree."
  (let ((named (getenv variable)))
    (or named fallback)))

(define hygguile (sibling "ANANSI_HYGGUILE" "../hygguile"))

;; The complete stylesheet, as the framework keeps it.
(define full-stylesheet
  (string-append hygguile "/resources/css/olive.min.css"))

;; The directory the pages were rendered into.
(define artifact-directory "website/dist")

;; The copy the pages link, and the file it is written to.
(define page-stylesheet
  (string-append artifact-directory "/olive.min.css"))

;; The site's own responsive polish appended after the pruned framework sheet:
;; it carries hooks the pages name (`hg-site-*', `hg-docs-*', `hg-doc-body') for
;; layouts Olive's single utilities cannot express, and is not part of Olive.
(define site-stylesheet "website/site.css")

;; The companion sheets hygguile inlines into every page: a class they define is
;; painted whether or not Olive's pruned sheet carries it.
(define companion-sheets
  (map (lambda (name)
         (string-append hygguile "/resources/css/" name))
       '("hygguile-extras.css" "fly-out.css" "no-js.css")))

(define (read-all path)
  (call-with-input-file path
                        (lambda (port) (get-string-all port))))

(define (built-pages)
  "The HTML files the render left in ARTIFACT-DIRECTORY."
  (if (file-exists? artifact-directory)
    (map (lambda (name)
           (string-append artifact-directory "/" name))
         (scandir artifact-directory
                  (lambda (name) (string-suffix? ".html" name))))
    '()))

(unless (pair? (built-pages))
  (format (current-error-port)
          "anansi site: no built pages under ~a; render them first~%"
          artifact-directory)
  (exit 1))

(unless (file-exists? full-stylesheet)
  (format (current-error-port)
          "anansi site: ~a is not there; name the hygguile checkout with~%"
          full-stylesheet)
  (format (current-error-port) "  ANANSI_HYGGUILE=/path/to/hygguile~%")
  (exit 1))

;; ====== The classes the pages use ======

;; Every file under DIRECTORY the scan reads, recursively.
(define (scan-files directory)
  (append-map
   (lambda (name)
     (let ((path (string-append directory "/" name)))
       (if (eq? 'directory (stat:type (stat path)))
         (scan-files path)
         (list path))))
   (scandir directory (lambda (name) (not (member name '("." "..")))))))

;; The string-literal words in SNIPPET, escaped as CSS spells them.
(define (quoted-class-words snippet)
  (let ((length (string-length snippet)))
    (let loop ((i 0)
               (out '()))
      (cond
        [(>= i length) out]
        [(or (char=? (string-ref snippet i) #\")
           (char=? (string-ref snippet i) #\'))
         (let* ((quote (string-ref snippet i))
                (close (string-index snippet quote (+ i 1))))
           (if close
             (loop (+ close 1)
                   (append (class-names-in-text
                            (substring snippet (+ i 1) close))
                           out))
             out))]
        [else (loop (+ i 1) out)]))))

(define (whitespace-char? char)
  "True for the whitespace that may separate an attribute's name and value."
  (or (char=? char #\space)
    (char=? char #\tab)
    (char=? char #\newline)))

(define (skip-whitespace text from)
  "Return the index of the first non-whitespace character at or after FROM."
  (let ((length (string-length text)))
    (let loop ((i from))
      (if (and (< i length) (whitespace-char? (string-ref text i)))
        (loop (+ i 1))
        i))))

(define (attribute-name-end text at)
  "Return the index after the `class' or `className' attribute at AT."
  (let ((after (+ at 5)))
    (if (and (<= (+ after 4) (string-length text))
          (string=? (substring text after (+ after 4)) "Name"))
      (+ after 4)
      after)))

(define (class-attribute-value text after)
  "Read a quoted class value whose `=' follows AFTER; return (classes . next).

#f means the name was not followed by an equals sign and a quoted value."
  (let* ((length (string-length text))
         (equals (skip-whitespace text after)))
    (cond
      [(or (>= equals length) (not (char=? (string-ref text equals) #\=))) #f]
      [else
        (let* ((quote-at (skip-whitespace text (+ equals 1)))
               (quote (and (< quote-at length) (string-ref text quote-at))))
          (cond
            [(not (and quote (or (char=? quote #\") (char=? quote #\')))) #f]
            [else
              (let ((close (string-index text quote (+ quote-at 1))))
                (and close
                  (cons (class-names-in-text
                         (substring text (+ quote-at 1) close))
                        (+ close 1))))]))])))

;; The classes an HTML page names in a class or className attribute.  A plain
;; scan finds `class' and reads its quoted value; unlike the library's regexp
;; loop, it does not rescan the text from every match.
(define (html-attribute-classes text)
  (let loop ((from 0)
             (out '()))
    (let ((at (string-contains text "class" from)))
      (cond
        [(not at) (reverse out)]
        [(and (> at 0) (char=? (string-ref text (- at 1)) #\:))
         (loop (+ at 5) out)]
        [else
          (let ((value (class-attribute-value
                        text (attribute-name-end text at))))
            (if value
              (loop (cdr value) (append (car value) out))
              (loop (+ at 5) out)))]))))

;; The classes a page's inline script names through classList calls and the
;; strings in them.
(define (script-classes text)
  (let ((length (string-length text)))
    (let loop ((from 0)
               (out '()))
      (let ((at (string-contains text "classList." from)))
        (if at
          (let* ((open (string-index text #\( at))
                 (close (and open (let scan ((i (+ open 1)) (depth 1))
                                    (cond
                                      [(>= i length) #f]
                                      [(char=? (string-ref text i) #\()
                                       (scan (+ i 1) (+ depth 1))]
                                      [(char=? (string-ref text i) #\))
                                       (if (= depth 1) i (scan (+ i 1) (- depth 1)))]
                                      [else (scan (+ i 1) depth)])))))
            (if close
              (loop (+ close 1)
                    (append (quoted-class-words
                             (substring text (+ open 1) close))
                            out))
              (loop (+ at 10) out)))
          (reverse out))))))

;; The classes the built pages carry, escaped the way CSS spells them.  The
;; library reads whole files with `regexp-exec' offsets, which is quadratic on
;; the long manual and release-notes pages; these plain scans find the same
;; classes and finish in a second.
(define (used-classes)
  (delete-duplicates
   (append-map
    (lambda (path)
      (if (any (lambda (suffix) (string-suffix? suffix path))
               '(".html" ".htm" ".js" ".mjs" ".cjs" ".ts"))
        (let ((text (call-with-input-file path get-string-all)))
          (append (html-attribute-classes text)
                  (script-classes text)))
        '()))
    (scan-files artifact-directory))))

(define used
  (used-classes))

(define (name-in class)
  "CLASS as the markup writes it: `dark\\:bg-onyx-900' is `dark:bg-onyx-900'."
  (parameterize ((scan-mode '(html js)))
    (unescape-class-name class)))

;; ====== Cutting the sheet down to what can survive ======

;; The used classes as a hash table: the question below is asked of every one of
;; the framework's million blocks, and a list would be a scan of a few hundred
;; names each time.
(define used-set
  (let ((table (make-hash-table)))
    (for-each (lambda (class) (hash-set! table class #t)) used)
    table))

;; What ends a class name in a selector: the library reads a name up to one of
;; these, so a token cut here is a token it would have compared.
(define class-terminators
  (list #\{ #\} #\: #\, #\space #\newline #\tab #\> #\~ #\) #\( #\] #\[ #\+
        #\* #\"))

(define (class-tokens-of text)
  "The class names TEXT carries, escaped as CSS spells them."
  (let ((length (string-length text)))
    (let loop ((from 0)
               (out '()))
      (let ((dot (string-index text #\. from)))
        (cond
          [(not dot) (reverse out)]
          [else
            (let scan ((j (+ dot 1)))
              (cond
                [(>= j length)
                 (loop j (cons (substring text (+ dot 1) j) out))]
                ;; an escaped character is part of the name: `dark\:bg-x'
                [(char=? (string-ref text j) #\\) (scan (+ j 2))]
                [(memv (string-ref text j) class-terminators)
                 (loop j (cons (substring text (+ dot 1) j) out))]
                [else (scan (+ j 1))]))])))))

(define (candidate-block? prelude)
  "True when a block with PRELUDE can survive the prune.

The categories are the library's own: a grouping at-rule is kept and descended
into, `@keyframes' and `@view-transition' are kept whole, a selector with no
class at all is a reset and is kept, and `:where'/`:is' rules are judged by what
their body holds rather than by the prelude.  Everything else is a utility rule,
and it survives only when its own selector names a class the pages use."
  (or (string-prefix? "@" prelude)
    (string-prefix? ":where" prelude)
    (string-prefix? ":is" prelude)
    (let ((tokens (class-tokens-of prelude)))
      (or (null? tokens)
        (any (lambda (token) (hash-ref used-set token)) tokens)))))

(define sheet
  (read-all full-stylesheet))

;; The library's own parser and serializer, so the cut sheet is the shape the
;; prune would have read: only the blocks that cannot survive are left out.
(define cut
  (serialize-css-blocks
   (filter (lambda (node) (candidate-block? (car node)))
           (parse-css-blocks sheet))))

(define output
  (tree-shake-css cut used))

(define site-css
  (if (file-exists? site-stylesheet)
    (read-all site-stylesheet)
    ""))

(define served-stylesheet
  (string-append output
                 (if (string-null? site-css) "" "\n")
                 site-css))

(define (byte-length text)
  "Return TEXT's length in UTF-8 bytes."
  (bytevector-length (string->utf8 text)))

(call-with-output-file page-stylesheet
                       (lambda (port) (display served-stylesheet port)))

(format #t
        (string-append
         "anansi site: olive-css: ~a classes, ~a -> ~a -> ~a + ~a = ~a bytes "
         "in ~a (~a from site.css)~%")
        (length used)
        (byte-length sheet)
        (byte-length cut)
        (byte-length output)
        (byte-length site-css)
        (byte-length served-stylesheet)
        page-stylesheet
        (byte-length site-css))

;; ====== Reading the sheet back ======

(define (defines-class? sheet class)
  "True when SHEET selects on CLASS, in a rule or in a state of one."
  (let loop ((from 0))
    (let ((at (string-contains sheet (string-append "." class) from)))
      (cond
        [(not at) #f]
        [(let ((after (+ at 1 (string-length class))))
           (or (>= after (string-length sheet))
             (memv (string-ref sheet after)
                   '(#\{ #\: #\, #\space #\newline #\tab #\> #\~ #\)))))
         #t]
        [else (loop (+ at 1))]))))

;; The companion sheets, read once: a class they define is painted whether or
;; not Olive's pruned sheet carries it.
(define companions
  (string-concatenate (map read-all companion-sheets)))

(define served
  (string-append served-stylesheet companions))

(define names
  (delete-duplicates (map name-in used)))

(define (dropped-in class)
  "True when Olive defines CLASS and the pruned sheet does not."
  (and (not (defines-class? served class))
    (defines-class? sheet class)
    (not (defines-class? companions class))))

(define lost
  (sort (filter dropped-in names) string<?))

(unless (null? lost)
  (format (current-error-port)
          "anansi site: ~a class(es) the pages use were pruned away: ~a~%"
          (length lost)
          (string-join lost " "))
  (exit 1))

(format #t
        "anansi site: olive-css: ~a name(s) no stylesheet defines (hooks, icons, markup)~%"
        (length (filter (lambda (class) (not (defines-class? served class)))
                        names)))
