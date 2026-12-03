;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Everything here is a helper two or more modules need.  A helper only one
;;; module needs lives in that module, and a helper the standard library
;;; already has is not written here: (srfi srfi-13) is the string library,
;;; (srfi srfi-1) the list library, and (web uri) the parser for URLs.
;;;
;;; The two functions that touch the file system -- `read-file-string' and
;;; `write-file-string' -- fail closed: a file that cannot be read is an
;;; error, never an empty string, because an empty page is a page the browser
;;; would draw, and the person would then be reading nothing instead of
;;; knowing that nothing was read.

;;; Code:

(define-module (navigisto util)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (string-empty?
            string-contains?
            string-join-lines
            string-split-lines
            string-replace-all
            string-starts-with?
            string-ends-with?
            truncate-string
            pad-string
            alist-ref
            alist-set
            json-object?
            home-directory
            config-directory
            cache-directory
            ensure-directory
            make-temporary-directory
            file-readable?
            read-file-string
            write-file-string
            resolve-url
            url-scheme
            url-host
            url-path
            url-authority-start
            url-authority-end
            url-without-fragment
            url-fragment
            describe-condition
            describe-error))

(define (string-empty? text)
  "Return #t when TEXT is the empty string."
  (string=? text ""))

(define (string-contains? text needle)
  "Return #t when TEXT has NEEDLE in it.

(srfi srfi-13)'s `string-contains' answers with an index or #f, which is a
position to a reader who asked for a fact."
  (and (string? needle)
    (not (eq? #f (string-contains text needle)))))

(define (string-join-lines lines)
  "Return LINES joined by a newline, one line per element."
  (string-join lines "\n"))

(define (string-split-lines text)
  "Split TEXT at its newlines, keeping the empty lines between them.

A page whose last line is empty has a line there, and a renderer that
dropped it would draw a document one line shorter than the text."
  (string-split text #\newline))

(define (string-starts-with? text prefix)
  "Return #t when TEXT begins with PREFIX."
  (and (>= (string-length text) (string-length prefix))
    (string=? (substring text 0 (string-length prefix)) prefix)))

(define (string-ends-with? text suffix)
  "Return #t when TEXT ends with SUFFIX."
  (and (>= (string-length text) (string-length suffix))
    (string=? (substring text (- (string-length text)
                                 (string-length suffix)))
              suffix)))

(define (string-replace-all text from to)
  "Return TEXT with every occurrence of FROM replaced by TO.

FROM is quoted before it is used as a pattern, so a full stop in it matches
a full stop rather than any character."
  (if (string-empty? from)
    text
    (regexp-substitute/global #f (regexp-quote from) text 'pre to 'post)))

(define (truncate-string text width)
  "Return TEXT cut to WIDTH columns."
  (if (> (string-length text) width)
    (substring text 0 width)
    text))

(define (pad-string text width)
  "Return TEXT cut to WIDTH columns and padded with spaces to WIDTH.

A terminal column is not a character: the wide characters of the East
Asian widths take two, and this counts them as one.

shortcut: narrow terminals and text in those scripts, redraw through
(ice-9 unicode) when a page needs it."
  (let ((length (string-length text)))
    (cond ((> length width) (substring text 0 width))
          ((= length width) text)
          (else (string-append text (make-string (- width length) #\space))))))

(define (alist-ref alist key default)
  "Return the value KEY names in ALIST, or DEFAULT.

Keys are compared with `equal?', so a symbol and a string of the same
spelling are different keys: an object read from JSON has symbol keys, and a
caller that wrote a string key reads a value that is not there."
  (let ((pair (assoc key alist)))
    (if pair (cdr pair) default)))

(define (alist-set alist key value)
  "Return ALIST with KEY bound to VALUE, the pair replaced or added.

The result is a new alist: a configuration handed to a procedure is a value,
and a procedure that changed it would be changing its caller's."
  (cons (cons key value)
        (filter (lambda (pair) (not (equal? (car pair) key))) alist)))

(define (json-object? value)
  "Return #t when VALUE is a JSON object, which is an alist of pairs.

Arrays are vectors, so an empty vector is an empty array and an empty list
is an empty object: the two are never the same value."
  (and (list? value) (every pair? value)))

(define (home-directory)
  "Return the home directory, or the current one when there is none.

A program started by a service manager has no HOME, and a browser that
answered with an empty path would write its settings into the root."
  (or (getenv "HOME") (getcwd)))

(define (config-directory)
  "Return the directory the browser reads its settings from."
  (let ((xdg (getenv "XDG_CONFIG_HOME")))
    (if (and xdg (not (string-empty? xdg)))
      (string-append xdg "/navigisto")
      (string-append (home-directory) "/.config/navigisto"))))

(define (cache-directory)
  "Return the directory the browser keeps a disposable copy of itself in.

It holds the engine's own user data directory: a browser profile is a cache
rather than a document, so deleting it loses nothing a person wrote."
  (let ((xdg (getenv "XDG_CACHE_HOME")))
    (if (and xdg (not (string-empty? xdg)))
      (string-append xdg "/navigisto")
      (string-append (home-directory) "/.cache/navigisto"))))

(define (ensure-directory path)
  "Create PATH and every directory above it, and return PATH."
  (define (missing? tail)
    (not (or (string-empty? tail) (file-exists? tail))))
  (let ((absolute? (string-starts-with? path "/")))
    (let loop ((parts (string-split path #\/)) (built (if absolute? "/" "")))
      (if (null? parts)
        path
        (let* ((part (car parts))
               (next (if (string-empty? built)
                       part
                       (if (string=? built "/")
                         (string-append "/" part)
                         (string-append built "/" part)))))
          (if (string-empty? part)
            (loop (cdr parts) built)
            (begin
              (when (missing? next) (mkdir next))
              (loop (cdr parts) next))))))))

(define (make-temporary-directory prefix)
  "Create and return a fresh directory whose name begins with PREFIX.

It is made inside the cache directory rather than /tmp, because a browser
profile is large and /tmp is a memory file system on the machines that
mount it as one."
  (let ((parent (string-append (cache-directory) "/tmp")))
    (ensure-directory parent)
    (let loop ((attempt 0))
      (let ((name (string-append parent "/" prefix "-"
                                 (number->string (getpid)) "-"
                                 (number->string (cdr (gettimeofday)))
                                 "-" (number->string attempt))))
        (cond ((file-exists? name) (loop (+ attempt 1)))
              (else (mkdir name) name))))))

(define (file-readable? path)
  "Return #t when PATH is an existing regular file that can be read."
  (and (file-exists? path)
    (eq? 'regular (stat:type (stat path)))
    (access? path R_OK)))

(define (read-file-string path)
  "Return the whole of PATH, and raise an error when it cannot be read."
  (unless (file-readable? path)
    (error "navigisto: no readable file" path))
  (call-with-input-file path get-string-all))

(define (write-file-string path text)
  "Write TEXT to PATH, creating the file when it is not there."
  (call-with-output-file path
                         (lambda (port) (display text port))
                         #:encoding "UTF-8"))

;;; ---- URLs -------------------------------------------------------------------
;;;
;;; The engine answers with the URL it is on and the page it holds, and the two
;;; are joined here: a link in a page is usually relative, and the place it
;;; points at is that page's own.  The joining is done over strings rather
;;; than with (web uri)'s record, because a fragment, a query and a
;;; scheme-less link each follow a rule of their own and all three are short.

(define (url-scheme url)
  "Return the scheme of URL in lower case, or #f when it has none.

A scheme is a letter followed by letters, digits, `+', `-' or `.', and a
colon; `/tmp/page.html' has none, and the browser only ever joins URLs it
was handed rather than paths."
  (let ((colon (string-index url #\:)))
    (and colon
      (> colon 0)
      (let ((head (substring url 0 colon)))
        (and (char-alphabetic? (string-ref head 0))
          (every (lambda (ch)
                   (or (char-alphabetic? ch)
                     (char-numeric? ch)
                     (memv ch '(#\+ #\- #\.))))
                 (string->list head))
          (string-downcase head))))))

(define (url-without-fragment url)
  "Return URL with its fragment removed."
  (let ((hash (string-index url #\#)))
    (if hash (substring url 0 hash) url)))

(define (url-fragment url)
  "Return the fragment of URL without its `#', or #f when it has none."
  (let ((hash (string-index url #\#)))
    (and hash (substring url (+ hash 1) (string-length url)))))

(define (url-authority-start url)
  "Return the index just after the `//' that begins URL's authority, or #f.

The `//' is looked for only where an authority can begin -- after the
scheme's colon, or at the start of a scheme-less URL -- so a double slash
inside a path is a path and not a host."
  (let* ((scheme (url-scheme url))
         (base (if scheme (+ (string-length scheme) 1) 0)))
    (and (>= (string-length url) (+ base 2))
      (string=? (substring url base (+ base 2)) "//")
      (+ base 2))))

(define (url-authority-end url)
  "Return the index where the authority of URL ends, or #f when it has none."
  (let ((start (url-authority-start url)))
    (and start
      (let ((slash (string-index (substring url start) #\/)))
        (if slash (+ start slash) (string-length url))))))

(define (url-host url)
  "Return the authority of URL, with any user and port, or #f."
  (let ((start (url-authority-start url))
        (end (url-authority-end url)))
    (and start end (substring url start end))))

(define (url-path url)
  "Return the path of URL, with any query and fragment, or the empty string."
  (let ((end (url-authority-end url)))
    (substring url (or end 0) (string-length url))))

(define (resolve-url base href)
  "Return HREF read against BASE, the page the link was found in.

The rules are RFC 3986 section 5.2 without the network parts a browser
never needs: a link with a scheme is its own, a link starting with `//'
borrows the scheme, one starting with `/` borrows scheme and authority,
one starting with `?' or `#' keeps the part before it, and anything else is
relative to the directory of BASE.  A fragment-only link keeps the page it
is in, which is what a table of contents in one page needs."
  (cond ((string-empty? href) (url-without-fragment base))
        ((url-scheme href) href)
        ((string-starts-with? href "//")
         (string-append (or (url-scheme base) "") ":" href))
        ((string-starts-with? href "#")
         (string-append (url-without-fragment base) href))
        ((string-starts-with? href "?")
         (let ((page (url-without-fragment base)))
           (let ((question (string-index page #\?)))
             (string-append (if question (substring page 0 question) page)
                            href))))
        ((string-starts-with? href "/")
         ;; The authority is kept as it was written and not as it parsed: a
         ;; `file:///tmp/page.html' has an authority that is empty, and a
         ;; join that wrote the empty authority back as a host would read
         ;; `/tmp/second.html' as a page called `tmp/second.html'.
         (let ((host (url-host base)))
           (string-append (if (url-scheme base)
                            (string-append (url-scheme base) ":")
                            "")
                          (if (url-scheme base) "//" "")
                          (if (and host (not (string-empty? host))) host "")
                          href)))
        (else
          (let* ((page (url-without-fragment base))
                 (cut (or (string-index page #\?) (string-length page)))
                 (head (substring page 0 cut))
                 (slash (string-index-right head #\/)))
            (string-append (if slash (substring head 0 (+ slash 1)) page)
                           href)))))

(define (describe-condition key args)
  "Return one line saying what a caught condition KEY with ARGS was.

A program that reported a failure by printing a backtrace would leave the
person at the browser with nothing to act on, so every message the browser
shows is one line and names the program, path or message that failed.

An error raised by `error' arrives as `misc-error' with its message inside a
list, and a person reading the echo area wants the message and not the name
of the procedure that carried it: so a message inside something is a message."
  (let* ((first (and (pair? args) (car args)))
         (nested (and (pair? first) (string? (car first)) (car first)))
         (message (if (string? first) first nested))
         (detail (and (pair? args) (pair? (cdr args)) (cadr args))))
    (cond ((and message detail)
           (format #f "~a: ~a (~s)" key message detail))
          (message (format #f "~a: ~a" key message))
          (detail (format #f "~a (~s)" key detail))
          (else (format #f "~a" key)))))

(define (describe-error key args)
  "Return one line saying what an error KEY with ARGS was, as it was raised.

An error says its message and its irritants, and the shape they arrive in
depends on how it was raised: `(error \"no page named ~a\" name)' arrives as
a format string and its arguments, and an error raised by the evaluator
arrives as the procedure, the message and the irritants.  Both are read here,
so that every failure of the browser is one sentence a person can act on and
not a backtrace they cannot."
  (define (formatted template irritants)
    (catch #t
           (lambda ()
             (let ((written (if (list? irritants)
                              (apply format #f template irritants)
                              (format #f template))))
               (if (string? written) written template)))
           (lambda (failed . rest) template)))
  (cond ((and (pair? args) (string? (car args)))
         (formatted (car args) (cdr args)))
        ((and (pair? args) (pair? (cdr args)) (string? (cadr args)))
         (formatted (cadr args) (and (pair? (cddr args)) (caddr args))))
        (else (describe-condition key args))))
