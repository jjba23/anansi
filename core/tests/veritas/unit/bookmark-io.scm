;; anansi -- bookmark import and export, spec for `(anansi bookmark-io)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M4-06's *done when* has two halves: a Firefox export imports with folders and
;; tags, and an export/import round trip is byte-identical.  The first is the
;; NETSCAPE fixture below, written the way Firefox writes it -- a `TAGS' attribute
;; and an `ADD_DATE', a folder and a link inside it.  The second is the JSON round
;; trip, which is the one mode this project both writes and reads, so a rendering
;; that lost a tag or a date would show up as a different document.
;;
;; The rest is what makes those two mean something: every mode renders a document,
;; an import merges instead of replacing (importing twice leaves one copy), a mode
;; the exporter does not have is refused by name, and the scheme export read back
;; with the sibling's own `dir' and `url' gives the same tree -- which is the same
;; claim M4-05 makes about the bookmarks file, said for a file somebody exported.
;;
;; Nothing here parses HTML or JSON: both directions are the pinned sibling's,
;; which is the point of the task.  The suites are `#:concurrent? #f' because each
;; test writes files into a directory of its own and the fixtures are read by
;; name; a fiber-suspended `catch' -- never a `dynamic-wind' -- is what removes
;; them.

(define-module (veritas unit bookmark-io)
  #:use-module (veritas veritas)
  #:use-module (anansi bookmark)
  #:use-module (anansi bookmark-io)
  #:use-module ((anansi internal lenkesamler)
                #:select (lenkesamler-available?))
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-60)
  #:export (spec))

;; ====== The fixture ======

(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

;; A directory nothing else is using, removed with everything in it afterwards.
;; A `catch' and not a `dynamic-wind': Veritas runs a suite's children as fibers,
;; and a suspended fiber would run the after-guard in the middle of the test.
(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-bookmark-io-"
                             (symbol->string (gensym "bookmark-io-"))
                             "-"
                             (number->string (getpid)))))
    (mkdir path)
    (define (cleanup)
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (let ((entry (string-append path "/" name)))
                      (when (file-exists? entry) (delete-file entry)))))
                (scandir path))
      (when (file-exists? path) (rmdir path)))
    (catch #t
           (lambda ()
             (let ((result (thunk path)))
               (cleanup)
               result))
           (lambda (key . arguments)
             (cleanup)
             (apply throw key arguments)))))

;; Firefox's export, as Firefox writes it: the doctype, a toolbar folder, a link
;; with a TAGS attribute and an ADD_DATE, and a second link outside the folder.
;; The tags are the half a naive reader drops, so they are what the test reads.
(define %firefox-export
  (string-append
   "<!DOCTYPE NETSCAPE-Bookmark-file-1>\n"
   "<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">\n"
   "<TITLE>Bookmarks</TITLE>\n"
   "<H1>Bookmarks Menu</H1>\n"
   "<DL><p>\n"
   "    <DT><H3 ADD_DATE=\"1700000000\" LAST_MODIFIED=\"0\"\n"
   "            PERSONAL_TOOLBAR_FOLDER=\"true\">Toolbar</H3>\n"
   "    <DL><p>\n"
   "        <DT><A HREF=\"https://guile.example/\" ADD_DATE=\"1700000001\"\n"
   "               TAGS=\"scheme,guile\">Guile &amp; friends</A>\n"
   "    </DL><p>\n"
   "    <DT><A HREF=\"https://other.example/\" ADD_DATE=\"1700000002\">Other</A>\n"
   "</DL>\n"))

;; A tree with a folder, a link with a date and tags, and a plain link: enough
;; shape that a renderer dropping a keyword would show up in the round trip.
(define (a-furnished-tree)
  (make-bookmark-tree
   #:datum
   (list (list 'dir
               "Lisp"
               (list 'url
                     "https://guile.example/"
                     #:name "Guile \"3\" — 日本語"
                     #:added "2026-02-11"
                     #:tags '(scheme lisp))
               (list 'dir "web" (list 'url "https://srfi.example/" #:name "SRFI")))
         (list 'url "https://example.org/" #:name "Example"))))

(define (file-text path)
  (call-with-input-file path get-string-all))

;; The sentence the `bookmark-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'bookmark-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; ====== The tests ======

(define (a-firefox-export-imports-with-folders-and-tags)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/bookmarks.scm"))
            (tree (make-bookmark-tree #:file path))
            (imported (bookmark-import-text! tree %firefox-export)))
       (assert-equal #:expect 2
         #:got imported
         #:name "the import counts the two links the export held")
       (assert-equal
         #:expect
         (list (list 'dir
                     "Toolbar"
                     (list 'url
                           "https://guile.example/"
                           #:name "Guile & friends"
                           #:added "2023-11-14"
                           #:tags '(scheme guile)))
               (list 'url "https://other.example/"
                     #:name "Other"
                     #:added "2023-11-14"))
         #:got (bookmark-tree-datum tree)
         #:name "the folder, the names, the day and the tags all arrive")
       (assert-equal #:expect '(("Toolbar" "https://guile.example/")
                                ("https://other.example/"))
         #:got (map car (bookmark-tree-links tree))
         #:name "the link sits inside the folder Firefox put it in")
       (assert-equal #:expect (bookmark-tree-datum tree)
         #:got (bookmark-tree-datum (load-bookmarks #:file path))
         #:name "and the import saved the tree, because the file is the truth")
       ;; Importing the same file again is not a way to get two copies of
       ;; everything: a folder is filled and a link is replaced.
       (bookmark-import-text! tree %firefox-export)
       (assert-equal #:expect 1
         #:got (length (bookmark-tree-folders tree))
         #:name "a second import of the same file makes no second folder")
       (assert-equal #:expect 2
         #:got (length (bookmark-tree-links tree))
         #:name "and no second copy of a link")))))

(define (a-missing-file-is-a-named-refusal)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((tree (make-bookmark-tree)))
       (assert-true
         (and (refusal-message
               (lambda () (bookmark-import-file! tree
                                                 (string-append directory "/gone.html"))))
           #t)
         #:name "importing a path that names no file refuses by name")
       (assert-equal #:expect '()
         #:got (bookmark-tree-datum tree)
         #:name "and nothing was merged into the tree")))))

(define (every-mode-renders-a-document)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((tree (a-furnished-tree)))
       (for-each
        (lambda (mode)
          (let ((path (string-append directory "/export."
                                     (symbol->string mode))))
            (assert-equal #:expect path
              #:got (bookmark-export-file tree path mode)
              #:name (format #f "the ~a export answers its path" mode))
            (let ((text (file-text path)))
              (assert-true (and (string? text) (not (string-null? text)))
                #:name (format #f "the ~a export is a document, not an empty file" mode))
              (assert-true (and (string-contains text "https://guile.example/") #t)
                #:name (format #f "the ~a export holds the link's address" mode)))
            (assert-equal #:expect #o600
              #:got (bitwise-and (stat:mode (stat path)) #o777)
              #:name (format #f "the ~a export is readable only by its owner" mode))))
        (bookmark-export-modes))
       ;; One property per format that says what the format *is*, so a renderer
       ;; that answered the same text for every mode would fail here.
       (let ((text (lambda (mode)
                     (file-text (string-append directory "/export."
                                               (symbol->string mode))))))
         (assert-true (and (string-prefix? ";;; Lenkesamler bookmarks." (text 'scheme))
                        #t)
           #:name "the scheme export is a lenkesamler bookmarks file")
         (assert-true (and (string-contains (text 'html) "<!DOCTYPE NETSCAPE-Bookmark-file-1>")
                        #t)
           #:name "the html export is a browser's export")
         (assert-true (and (string-prefix? "<?xml" (text 'xbel)) #t)
           #:name "the xbel export is XML")
         (assert-true (and (string-contains (text 'org) "* Lisp") #t)
           #:name "the org export is a heading per folder")
         (assert-true (and (string-contains (text 'markdown) "# Lisp") #t)
           #:name "the markdown export is a heading per folder")
         (assert-true (and (string-prefix? "folder,name,url" (text 'csv)) #t)
           #:name "the csv export is a table with a header")
         (assert-true (and (string-prefix? "{\"bookmarks\"" (text 'json)) #t)
           #:name "the json export is one JSON document"))))))

(define (a-json-round-trip-is-byte-identical)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((tree (a-furnished-tree))
            (first (string-append directory "/first.json"))
            (second (string-append directory "/second.json")))
       (bookmark-export-file tree first 'json)
       (let ((back (make-bookmark-tree)))
         (assert-equal #:expect 3
           #:got (bookmark-import-file! back first)
           #:name "the JSON export imports its three links")
         (bookmark-export-file back second 'json)
         (assert-equal #:expect (file-text first)
           #:got (file-text second)
           #:name "an export, an import and an export again are one document")
         (assert-equal #:expect (bookmark-tree-datum tree)
           #:got (bookmark-tree-datum back)
           #:name "and the tree that came back is the tree that went out"))))))

(define (the-scheme-export-reads-back-as-the-same-tree)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((tree (a-furnished-tree))
            (path (string-append directory "/export.scm"))
            (text (begin (bookmark-export-file tree path 'scheme)
                    (file-text path))))
       (assert-equal #:expect (bookmark-tree-datum tree)
         #:got (bookmark-tree-datum (load-bookmarks #:file path))
         #:name "a scheme export is a bookmarks file anansi itself reads back")
       ;; And the sibling reads it: its own `dir' and `url' build the value the
       ;; file defines, and its own renderer of that value is the text again.  The
       ;; file is read as a datum and evaluated in a module that holds the prelude,
       ;; which is what loading a bookmarks file means, without loading code.
       (when (lenkesamler-available?)
         (let* ((value (sibling-bookmarks-of text))
                (renderer (eval '(@@ (lenkesamler renderer scheme)
                                     scheme-bookmark-renderer)
                                (current-module))))
           (assert-equal #:expect text
             #:got (renderer value)
             #:name "the sibling parses the export into the tree that wrote it")))))))

;; The value the bookmarks file TEXT defines, built with the lenkesamler prelude's
;; own constructors: `(define lenkesamler-bookmarks (list (dir ...) ...))' read and
;; evaluated, which is what the sibling's own reader does with the file.
(define (sibling-bookmarks-of text)
  (let* ((forms (call-with-input-string text
                  (lambda (port)
                    (let loop ((forms '()))
                      (let ((form (read port)))
                        (if (eof-object? form)
                          (reverse forms)
                          (loop (cons form forms))))))))
         (definition (find (lambda (form)
                             (and (pair? form)
                               (eq? (car form) 'define)
                               (eq? (cadr form) 'lenkesamler-bookmarks)))
                           forms))
         (module (make-module)))
    (module-use! module (resolve-interface '(guile)))
    (module-use! module (resolve-interface '(lenkesamler prelude)))
    (eval (caddr definition) module)))

(define (a-mode-the-exporter-does-not-have-is-refused)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((tree (a-furnished-tree))
           (path (string-append directory "/out.unknown")))
       (assert-true
         (and (refusal-message
               (lambda () (bookmark-export-file tree path 'yaml)))
           #t)
         #:name "a mode that is not one of the seven is refused by name")
       (assert-false (file-exists? path)
         #:name "and nothing is written")
       (assert-equal #:expect (bookmark-export-modes)
         #:got '(scheme html xbel org markdown csv json)
         #:name "the modes are the sibling's, in a stable order")
       (assert-true (bookmark-export-mode? 'xbel)
         #:name "a mode the exporter has answers #t")
       (assert-false (bookmark-export-mode? 'yaml)
         #:name "and one it does not answers #f")))))

(define bookmark-io-suite
  (suite "bookmarks come in through the sibling's reader and go out through its renderers"
    #:concurrent? #f
    (test "a Firefox export imports with its folders, tags and dates"
      (a-firefox-export-imports-with-folders-and-tags))
    (test "a bookmarks file that is not there is a named refusal"
      (a-missing-file-is-a-named-refusal))
    (test "every export mode renders a document, mode 0600"
      (every-mode-renders-a-document))
    (test "a JSON export imported and exported again is byte-identical"
      (a-json-round-trip-is-byte-identical))
    (test "a scheme export read by the sibling gives the same tree"
      #:skip? (not (lenkesamler-available?))
      (the-scheme-export-reads-back-as-the-same-tree))
    (test "a mode the exporter does not have is refused by name"
      (a-mode-the-exporter-does-not-have-is-refused))))

(define (spec)
  (veritas-run bookmark-io-suite))
