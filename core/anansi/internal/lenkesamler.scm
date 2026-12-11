;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; URL-versus-search for the prompt commands (README.org, Section 4.5; task
;; M2-03).
;;
;; The sibling `lenkesamler' library owns this question for the browser as a
;; whole.  This checkout does not vendor the sibling, so this module keeps the
;; small, documented subset M2-03 needs: the scheme list, the predicate that
;; says whether text already carries one, and the one search template.  When the
;; sibling is packaged for this Guile, the names here stay the same and its
;; implementation can replace this file without touching a command.
;;
;; The rule is deliberately data, not a chain of special cases: a known scheme
;; is a URL, a host-shaped token (a dot, no whitespace) is a URL, and everything
;; else is a search.  `codeberg.org/x', `mailto:...' and `magnet:...' therefore
;; need no arm each, and a bare word never becomes a URL by accident.
;;
;; Nothing here does I/O or reads configuration.

(define-module (anansi internal lenkesamler)
  #:declarative? #f
  #:use-module (rnrs bytevectors)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 format)
  #:export (url-schemes
            url-string-with-protocol
            absolute-url?
            search-url
            url-or-search
            lenkesamler-available?
            bookmark-datum?
            bookmarks-source
            bookmarks-of-import-text
            render-bookmarks-text))

;; The schemes a browser command may open without treating the text as a
;; search.  It is a list and not a predicate so a settings file or a test can
;; read the same vocabulary the command uses.
(define %url-schemes
  '("http" "https" "ftp" "file" "data" "about" "mailto" "magnet"
    "view-source"))

(define (url-schemes)
  "Return the URL schemes this browser recognizes, in a stable order.

The list is the one `absolute-url?' reads, so a caller that adds a scheme adds
it here and in no command.  @code{http}, @code{https}, @code{ftp}, @code{file},
@code{data}, @code{about}, @code{mailto}, @code{magnet} and @code{view-source}
are enough for M2-03; a future scheme is a line, not a branch.

@example
(url-schemes)
@result{} (\"http\" \"https\" ...)
@end example"
  %url-schemes)

;; The scheme a string starts with, lower-cased and without its colon, or `#f'.
;; A scheme is ASCII letters followed by letters, digits, `+', `-' or `.'; the
;; question mark in `magnet:?xt=...' belongs to the location, not the scheme.
(define (url-string-with-protocol value)
  "Return the lower-case scheme VALUE starts with, or #f.

The answer is the text before the first colon when that text is a URL scheme and
is one of `url-schemes'.  A string with no colon, or with a scheme this browser
does not recognize, is #f: `codeberg.org/x' is a host-shaped URL, not a scheme,
and `magnet:?xt=...' names the known `magnet' scheme.

@example
(url-string-with-protocol \"HTTPS://example.org/\")
@result{} \"https\"
@end example"
  (and (string? value)
    (let ((colon (string-index value #\:)))
      (and colon
        (> colon 0)
        (let ((candidate (string-downcase (substring value 0 colon))))
          (and (string-every (lambda (character)
                               (or (char-alphabetic? character)
                                 (char-numeric? character)
                                 (memv character '(#\+ #\- #\.))))
                             candidate)
            (member candidate %url-schemes)
            candidate))))))

;; Whether VALUE is host-shaped: a dot, no whitespace, and not starting or
;; ending with a dot.  This is the one heuristic beside the scheme list; it is
;; what lets a person type `codeberg.org/x' without a prefix and still searches
;; for a sentence.
(define (host-shaped? value)
  (and (string? value)
    (> (string-length value) 0)
    (not (string-any char-whitespace? value))
    (string-contains value ".")
    (not (char=? (string-ref value 0) #\.))
    (not (char=? (string-ref value (- (string-length value) 1)) #\.))))

;; A host with a port but no dot (`localhost:8080/x') is URL-shaped too: the
;; colon is followed by digits and then the end or a slash.  `mailto:' and
;; `magnet:' never reach this because the scheme list answers first.
(define (host-with-port? value)
  (and (string? value)
    (not (string-any char-whitespace? value))
    (let* ((colon (string-index value #\:))
           (slash (and colon (string-index value #\/ (+ colon 1))))
           (port (and colon
                   (substring value (+ colon 1) (or slash (string-length value))))))
      (and colon
        (> colon 0)
        (not (string-null? port))
        (string-every char-numeric? port)))))

(define (absolute-url? value)
  "Answer whether VALUE is a URL rather than text to search for.

It is true when VALUE names one of `url-schemes' or is host-shaped
(`codeberg.org/x').  A sentence with spaces, a bare word and an empty string are
false, which is what sends them to the search template.

@example
(absolute-url? \"mailto:someone@example.org\")
@result{} #t
(absolute-url? \"guile scheme\")
@result{} #f
@end example"
  (and (or (url-string-with-protocol value)
         (host-shaped? value)
         (host-with-port? value))
    #t))

;; Percent-encode QUERY as UTF-8, leaving only RFC 3986's unreserved bytes.  The
;; search template is a data choice, but encoding is not: a space is `%20', not
;; a `+' that a different search engine would read differently.
(define (percent-encode value)
  (let ((bytes (string->utf8 value)))
    (let loop ((index 0) (out '()))
      (if (= index (bytevector-length bytes))
        (apply string-append (reverse out))
        (let* ((byte (bytevector-u8-ref bytes index))
               (plain? (or (and (>= byte 48) (<= byte 57))
                         (and (>= byte 65) (<= byte 90))
                         (and (>= byte 97) (<= byte 122))
                         (memv byte '(45 46 95 126)))))
          (loop (+ index 1)
                (cons (if plain?
                        (string (integer->char byte))
                        (let ((hex (string-upcase (number->string byte 16))))
                          (string-append "%"
                                         (if (= (string-length hex) 1)
                                           (string-append "0" hex)
                                           hex))))
                      out)))))))

;; The search endpoint.  One prefix because a command is not the place to choose
;; a search engine; a settings file can replace it in M3.
(define %search-prefix
  "https://duckduckgo.com/?q=")

(define (search-url query)
  "Return the search URL for QUERY, or #f when QUERY is empty or whitespace.

The endpoint is `https://duckduckgo.com/?q=' and QUERY is UTF-8
percent-encoded.  A blank query has no search to make and answers #f rather than
a page of nothing.

@example
(search-url \"guile scheme\")
@result{} \"https://duckduckgo.com/?q=guile%20scheme\"
@end example"
  (unless (string? query)
    (scm-error 'lenkesamler-error 'search-url
               "a search query is a string, not ~s" (list query) #f))
  (let ((trimmed (string-trim-both query)))
    (and (not (string-null? trimmed))
      (string-append %search-prefix (percent-encode trimmed)))))

(define (url-or-search value)
  "Return the URL to open for VALUE: VALUE itself when it is a URL, otherwise
the `search-url' of it.

A blank VALUE is refused: a command that opened an empty page would be a command
that did nothing and said it had.

@example
(url-or-search \"codeberg.org/x\")
@result{} \"codeberg.org/x\"
(url-or-search \"guile scheme\")
@result{} \"https://duckduckgo.com/?q=guile%20scheme\"
@end example"
  (unless (string? value)
    (scm-error 'lenkesamler-error 'url-or-search
               "a location is a string, not ~s" (list value) #f))
  (let ((trimmed (string-trim-both value)))
    (if (absolute-url? trimmed)
      trimmed
      (or (search-url trimmed)
        (scm-error 'lenkesamler-error 'url-or-search
                   "there is nothing to open in ~s" (list value) #f)))))

;; ====== The sibling, and the one shape anansi stores ======
;;
;; M4-01 pins lenkesamler and M4-05/M4-06 consume its bookmark model, its
;; renderers and its importers.  The core's own representation is the DSL itself
;; -- `(dir "Name" child ...)' and `(url "link" #:name "..." #:added "..." #:tags
;; (tag ...))' -- because that is the form Section 4.5 calls canonical: a datum
;; that reads, writes and diffs, and that lenkesamler already parses.
;;
;; When the pinned sibling is on the load path every one of these procedures
;; delegates to it, so the browser's bookmarks file and `lenkesamler --file ours'
;; cannot disagree by construction.  Without a checkout the writer below is the
;; documented format in code, and the importer and the non-Scheme renderers
;; refuse by name rather than inventing a dialect: that is a capability this
;; image does not have, not a file it may write.

(define %lenkesamler-prelude
  (false-if-exception (resolve-interface '(lenkesamler prelude))))

(define %lenkesamler-scheme
  (false-if-exception (resolve-interface '(lenkesamler renderer scheme))))

(define %lenkesamler-importer
  (false-if-exception (resolve-interface '(lenkesamler importer))))

(define %lenkesamler-main
  (false-if-exception (resolve-interface '(lenkesamler main))))

(define (lenkesamler-available?)
  "Return @code{#t} when this image loaded lenkesamler's bookmark modules.

A run without the pinned sibling can still write a bookmarks file -- the format
is small and this module knows it -- but it cannot import another browser's
export or render every output mode, and it says so by name instead of guessing.

@example
(lenkesamler-available?)
@result{} #t
@end example"
  (and %lenkesamler-prelude %lenkesamler-scheme %lenkesamler-importer
    %lenkesamler-main
    #t))

;; A sibling procedure, asked for by name.
;;
;; `module-ref' is not enough for lenkesamler's prelude: its record predicates
;; and accessors come from `(srfi srfi-9)', which Guile implements with
;; `define-inlinable', so the module's variable holds a syntax transformer and the
;; procedure is what that transformer expands to.  `(@@ module name)' is the
;; expansion, and the answer is cached: a lookup happens once per name, not once
;; per bookmark.
(define %sibling-procedures (make-hash-table))

(define (prelude-ref name)
  (sibling-ref %lenkesamler-prelude '(lenkesamler prelude) name))

(define (scheme-ref name)
  (sibling-ref %lenkesamler-scheme '(lenkesamler renderer scheme) name))

(define (importer-ref name)
  (sibling-ref %lenkesamler-importer '(lenkesamler importer) name))

(define (main-ref name)
  (sibling-ref %lenkesamler-main '(lenkesamler main) name))

(define (sibling-ref module-interface module-name name)
  (let ((key (cons module-name name)))
    (or (hash-ref %sibling-procedures key)
      (let ((value (and module-interface
                     (false-if-exception
                      (eval `(@@ ,module-name ,name) (current-module))))))
        (when value
          (hash-set! %sibling-procedures key value))
        value))))

(define (refuse procedure message . arguments)
  (apply scm-error 'lenkesamler-error procedure message arguments (list #f)))

;; ------ The datum ------

(define (dir-datum? value)
  (and (pair? value)
    (eq? (car value) 'dir)
    (pair? (cdr value))
    (string? (cadr value))))

(define (url-datum? value)
  (and (pair? value)
    (eq? (car value) 'url)
    (pair? (cdr value))
    (string? (cadr value))))

(define (validate-datum procedure value)
  (cond
    [(dir-datum? value)
     (for-each (lambda (child) (validate-datum procedure child)) (cddr value))]
    [(url-datum? value)
     ;; The tail is the keyword arguments `url' understands, and the three names
     ;; are the ones the file format has: a fourth would be an anansi-only key,
     ;; which Section 18's rule 4 refuses.
     (let loop ((rest (cddr value)))
       (unless (null? rest)
         (unless (and (keyword? (car rest)) (pair? (cdr rest)))
           (refuse procedure
                   "a bookmark's url form takes #:name, #:added or #:tags and a value, not ~s"
                   rest))
         (unless (memq (car rest) '(#:name #:added #:tags))
           (refuse procedure
                   (string-append "the bookmark key ~s is not lenkesamler's; "
                                  "the keys are #:name, #:added and #:tags")
                   (car rest)))
         (loop (cddr rest))))]
    [else
      (refuse procedure
              "a bookmark is (dir \"name\" ...) or (url \"link\" ...), not ~s"
              value)])
  value)

(define (bookmark-datum? value)
  "Return @code{#t} when @var{value} is a bookmark in lenkesamler's DSL.

A bookmark is a folder, @code{(dir \"Name\" child ...)}, or a link,
@code{(url \"link\" #:name \"...\" #:added \"...\" #:tags (tag ...))}.  The
question is asked of a value the core built or read, and the three keyword names
are the whole vocabulary: an anansi-only key would make the file no longer
lenkesamler's (Section 18, rule 4)."
  (and (or (dir-datum? value) (url-datum? value))
    (false-if-exception (validate-datum 'bookmark-datum? value))
    #t))

;; ------ Our datum to the sibling's records, and back ------

(define (datum->record value)
  (cond
    [(dir-datum? value)
     (apply (prelude-ref 'dir)
            (cadr value)
            (map datum->record (cddr value)))]
    [(url-datum? value)
     (apply (prelude-ref 'url)
            (cadr value)
            (cddr value))]
    [else (refuse 'datum->record "not a bookmark datum: ~s" value)]))

(define (record->datum record)
  (cond
    [((prelude-ref 'dir-record?) record)
     (cons* 'dir
            ((prelude-ref 'dir-name) record)
            (map record->datum
                 ((prelude-ref 'dir-items) record)))]
    [((prelude-ref 'url-record?) record)
     (let* ((link ((prelude-ref 'url-link) record))
            (name ((prelude-ref 'url-name) record))
            (added ((prelude-ref 'url-added) record))
            (tags ((prelude-ref 'url-tags) record)))
       (append
        (list 'url link)
        (if (equal? name link) '() (list #:name name))
        (if added (list #:added added) '())
        (if (list? tags) (list #:tags tags) '())))]
    [else (refuse 'record->datum "not a lenkesamler bookmark record: ~s" record)]))

;; ------ Writing the file ------

;; A value as the Scheme source that reads back as the value: `write', not
;; `display', so a quote, a backslash or a character outside ASCII survives.
(define (quoted value)
  (call-with-output-string (lambda (port) (write value port))))

(define (fallback-url-source datum)
  (let* ((link (cadr datum))
         (rest (cddr datum))
         (name (get-keyword #:name rest link))
         (added (get-keyword #:added rest #f))
         (tags (get-keyword #:tags rest #f)))
    (string-append "(url "
                   (quoted link)
                   (if (equal? name link) "" (format #f " #:name ~a" (quoted name)))
                   (if added (format #f " #:added ~a" (quoted added)) "")
                   (if (list? tags) (format #f " #:tags '~a" (quoted tags)) "")
                   ")")))

(define (get-keyword key rest default)
  (let ((entry (memq key rest)))
    (if entry (cadr entry) default)))

(define (fallback-source-of datum indent)
  (cond
    [(dir-datum? datum)
     (let* ((children (cddr datum))
            (child-indent (+ indent 5)))
       (string-append "(dir "
                      (quoted (cadr datum))
                      (if (null? children)
                        ""
                        (string-append
                         "\n"
                         (string-join
                          (map (lambda (child)
                                 (string-append
                                  (make-string child-indent #\space)
                                  (fallback-source-of child child-indent)))
                               children)
                          "\n")))
                      ")"))]
    [(url-datum? datum) (fallback-url-source datum)]
    [else (refuse 'bookmarks-source "not a bookmark: ~s" datum)]))

(define (fallback-bookmarks-source bookmarks)
  (string-append
   ";;; Lenkesamler bookmarks.\n"
   "\n"
   ";; Written by lenkesamler: a bookmarks file, to be edited by hand.\n"
   "\n"
   "(define-module (lenkesamler bookmarks)\n"
   "  #:declarative? #t\n"
   "  #:use-module (lenkesamler prelude))\n"
   "\n"
   "(define lenkesamler-bookmarks\n"
   "  (list"
   (string-join (map (lambda (item)
                       (string-append "\n   "
                                      (fallback-source-of item 3)))
                     bookmarks)
                "")
   "))\n"))

(define* (bookmarks-source bookmarks #:key (sibling? #t))
  "Return @var{bookmarks} as the source text of a lenkesamler bookmarks file.

@var{bookmarks} is a list of bookmark data -- @code{(dir ...)} and
@code{(url ...)} forms -- in the order the file holds them.  The answer is the
module a bookmarks file is: a @code{define-module} that imports the prelude and
a @code{lenkesamler-bookmarks} list.  When the pinned sibling is on the load path
the sibling's own Scheme renderer writes it, so the two cannot drift; otherwise
this module writes the same format, and a test compares the two.  @var{sibling?}
exists for that comparison -- a test asks for the fallback in the same image --
and a caller never passes @code{#f} for any other reason.

@example
(bookmarks-source (list (list 'url \"https://example.org/\" #:name \"Example\")))
@result{} \";;; Lenkesamler bookmarks.\\n...\"
@end example"
  (for-each (lambda (bookmark) (validate-datum 'bookmarks-source bookmark))
            bookmarks)
  (if (and sibling? %lenkesamler-scheme)
    ((scheme-ref 'scheme-bookmark-renderer)
     (map datum->record bookmarks))
    (fallback-bookmarks-source bookmarks)))

(define (bookmarks-of-import-text text)
  "Return the bookmarks a browser's exported file @var{text} holds.

The reader is lenkesamler's, chosen by the file's own content -- HTML for a
browser export, JSON for this project's own dump -- so the answer is the sibling's
records converted to the datum anansi stores.  Without the pinned sibling there is
no importer in this image, and the refusal names that rather than returning an
empty file that would look like a successful import of nothing.

@example
(length (bookmarks-of-import-text \"<!DOCTYPE NETSCAPE-Bookmark-file-1>...\"))
@result{} 1
@end example"
  (unless %lenkesamler-importer
    (refuse 'bookmarks-of-import-text
            (string-append "no lenkesamler importer is on the load path, so there is "
                           "nothing to import with; run `maak siblings-fetch`")))
  (map record->datum
       ((importer-ref 'bookmarks-of-import-text) text)))

(define (render-bookmarks-text bookmarks mode)
  "Return @var{bookmarks} rendered as @var{mode} names, as one document.

@var{mode} is one of lenkesamler's: @code{scheme}, @code{html} or
@code{netscape}, @code{xbel}, @code{org}, @code{markdown}, @code{csv} or
@code{json}.  The renderer is the sibling's, so an export and
@code{lenkesamler --mode <mode>} are the same bytes; without the pinned sibling
only @code{scheme} is available here, and every other mode refuses by name.

@example
(string-prefix? \";;; Lenkesamler\" (render-bookmarks-text '() 'scheme))
@result{} #t
@end example"
  (case mode
    [(scheme scm) (bookmarks-source bookmarks)]
    [(html netscape browser web xbel org markdown md commonmark csv json)
     (unless %lenkesamler-main
       (refuse 'render-bookmarks-text
               (string-append "rendering ~s needs the pinned lenkesamler on the load path; "
                              "run `maak siblings-fetch`")
               mode))
     ;; `html` is this browser's name for what lenkesamler calls the browser's
     ;; own format, `netscape`; the mapping is here so a user asks for HTML and
     ;; the sibling still receives the mode it knows.
     ((main-ref 'render-bookmarks)
      (map datum->record bookmarks)
      (if (eq? mode 'html) 'netscape mode))]
    [else
      (refuse 'render-bookmarks-text
              (string-append "~s is not an output mode; the modes are scheme, html, xbel, "
                             "org, markdown, csv and json")
              mode)]))
