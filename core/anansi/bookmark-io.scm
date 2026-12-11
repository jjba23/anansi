;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Bookmarks in and out: another browser's export becomes a tree, and the tree
;; becomes a document in one of seven modes (README.org, Section 4.5; task M4-06).
;;
;; Both directions go through the pinned sibling and nothing here parses HTML or
;; JSON: `bookmarks-of-import-text' chooses its reader by the file's own content --
;; a browser's HTML export, or this project's own JSON -- and
;; `render-bookmarks-text' writes each mode.  That is what makes M4-06's *done
;; when* true rather than hopeful: a Firefox export imports with its folders and
;; tags because the sibling's reader read it, and an export/import round trip is
;; byte-identical because one renderer wrote both ends.
;;
;; *Import is a merge, not a replace* (Section 4.5, rule 5's spirit applied to
;; bookmarks): a folder of a name the tree already holds is filled, and a link the
;; folder already holds is replaced by the incoming one, so importing the same file
;; twice leaves one copy of everything and importing a newer export updates the
;; links it mentions.  `bookmark-tree-merge!' is that rule and this module is the
;; two file ends of it.
;;
;; *An export is a person's browsing*, so it is written with
;; `write-atomic-file!' like every other file this tree owns: mode 0600, a
;; temporary file in the destination's directory, and a rename.  A destination that
;; already exists is replaced only once the new document is complete.
;;
;; *A missing file is a named refusal.*  An import that answered "0 imported" for
;; a path nobody could spell would be a report of success for nothing; the refusal
;; carries the bookmark layer's own key, `bookmark-error', so a command can show the
;; sentence without catching every error in the program.

(define-module (anansi bookmark-io)
  #:declarative? #t
  #:use-module (anansi bookmark)
  #:use-module (anansi file)
  #:use-module ((anansi internal lenkesamler)
                #:select (bookmarks-of-import-text render-bookmarks-text))
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:export (bookmark-export-modes
            bookmark-export-mode?
            bookmark-import-text!
            bookmark-import-file!
            bookmark-export-file))

;; The same key the bookmark tree raises: one condition kind for the whole
;; bookmark layer, so a caller that catches `bookmark-error' catches what both
;; modules refuse and nothing else.
(define (refuse procedure message . arguments)
  (apply scm-error 'bookmark-error procedure message arguments (list #f)))

;; The sentence an exception's arguments spell, in the shape the operating system
;; reports one: a message template and its arguments.
(define (exception-sentence arguments fallback)
  (or (and (>= (length arguments) 2)
        (string? (cadr arguments))
        (false-if-exception (apply format #f (cadr arguments) (cddr arguments))))
    fallback))

(define (bookmark-export-modes)
  "Return the modes a bookmark export may be written in, in a stable order.

The list is lenkesamler's own vocabulary with this browser's spelling for the
browser format, and `bookmark-export-file' is what refuses a mode that is not in
it.  @code{scheme} is the format the bookmarks file itself is written in, so an
export in @code{scheme} is a file the browser can read back
(`load-bookmarks'), and the other six are the ways out: a browser's HTML
(@code{html}), XML (@code{xbel}), a document (@code{org}, @code{markdown}), a
table (@code{csv}) and this project's JSON (@code{json}), which is the one an
export-and-import round trip is byte-identical through.

@example
(bookmark-export-modes)
@result{} (scheme html xbel org markdown csv json)
@end example"
  '(scheme html xbel org markdown csv json))

(define (bookmark-export-mode? value)
  "Return @code{#t} when @var{value} is one of `bookmark-export-modes'.

The question is asked of a symbol, which is what a prompt's text becomes after
`string->symbol', so a caller can refuse a mode by name before it asks for a
destination path.

@example
(bookmark-export-mode? 'xbel)
@result{} #t
@end example"
  (and (memq value (bookmark-export-modes)) #t))

(define (require-export-mode procedure mode)
  (unless (bookmark-export-mode? mode)
    (refuse procedure
            "~s is not an export mode; the modes are ~a"
            mode
            (string-join (map symbol->string (bookmark-export-modes)) ", ")))
  mode)

;; How many links a list of bookmark forms holds, counting a folder's children:
;; what an import reports, because "three bookmarks" is what a person counts and
;; "two folders and a link" is not what they asked.
(define (count-links forms)
  (fold (lambda (form total)
          (+ total
             (if (bookmark-folder? form)
               (count-links (bookmark-folder-children form))
               1)))
        0
        forms))

;; The whole text of the file at PATH, refused by name when it cannot be read.
(define (file-text procedure path)
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   (set-port-encoding! port "UTF-8")
                                   (get-string-all port))))
         (lambda (key . arguments)
           (refuse procedure
                   "~a cannot be read: ~a"
                   path
                   (exception-sentence arguments
                                       "the operating system refused it")))))

(define (bookmark-import-text! tree text)
  "Import @var{text}, a bookmarks file that came from another browser, into
@var{tree}, and answer the number of links it held.

The reader is lenkesamler's and it chooses by the file's own content, so a Firefox
HTML export and this project's JSON are both accepted without being asked which
they are.  Folders, dates and tags travel because the answer is the bookmark DSL
itself, and the merge is `bookmark-tree-merge!': a folder of a name the tree
already holds is filled, not duplicated.  The tree's file is written once, by the
merge, so an import is one save and not one per bookmark.  A text anansi cannot
read is refused by the wrapper, and a run without the pinned sibling has no
importer at all: both say so by name rather than importing nothing.

@example
(bookmark-import-text! tree \"<!DOCTYPE NETSCAPE-Bookmark-file-1>...\")
@result{} 1
@end example"
  (unless (string? text)
    (refuse 'bookmark-import-text!
            "an import reads a file's text, not ~s"
            text))
  (let ((imported (bookmarks-of-import-text text)))
    (bookmark-tree-merge! tree imported)
    (count-links imported)))

(define (bookmark-import-file! tree path)
  "Import the bookmarks file at @var{path} into @var{tree}, and answer the number
of links it held.

A path that is not a file is a named refusal, and so is a file that cannot be
read: an import that reported success and added nothing would be worse than one
that says the name was wrong.  Everything else is `bookmark-import-text!'s,
including the merge and the one save it ends with.

@example
(bookmark-import-file! tree \"bookmarks.html\")
@result{} 12
@end example"
  (unless (and (string? path) (not (string-null? path)))
    (refuse 'bookmark-import-file!
            "a bookmarks file's name is a non-empty string, not ~s"
            path))
  (unless (file-exists? path)
    (refuse 'bookmark-import-file!
            "there is no bookmarks file at ~a to import"
            path))
  (bookmark-import-text! tree (file-text 'bookmark-import-file! path)))

(define (bookmark-export-file tree path mode)
  "Write @var{tree} to @var{path} in @var{mode}, and answer @var{path}.

@var{mode} is one of `bookmark-export-modes'.  The document is the sibling's own
renderer, so an export is byte for byte what @code{lenkesamler --mode <mode>} writes
for the same tree, and it is written with `write-atomic-file!' -- a temporary file
in the same directory, mode 0600, renamed over the destination -- because an export
is still a person's browsing and a half-written one is a file nobody can import.
The tree itself is not changed: an export reads the tree and writes somewhere else.

@example
(bookmark-export-file tree \"bookmarks.json\" 'json)
@result{} \"bookmarks.json\"
@end example"
  (unless (bookmark-tree? tree)
    (refuse 'bookmark-export-file "a bookmark tree is expected here, not ~s" tree))
  (unless (and (string? path) (not (string-null? path)))
    (refuse 'bookmark-export-file
            "an export's destination is a non-empty path, not ~s"
            path))
  (require-export-mode 'bookmark-export-file mode)
  (write-atomic-file! path
                      (render-bookmarks-text (bookmark-tree-datum tree) mode))
  path)
