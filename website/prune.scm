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

(define (used-classes)
  "The classes the built pages carry, escaped the way CSS spells them."
  (parameterize ((scan-mode '(html js)))
    (scan-used-classes artifact-directory)))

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

(call-with-output-file page-stylesheet
                       (lambda (port) (display output port)))

(format #t
        "anansi site: olive-css: ~a classes, ~a -> ~a -> ~a bytes in ~a~%"
        (length used)
        (string-length sheet)
        (string-length cut)
        (string-length output)
        page-stylesheet)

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
  (string-append output companions))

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
