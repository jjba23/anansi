;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; URL-versus-search for the prompt commands (README.md, the trees; task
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
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 format)
  #:use-module (web client)
  #:use-module (web response)
  #:use-module (web uri)
  #:export (url-schemes
            url-string-with-protocol
            absolute-url?
            search-url
            search-url-with
            search-url-template
            url-or-search
            url-or-search-with
            lenkesamler-available?
            bookmark-datum?
            bookmarks-source
            bookmarks-of-import-text
            render-bookmarks-text
            link-addresses
            check-links))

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

(define (search-url-with prefix query)
  "Return the search URL for QUERY under PREFIX, or #f when QUERY is empty.

PREFIX is the search engine's own endpoint up to the query --
@code{https://duckduckgo.com/?q=} for the default -- and QUERY is UTF-8
percent-encoded, because encoding is not a per-engine choice: a space is
@code{%20}, not a @code{+} a different engine would read differently.  A prefix
that is not a non-empty string is refused by name; a blank query has no search to
make and answers #f, which is what `search-url' answers too.

@example
(search-url-with \"https://en.wikipedia.org/w/index.php?search=\" \"guile scheme\")
@result{} \"https://en.wikipedia.org/w/index.php?search=guile%20scheme\"
@end example"
  (unless (and (string? prefix) (not (string-null? prefix)))
    (scm-error 'lenkesamler-error 'search-url-with
               "a search prefix is a non-empty string, not ~s" (list prefix) #f))
  (unless (string? query)
    (scm-error 'lenkesamler-error 'search-url-with
               "a search query is a string, not ~s" (list query) #f))
  (let ((trimmed (string-trim-both query)))
    (and (not (string-null? trimmed))
      (string-append prefix (percent-encode trimmed)))))

(define (replace-search-placeholders template replacement)
  (let loop ((rest template) (out '()))
    (let ((at (string-contains rest "%s")))
      (if at
        (loop (substring rest (+ at 2))
              (cons replacement (cons (substring rest 0 at) out)))
        (apply string-append (reverse (cons rest out)))))))

(define (search-url-template template query)
  "Return the search URL for QUERY in TEMPLATE, or #f when QUERY is empty.

TEMPLATE is an http or https URL with @code{%s} where the query goes, such as
@code{https://kagi.com/search?q=%s} or
@code{https://search.example/find?q=%s&lang=en}.  QUERY is UTF-8
percent-encoded and replaces every @code{%s}.  A template that is not an http or
https URL or holds no @code{%s}, and a query that is not a string, are refused
by name; a blank query has no search to make and answers #f, as
`search-url-with' does.

@example
(search-url-template \"https://kagi.com/search?q=%s\" \"guile scheme\")
@result{} \"https://kagi.com/search?q=guile%20scheme\"
@end example"
  (unless (and (string? template)
            (not (string-null? template))
            (string-contains template "%s")
            (or (string-prefix? "https://" template)
              (string-prefix? "http://" template)))
    (scm-error 'lenkesamler-error 'search-url-template
               "a search template is an http or https URL with %s in it, not ~s"
               (list template) #f))
  (unless (string? query)
    (scm-error 'lenkesamler-error 'search-url-template
               "a search query is a string, not ~s" (list query) #f))
  (let ((trimmed (string-trim-both query)))
    (and (not (string-null? trimmed))
      (replace-search-placeholders template (percent-encode trimmed)))))

(define (url-or-search-with prefix value)
  "Return the URL to open for VALUE under the search PREFIX.

VALUE itself when it is a URL, otherwise the `search-url-with' of it.  A blank
VALUE answers @code{#f}, as `search-url-with' does: there is no page to open and no
search to make, and the caller decides whether that is a refusal.

@example
(url-or-search-with \"https://kagi.com/search?q=\" \"guile scheme\")
@result{} \"https://kagi.com/search?q=guile%20scheme\"
@end example"
  (unless (string? value)
    (scm-error 'lenkesamler-error 'url-or-search-with
               "a location is a string, not ~s" (list value) #f))
  (let ((trimmed (string-trim-both value)))
    (if (string-null? trimmed)
      #f
      (if (absolute-url? trimmed)
        trimmed
        (search-url-with prefix trimmed)))))

(define (search-url query)
  "Return the search URL for QUERY, or #f when QUERY is empty or whitespace.

The endpoint is `https://duckduckgo.com/?q=' and QUERY is UTF-8
percent-encoded.  A blank query has no search to make and answers #f rather than
a page of nothing.

@example
(search-url \"guile scheme\")
@result{} \"https://duckduckgo.com/?q=guile%20scheme\"
@end example"
  (search-url-with %search-prefix query))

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
  (or (url-or-search-with %search-prefix value)
    (scm-error 'lenkesamler-error 'url-or-search
               "there is nothing to open in ~s" (list value) #f)))

;; ====== The sibling, and the one shape anansi stores ======
;;
;; M4-01 pins lenkesamler and M4-05/M4-06 consume its bookmark model, its
;; renderers and its importers.  The core's own representation is the DSL itself
;; -- `(dir "Name" child ...)' and `(url "link" #:name "..." #:added "..." #:tags
;; (tag ...))' -- because that is the form the trees call canonical: a datum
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

(define %lenkesamler-checker
  (false-if-exception (resolve-interface '(lenkesamler checker))))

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
     ;; which the sibling rules' rule 4 refuses.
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
lenkesamler's (the sibling rules, rule 4)."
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

;; ====== Checking the links a bookmark tree holds ======
;;
;; M4-07 asks the browser's bookmarks where they lead now, through the pinned
;; sibling's checker.  The checker owns what each answer means; this wrapper owns
;; the two things the browser adds to it: the addresses come from *our* datum,
;; and the probe goes through this process's own HTTP client with its
;; content type kept -- a 200 that is not a page (a PDF, an archive, a bytes
;; response) is "not a page", which is a different finding from "gone" and the
;; one a person wants when a bookmark stopped being a bookmark.
;;
;; A `mailto:' or `magnet:' address is skipped by the checker before any request,
;; so a bookmarks file with one never fails a check; that rule is the sibling's
;; and this wrapper does not restate it.

;; The addresses a bookmark datum holds, in file order, each once.  A folder is
;; walked; a link is handed over as `url-string-with-protocol' spells it, which
;; is how the checker knows `codeberg.org/x' is a page.
(define (link-addresses bookmarks)
  "Return the addresses @var{bookmarks} holds, in file order, without repeats.

@var{bookmarks} is a list of bookmark datum -- @code{(dir ...)} and
@code{(url ...)} forms -- and the answer is what a link check asks a server
about.  A link written without a scheme is handed over as an https address,
which is the same rule the file's author meant; a folder is walked.

@example
(link-addresses (list (list 'url \"codeberg.org/x\")))
@result{} (\"https://codeberg.org/x\")
@end example"
  (delete-duplicates
   (append-map
    (lambda (bookmark)
      (cond
        [(dir-datum? bookmark) (link-addresses (cddr bookmark))]
        [(url-datum? bookmark)
         (let ((link (cadr bookmark)))
           (list (if (url-string-with-protocol link)
                   link
                   (string-append "https://" link))))]
        [else '()]))
    bookmarks)
   string=?))

;; A response's content type, lower-cased and without its parameters, or #f.
(define (document-type headers)
  (let* ((type (assq-ref headers 'content-type))
         (semicolon (and (string? type) (string-index type #\;))))
    (and (string? type)
      (string-downcase
       (string-trim (if semicolon (substring type 0 semicolon) type))))))

(define %page-types
  '("text/html" "application/xhtml+xml"))

;; Whether TYPE -- a Content-Type header, parameters and all -- names a document
;; a person reads.  `#f' is "the server did not say", which is not evidence that
;; the answer is not a page, so it stays a page.
(define (page-type? type)
  (and (string? type)
    (member (string-downcase
             (string-trim (car (string-split type #\;))))
            %page-types)))

;; A HEAD request is what the sibling uses; a server that does not know it (405,
;; 501) is asked for the page itself, exactly as the checker does.  The answer is
;; `(CODE . LOCATION)' and the content type is kept in CONTENT-TYPES, because the
;; checker's answer does not carry it.
(define (http-answer url)
  (define headers '((user-agent . "anansi")))
  (define (response-for method)
    (if (eq? method 'HEAD)
      (http-head url #:headers headers)
      (call-with-values
        (lambda () (http-get url #:headers headers #:streaming? #f))
        (lambda (response page) response))))
  (let loop ((method 'HEAD))
    (let* ((response (response-for method))
           (code (response-code response))
           (response-headers (response-headers response))
           (location (assq-ref response-headers 'location))
           (type (document-type response-headers)))
      (if (and (eq? method 'HEAD) (memv code '(405 501)))
        (loop 'GET)
        ;; An alist, because the checker wants a pair and the browser's "is it
        ;; a page?" question wants a third fact the pair cannot carry.
        (list (cons 'code code)
              (cons 'location
                    (and location
                      (if (uri? location) (uri->string location) location)))
              (cons 'type type))))))

;; The browser's status for one of the checker's readings.  The checker's own
;; statuses are `ok', `moved', `broken', `error' and `skipped'; the browser calls
;; a refusal or no answer `gone', and splits `ok' into a page and something that
;; answered but is not a document.
(define (checker-ref name)
  (sibling-ref %lenkesamler-checker '(lenkesamler checker) name))

(define (browser-status url check content-types)
  (let ((status ((checker-ref 'check-status) check))
        (type (hash-ref content-types url #f)))
    (cond
      [(eq? status 'skipped) 'skipped]
      [(eq? status 'moved) 'moved]
      [(eq? status 'broken) 'gone]
      [(eq? status 'error) 'gone]
      [(eq? status 'ok)
       (if (or (not type) (page-type? type)) 'ok 'not-a-page)]
      [else 'gone])))

(define* (check-links bookmarks
                      #:key
                      (progress (lambda (done total result) #t))
                      (probe http-answer))
  "Check every link @var{bookmarks} holds and return one reading per address.

@var{bookmarks} is the tree's datum, and the answer is a list of alists in file
order, each with:

- @code{url}, the address the server was asked about;
- @code{status}, one of @code{ok}, @code{moved}, @code{gone}, @code{not-a-page}
  or @code{skipped} (a @code{mailto:} address and anything else that is not a
  page is skipped, never a failure);
- @code{detail}, the checker's own sentence (the code, or why there was none);
- @code{moved-to}, the address a redirect leads to, or @code{#f}.

@var{probe} is the request the check makes for an address; the default is this
process's HTTP client, and a test hands over its own so a reading can be proven
without a network.  It answers an alist with @code{code}, @code{location} (where
a redirect leads, or @code{#f}) and @code{type} (the response's content type,
parameters and all, or @code{#f}).  @var{progress} is
called after each address with the count done, the count to
do and the reading just made, which is how the job child prints the progress
the host coalesces.  The probe is this process's HTTP client, so the checker
owns what an answer means and the browser owns the request.

@example
(map (lambda (check) (assoc-ref check 'status))
     (check-links (list (list 'url \"https://example.org/\"))))
@result{} (ok)
@end example"
  (unless %lenkesamler-checker
    (refuse 'check-links
            (string-append
             "checking links needs the pinned lenkesamler checker; "
             "run `maak siblings-fetch`")))
  (for-each (lambda (bookmark) (validate-datum 'check-links bookmark)) bookmarks)
  (let* ((addresses (link-addresses bookmarks))
         (total (length addresses))
         (content-types (make-hash-table))
         (done 0))
    (map (lambda (url)
           (let* ((check ((checker-ref 'check-link)
                          url
                          #:probe (lambda (address)
                                    (let* ((answer (probe address))
                                           (type (assoc-ref answer 'type)))
                                      (when type
                                        (hash-set! content-types address type))
                                      (cons (assoc-ref answer 'code)
                                            (assoc-ref answer 'location))))))
                  (result (list (cons 'url url)
                                (cons 'status (browser-status url check content-types))
                                (cons 'detail ((checker-ref 'check-detail) check))
                                (cons 'moved-to
                                      (and (eq? ((checker-ref 'check-status) check) 'moved)
                                        (let* ((detail ((checker-ref 'check-detail) check))
                                               (arrow (string-contains detail " -> ")))
                                          (and arrow
                                            (substring detail
                                                       (+ arrow 4)
                                                       (string-length detail)))))))))
             (set! done (+ done 1))
             (progress done total result)
             result))
         addresses)))
