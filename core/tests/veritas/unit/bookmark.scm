;; anansi -- the bookmark tree and its file, spec for `(anansi bookmark)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M4-05's *done when* is one sentence about another program: `lenkesamler --file
;; <our bookmarks file> --mode scheme' returns the same tree.  That is the last
;; test here, and it runs the pinned CLI when it is on PATH; the tests before it
;; are what make that sentence mean something -- the edits a browser makes keep
;; the tree a tree, a file written is read back identically, the file is 0600,
;; a torn file is reported and ignored, and the text is byte for byte what the
;; sibling's own writer produces.
;;
;; Every fixture is a directory under `TMPDIR' (or /tmp) named with a gensym and
;; the process id, so two suites and two runs cannot share one, and it is removed
;; with a `catch' and not a `dynamic-wind': Veritas runs a suite's children as
;; fibers, and a suspended fiber would run the after-guard in the middle of the
;; test that was using the directory.
;;
;; The environment test sets variables a process shares, so the suite is
;; `#:concurrent? #f': a fiber that reads `XDG_DATA_HOME' while another is
;; rewriting it would be testing the other test's value.

(define-module (veritas unit bookmark)
  #:use-module (veritas veritas)
  #:use-module (anansi bookmark)
  #:use-module (anansi buffer)
  #:use-module (anansi command)
  #:use-module (anansi file)
  #:use-module (anansi prompt)
  #:use-module (anansi session)
  #:use-module ((anansi internal lenkesamler)
                #:select (bookmark-datum? bookmarks-source lenkesamler-available?))
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 popen)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-60)
  #:export (spec))

;; ====== The fixture ======

;; The environment's temporary directory when it names one, else /tmp.
(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

;; A directory nothing else is using, removed with everything in it afterwards.
;; The cleanup is a `catch', not a `dynamic-wind' -- see the note above.
(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-bookmark-"
                             (symbol->string (gensym "bookmark-"))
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

;; The sentence the `bookmark-error' THUNK raised, or #f when it raised none.
(define (refusal-message thunk)
  (catch 'bookmark-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; The sentence the `command-error' THUNK raised, or #f when it raised none.  A
;; bookmark command reports its own refusals in the command layer's key, because
;; that is the key the prompt and the event loop already catch.
(define (command-refusal-message thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; The whole text of the file at PATH.
(define (file-text path)
  (call-with-input-file path get-string-all))

;; A tree with two folders, three links, a date and a tag: enough shape that a
;; move, a rename or a writer that dropped a keyword cannot pass by accident.
(define (a-furnished-tree)
  (make-bookmark-tree
   #:datum
   (list (list 'dir
               "Lisp"
               (list 'url
                     "https://guile.example/"
                     #:name "Guile"
                     #:added "2026-02-11"
                     #:tags '(scheme lisp))
               (list 'dir
                     "web"
                     (list 'url "https://srfi.example/" #:name "SRFI")))
         (list 'dir "Work")
         (list 'url "https://example.org/" #:name "Example"))))

;; The paths the tree holds, in file order, as text: what a test compares when it
;; is about *where* things are and not about their contents.
(define (path-labels tree)
  (map (lambda (entry) (bookmark-path-label (car entry)))
       (bookmark-tree-nodes tree)))

;; ====== The tests ======

(define (a-tree-adds-found-and-replaces)
  (let ((tree (make-bookmark-tree)))
    (bookmark-tree-add! tree '() (make-bookmark-folder "Lisp"))
    (bookmark-tree-add! tree '() (make-bookmark-link "https://example.org/"
                                                     #:name "Example"))
    (bookmark-tree-add! tree '("Lisp")
                        (make-bookmark-link "https://guile.example/"
                                            #:name "Guile"
                                            #:tags '(scheme)))
    (assert-equal
      #:expect '((dir "Lisp" (url "https://guile.example/" #:name "Guile"
                                  #:tags (scheme)))
                 (url "https://example.org/" #:name "Example"))
      #:got (bookmark-tree-datum tree)
      #:name "the tree holds the DSL itself, in the order it was built")
    (assert-equal #:expect '("/Lisp" "/Lisp/https://guile.example/"
                             "/https://example.org/")
      #:got (path-labels tree)
      #:name "a walk answers each node's path, depth first")
    (assert-equal #:expect '(url "https://guile.example/" #:name "Guile"
                                 #:tags (scheme))
      #:got (bookmark-tree-find tree '("Lisp" "https://guile.example/"))
      #:name "a link is found by its folder path and its address")
    (assert-equal #:expect '(dir "Lisp" (url "https://guile.example/" #:name "Guile"
                                             #:tags (scheme)))
      #:got (bookmark-tree-find tree "/Lisp/")
      #:name "a folder is found by its own path, however the text is spelled")
    (assert-false (bookmark-tree-find tree '("Nothing"))
      #:name "an unknown path answers #f")
    (assert-false (bookmark-tree-find tree '())
      #:name "the root is not a node")
    (assert-equal #:expect 1
      #:got (length (bookmark-tree-folders tree))
      #:name "the walk separates folders from links")
    (assert-equal #:expect 2
      #:got (length (bookmark-tree-links tree))
      #:name "and answers every link")
    ;; Adding the same address to the same folder replaces the link where it
    ;; stands, so a page bookmarked twice is one bookmark, not two.
    (bookmark-tree-add! tree '() (make-bookmark-link "https://example.org/"
                                                     #:name "Example, again"))
    (assert-equal #:expect 2
      #:got (length (bookmark-tree-links tree))
      #:name "bookmarking the same address twice still leaves one link")
    (assert-equal #:expect '(url "https://example.org/" #:name "Example, again")
      #:got (bookmark-tree-find tree '("https://example.org/"))
      #:name "and the second name is the one the tree keeps")
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-add! tree '() (make-bookmark-folder "Lisp"))))
        #t)
      #:name "a folder of a name the root already holds is refused by name")
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-add! tree '("Missing")
                                           (make-bookmark-folder "x"))))
        #t)
      #:name "a bookmark added to a folder the tree does not hold is refused")))

(define (renaming-a-folder-moves-its-children)
  (let ((tree (a-furnished-tree)))
    (let ((before (bookmark-tree-find tree '("Lisp" "web"))))
      (bookmark-tree-rename! tree '("Lisp") "Scheme")
      (assert-equal #:expect '("/Scheme" "/Scheme/https://guile.example/"
                               "/Scheme/web" "/Scheme/web/https://srfi.example/"
                               "/Work" "/https://example.org/")
        #:got (path-labels tree)
        #:name "every path under the folder moves with its new name")
      (assert-false (bookmark-tree-find tree '("Lisp"))
        #:name "the old name names nothing")
      (assert-true (eq? before (bookmark-tree-find tree '("Scheme" "web")))
        #:name "the children are the same forms, not rewritten copies")
      (assert-equal #:expect 3
        #:got (length (bookmark-tree-links tree))
        #:name "the links are all still there with their folders")
      (assert-equal #:expect "Guile"
        #:got (bookmark-link-name (bookmark-tree-find
                                   tree
                                   '("Scheme" "https://guile.example/")))
        #:name "and a link keeps the name it was given"))))

(define (renaming-a-link-keeps-its-identity)
  (let ((tree (a-furnished-tree)))
    (bookmark-tree-rename! tree '("Lisp" "https://guile.example/") "Guile 3")
    (assert-equal #:expect '(url "https://guile.example/" #:name "Guile 3"
                                 #:added "2026-02-11" #:tags (scheme lisp))
      #:got (bookmark-tree-find tree '("Lisp" "https://guile.example/"))
      #:name "the name changes and the date and tags do not")
    (assert-equal #:expect '("Lisp" "https://guile.example/")
      #:got (bookmark-tree-path tree (bookmark-tree-find
                                      tree
                                      '("Lisp" "https://guile.example/")))
      #:name "a link's path is its address, so renaming it does not move it")
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-rename! tree '("Lisp") " ")))
        #t)
      #:name "a blank name is refused")
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-rename! tree '("Lisp") "a/b")))
        #t)
      #:name "a folder's name is one path segment, so a slash is refused")
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-rename! tree '("Work") "Lisp")))
        #t)
      #:name "a name a sibling folder already has is refused")))

(define (a-bookmark-moves-into-a-folder-and-back)
  (let ((tree (a-furnished-tree)))
    (bookmark-tree-move! tree '("https://example.org/") "Lisp")
    (assert-equal #:expect '("Lisp" "https://example.org/")
      #:got (bookmark-tree-path tree (bookmark-tree-find
                                      tree
                                      '("Lisp" "https://example.org/")))
      #:name "a link moves into a folder the path text names")
    (bookmark-tree-move! tree '("Lisp" "https://example.org/") "")
    (assert-equal #:expect '("https://example.org/")
      #:got (bookmark-tree-path tree (bookmark-tree-find tree
                                                         '("https://example.org/")))
      #:name "and the empty destination is the root")
    ;; Moving a bookmark into the folder it is in must not reorder the folder: a
    ;; move that changed nothing would be a file rewrite nobody asked for.
    (let ((before (bookmark-tree-datum tree)))
      (bookmark-tree-move! tree '("Lisp") "/")
      (bookmark-tree-move! tree '("Lisp") '())
      (assert-equal #:expect before
        #:got (bookmark-tree-datum tree)
        #:name "moving a bookmark to where it already is changes nothing"))
    (bookmark-tree-move! tree '("Work") "Lisp")
    (assert-equal #:expect '("Lisp" "Work")
      #:got (bookmark-tree-path tree (bookmark-tree-find tree '("Lisp" "Work")))
      #:name "a folder moves with its name into another folder")
    (assert-true
      (and (refusal-message (lambda () (bookmark-tree-move! tree '("Lisp") "Lisp")))
        #t)
      #:name "a folder cannot be moved into itself")
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-move! tree '("Lisp") "Lisp/Work")))
        #t)
      #:name "nor into one of its own folders")
    ;; The root holds no Work now, so one is added to stand in the way of the
    ;; folder that is already called Work: two folders of one name under one parent
    ;; would make a path name either of them.
    (bookmark-tree-add! tree '() (make-bookmark-folder "Work"))
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-move! tree '("Lisp" "Work") "")))
        #t)
      #:name "nor where a folder of its name already is")
    (assert-true
      (and (refusal-message
            (lambda () (bookmark-tree-move! tree '("Lisp") "Nowhere")))
        #t)
      #:name "a destination the tree does not hold is refused by name")))

(define (deleting-a-folder-deletes-its-subtree)
  (let ((tree (a-furnished-tree)))
    (bookmark-tree-delete! tree '("Lisp"))
    (assert-equal #:expect '((dir "Work") (url "https://example.org/" #:name "Example"))
      #:got (bookmark-tree-datum tree)
      #:name "the folder and everything in it are gone, in one edit")
    (assert-equal #:expect '("/Work" "/https://example.org/")
      #:got (path-labels tree)
      #:name "nothing that lived under it is left")
    (bookmark-tree-delete! tree '("https://example.org/"))
    (assert-equal #:expect '((dir "Work"))
      #:got (bookmark-tree-datum tree)
      #:name "a link is deleted the same way, by its path")
    (assert-true
      (and (refusal-message (lambda () (bookmark-tree-delete! tree '()))) #t)
      #:name "the root is not a bookmark to delete")
    (assert-true
      (and (refusal-message (lambda () (bookmark-tree-delete! tree '("Gone")))) #t)
      #:name "deleting what is not there is refused by name")))

(define (merging-fills-a-folder-instead-of-copying-it)
  (let ((tree (a-furnished-tree)))
    (bookmark-tree-merge!
     tree
     (list (list 'dir
                 "Lisp"
                 (list 'url "https://guile.example/" #:name "Guile 3")
                 (list 'url "https://new.example/" #:name "New"))
           (list 'dir "Elsewhere")))
    (assert-equal #:expect 1
      #:got (length (filter (lambda (entry)
                              (equal? (bookmark-folder-name (cdr entry)) "Lisp"))
                            (bookmark-tree-folders tree)))
      #:name "a folder of a name the tree holds is filled, not duplicated")
    (assert-equal #:expect "Guile 3"
      #:got (bookmark-link-name (bookmark-tree-find
                                 tree
                                 '("Lisp" "https://guile.example/")))
      #:name "an incoming link replaces the one the folder already held")
    (assert-equal #:expect '("/Lisp" "/Lisp/https://guile.example/"
                             "/Lisp/web" "/Lisp/web/https://srfi.example/"
                             "/Lisp/https://new.example/" "/Work"
                             "/https://example.org/" "/Elsewhere")
      #:got (path-labels tree)
      #:name "everything else is appended, and the merge stays one tree")
    (assert-true (and (refusal-message
                       (lambda () (bookmark-tree-merge! tree (list '(dir)))))
                   #t)
      #:name "a form that is not a bookmark is refused by name")))

(define (a-written-tree-is-read-back-identically)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/bookmarks.scm"))
            (tree (make-bookmark-tree #:file path)))
       (bookmark-tree-add! tree '() (make-bookmark-folder "Lisp"))
       (bookmark-tree-add! tree '("Lisp")
                           (make-bookmark-link "https://guile.example/"
                                               #:name "Guile \"3\" — 日本語"
                                               #:added "2026-02-11"
                                               #:tags '(scheme lisp)))
       (assert-true (file-exists? path)
         #:name "the first change wrote the file, because the file is the truth")
       (assert-equal #:expect #o600
         #:got (bitwise-and (stat:mode (stat path)) #o777)
         #:name "a bookmarks file is readable only by its owner")
       (assert-false (file-exists? (string-append path ".tmp"))
         #:name "the temporary file was renamed, not left beside it")
       (assert-equal #:expect (bookmark-tree-datum tree)
         #:got (bookmark-tree-datum (load-bookmarks #:file path))
         #:name "the tree that comes back is the tree that went in")
       ;; Every mutation saves, so the file tracks each step rather than the last
       ;; one: a browser that died after a rename would still have the rename.
       (bookmark-tree-rename! tree '("Lisp") "Scheme")
       (assert-equal #:expect (bookmark-tree-datum tree)
         #:got (bookmark-tree-datum (load-bookmarks #:file path))
         #:name "a rename is in the file as soon as it happens")
       (bookmark-tree-move! tree '("Scheme" "https://guile.example/") "")
       (assert-equal #:expect (bookmark-tree-datum tree)
         #:got (bookmark-tree-datum (load-bookmarks #:file path))
         #:name "so is a move")
       (bookmark-tree-delete! tree '("Scheme"))
       (assert-equal #:expect (bookmark-tree-datum tree)
         #:got (bookmark-tree-datum (load-bookmarks #:file path))
         #:name "and so is a delete")
       (assert-equal #:expect 1
         #:got (length (bookmark-tree-links (load-bookmarks #:file path)))
         #:name "the file holds exactly what the session holds")))))

(define (a-missing-file-is-an-empty-tree)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/nothing-here.scm"))
            (tree (load-bookmarks #:file path)))
       (assert-equal #:expect '()
         #:got (bookmark-tree-datum tree)
         #:name "the first run of a browser has no bookmarks")
       (assert-equal #:expect path
         #:got (bookmark-tree-file tree)
         #:name "and the empty tree remembers the file it belongs to")
       (assert-false (file-exists? path)
         #:name "loading does not create the file")))))

(define (attaching-reads-what-is-there-before-writing)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((path (string-append directory "/bookmarks.scm")))
       (save-bookmarks (a-furnished-tree) #:file path)
       (let ((tree (make-bookmark-tree)))
         (assert-false (bookmark-tree-file tree)
           #:name "a tree made in memory has no file")
         (bookmark-tree-attach! tree path)
         (assert-equal #:expect path
           #:got (bookmark-tree-file tree)
           #:name "attaching gives the tree its file")
         (assert-equal #:expect 3
           #:got (length (bookmark-tree-links tree))
           #:name "and takes the bookmarks the file already held")
         (bookmark-tree-add! tree '() (make-bookmark-link "https://new.example/"
                                                          #:name "New"))
         (assert-equal #:expect 4
           #:got (length (bookmark-tree-links (load-bookmarks #:file path)))
           #:name "so the first save writes both the old bookmarks and the new"))))))

;; The tree a load answered and the sentences its reporter was handed, as
;; `(tree . messages)'.  The reporter collects instead of printing, so a test can
;; count the sentences as well as read them.
(define (load-with-report path)
  (let ((reports '()))
    (let ((tree (load-bookmarks
                 #:file path
                 #:on-torn (lambda (message)
                             (set! reports (cons message reports))))))
      (cons tree (reverse reports)))))

(define (a-malformed-file-is-ignored-with-a-sentence)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((truncated (string-append directory "/truncated.scm"))
           (headless (string-append directory "/headless.scm"))
           (wrong (string-append directory "/wrong.scm")))
       (write-atomic-file! truncated "(define lenkesamler-bookmarks (list (dir \"A\" ")
       (let ((result (load-with-report truncated)))
         (assert-equal #:expect '()
           #:got (bookmark-tree-datum (car result))
           #:name "a file that does not read as s-expressions is an empty tree")
         (assert-equal #:expect 1
           #:got (length (cdr result))
           #:name "and exactly one sentence, not one per line")
         (assert-true (and (string-contains (car (cdr result)) truncated) #t)
           #:name "the sentence names the file"))
       (assert-true (file-exists? truncated)
         #:name "the bad file is left where it is, not overwritten")
       (write-atomic-file! headless "(define-module (lenkesamler bookmarks))\n")
       (let ((result (load-with-report headless)))
         (assert-equal #:expect '()
           #:got (bookmark-tree-datum (car result))
           #:name "a file that defines no bookmarks is an empty tree too")
         (assert-true (and (string-contains (car (cdr result))
                                            "lenkesamler-bookmarks")
                        #t)
           #:name "and the sentence says which definition it wanted"))
       (write-atomic-file! wrong
                           "(define lenkesamler-bookmarks (list (bookmark \"x\")))\n")
       (let ((result (load-with-report wrong)))
         (assert-equal #:expect '()
           #:got (bookmark-tree-datum (car result))
           #:name "a form that is not the DSL is refused rather than read")
         (assert-true (and (string-contains (car (cdr result)) "(dir")
                        #t)
           #:name "and the sentence says what a bookmark is"))
       ;; The reader accepts what a hand edit may spell: a quoted list and a
       ;; single form, which is the same tree said two other ways.
       (write-atomic-file! wrong
                           "(define lenkesamler-bookmarks '((dir \"A\")))\n")
       (assert-equal #:expect '((dir "A"))
         #:got (bookmark-tree-datum (load-bookmarks #:file wrong))
         #:name "a quoted list of forms is the same tree")
       (write-atomic-file! wrong
                           "(define lenkesamler-bookmarks (list (url \"https://a/\")))\n")
       (assert-equal #:expect (list (list 'url "https://a/"))
         #:got (bookmark-tree-datum (load-bookmarks #:file wrong))
         #:name "and a list of one link is read as one link")))))

(define (the-file-is-what-the-sibling-writes)
  (let ((datum (bookmark-tree-datum (a-furnished-tree))))
    (assert-equal #:expect (bookmarks-source datum #:sibling? #f)
      #:got (bookmarks-source datum)
      #:name "the fallback writer and the sibling's write the same bytes")
    (when (lenkesamler-available?)
      (call-with-temporary-directory
       (lambda (directory)
         (let ((path (string-append directory "/bookmarks.scm")))
           (save-bookmarks (a-furnished-tree) #:file path)
           (assert-equal #:expect (bookmarks-source datum)
             #:got (file-text path)
             #:name "the file a save writes is the sibling's own text")
           (assert-true (and (string-prefix? ";;; Lenkesamler bookmarks."
                                             (file-text path))
                          #t)
             #:name "which is a lenkesamler bookmarks file, header and all")))))))

;; Whether the pinned CLI is on PATH.  `command -v' is the question the shell asks
;; and the one the task asks; a `#f' means the comparison below is skipped with a
;; named reason rather than quietly passing.
(define (lenkesamler-cli-available?)
  (eqv? 0 (status:exit-val (system "command -v lenkesamler >/dev/null 2>&1"))))

;; What `lenkesamler --file PATH --mode scheme' writes, or #f when it failed.
;; stderr goes to /dev/null because the CLI narrates its run there, and
;; GUILE_AUTO_COMPILE=0 stops the comparison from writing a compiled copy of the
;; fixture into the person's cache.
(define (lenkesamler-cli-scheme path)
  (let* ((command
          (format #f "GUILE_AUTO_COMPILE=0 lenkesamler --file ~s --mode scheme 2>/dev/null"
                  path))
         (port (open-input-pipe command))
         (text (get-string-all port))
         (status (close-pipe port)))
    (and (eqv? 0 status) text)))

(define (the-real-cli-writes-the-same-file)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((path (string-append directory "/bookmarks.scm")))
       (save-bookmarks (a-furnished-tree) #:file path)
       (assert-equal #:expect (file-text path)
         #:got (lenkesamler-cli-scheme path)
         #:name "lenkesamler --file <ours> --mode scheme returns the same tree")))))

(define (the-default-file-follows-the-data-home)
  (let ((named (getenv "ANANSI_BOOKMARKS_FILE"))
        (data (getenv "XDG_DATA_HOME"))
        (home (getenv "HOME")))
    (define (restore variable value)
      (if value (setenv variable value) (unsetenv variable)))
    (define (restore-all)
      (restore "ANANSI_BOOKMARKS_FILE" named)
      (restore "XDG_DATA_HOME" data)
      (restore "HOME" home))
    (catch #t
           (lambda ()
             (setenv "ANANSI_BOOKMARKS_FILE" "/somewhere/mine.scm")
             (assert-equal #:expect "/somewhere/mine.scm"
               #:got (bookmark-file)
               #:name "ANANSI_BOOKMARKS_FILE wins over everything else")
             (unsetenv "ANANSI_BOOKMARKS_FILE")
             (setenv "XDG_DATA_HOME" "/data")
             (assert-equal #:expect "/data/anansi/bookmarks.scm"
               #:got (bookmark-file)
               #:name "XDG_DATA_HOME's anansi directory is the fallback")
             (setenv "XDG_DATA_HOME" "")
             (setenv "HOME" "/home/someone")
             (assert-equal #:expect "/home/someone/.local/share/anansi/bookmarks.scm"
               #:got (bookmark-file)
               #:name "and HOME's data directory is the last rule")
             (unsetenv "HOME")
             (assert-false (bookmark-file)
               #:name "a machine with no home answers #f rather than guessing")
             (restore-all))
           (lambda (key . arguments)
             (restore-all)
             (apply throw key arguments)))))

;; ====== The session's half ======

;; A host that answers the one result the core keeps -- a view handle for
;; `view.create' -- and records nothing: these properties are about the bookmark
;; tree, and a host that was asked something else answers the empty object, which
;; is what the real host answers.
(define (a-quiet-host method parameters)
  (if (equal? "view.create" method)
    (list (cons "view" "v1"))
    '()))

(define* (a-session #:key (tree (make-bookmark-tree)))
  (make-session #:request a-quiet-host
                #:close (lambda () #t)
                #:send (lambda (message) #t)
                #:bookmarks tree))

(define (the-session-owns-one-tree)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/bookmarks.scm"))
            (tree (make-bookmark-tree #:file path))
            (session (a-session #:tree tree)))
       (assert-true (eq? tree (session-bookmarks session))
         #:name "session-bookmarks answers the tree the session was built with")
       (session-dispatch session 'open-url (list "https://page.example/"))
       (let ((answer (call-interactively session 'bookmark-add)))
         (assert-equal #:expect 1
           #:got (length (bookmark-tree-links (session-bookmarks session)))
           #:name "bookmark-add puts the focused page in the tree")
         (assert-true (and (string? answer)
                        (string-contains answer "bookmarked")
                        #t)
           #:name "and answers the sentence it left in the echo area")
         (assert-equal #:expect "https://page.example/"
           #:got (bookmark-link-url
                  (cdr (car (bookmark-tree-links (session-bookmarks session)))))
           #:name "the link's address is the page's")
         (assert-equal #:expect "https://page.example/"
           #:got (bookmark-link-name
                  (cdr (car (bookmark-tree-links (session-bookmarks session)))))
           #:name "and with no title reported yet, its name is its address")
         (assert-equal #:expect 1
           #:got (length (bookmark-tree-links (load-bookmarks #:file path)))
           #:name "the command saved the file, because the file is the truth")
         (assert-true
           (and (string-contains (car (session-echo session)) "bookmarked") #t)
           #:name "and it said so in the echo area"))))))

(define (the-session-refuses-a-page-it-composed)
  (let ((session (a-session)))
    (assert-true
      (and (command-refusal-message
            (lambda () (session-dispatch session 'bookmark-add '())))
        #t)
      #:name "the start page is a page the browser composes, not one to bookmark")))

(define (jump-rows-show-the-folder-path)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/bookmarks.scm"))
            (session (a-session #:tree (a-furnished-tree))))
       ;; The tree is in memory here: a jump reads and never writes, so a session
       ;; that has never named a file can still list and open its bookmarks.
       (assert-false (file-exists? path)
         #:name "a jump does not need a file")
       (let ((prompt (call-interactively session 'bookmark-jump)))
         (assert-equal #:expect "Bookmark"
           #:got (prompt-title prompt)
           #:name "the prompt is the bookmark list")
         (assert-equal #:expect "Guile"
           #:got (prompt-row-title (car (prompt-rows prompt)))
           #:name "a row is labelled with the link's name")
         (assert-equal #:expect "/Lisp"
           #:got (prompt-row-detail (car (prompt-rows prompt)))
           #:name "and detailed with the folder it sits in")
         (assert-equal #:expect "https://guile.example/"
           #:got (prompt-row-preview (car (prompt-rows prompt)))
           #:name "and previews where it would go"))))))

(define (moving-through-the-prompts-edits-the-tree)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/bookmarks.scm"))
            (tree (a-furnished-tree-with-file path))
            (session (a-session #:tree tree)))
       (let ((prompt (call-interactively session 'bookmark-move)))
         (prompt-set-input! prompt "Example")
         (session-prompt-input! session "key" "RET")
         (assert-equal
           #:expect "Move /https://example.org/ to: a folder path, or empty for the root"
           #:got (prompt-title (session-prompt-buffer session))
           #:name "choosing a row asks for the destination")
         (session-prompt-input! session "text" "Nowhere")
         (session-prompt-input! session "key" "RET")
         (assert-false (session-prompt-buffer session)
           #:name "a destination the tree does not hold closes the prompt")
         (assert-true (and (string-contains (car (session-echo session)) "Nowhere")
                        #t)
           #:name "and says why in the echo area")
         (assert-equal #:expect '("https://example.org/")
           #:got (bookmark-tree-path tree
                                     (bookmark-tree-find tree '("https://example.org/")))
           #:name "and nothing moved")
         ;; The same move, with a destination the tree does hold this time.
         (let ((prompt (call-interactively session 'bookmark-move)))
           (prompt-set-input! prompt "Example")
           (session-prompt-input! session "key" "RET")
           (session-prompt-input! session "text" "Lisp")
           (session-prompt-input! session "key" "RET")
           (assert-false (session-prompt-buffer session)
             #:name "a destination that works closes the prompt")
           (assert-equal
             #:expect '("Lisp" "https://example.org/")
             #:got (bookmark-tree-path tree
                                       (bookmark-tree-find
                                        tree
                                        '("Lisp" "https://example.org/")))
             #:name "and the bookmark is where the tree says it is")
           (assert-equal #:expect 3
             #:got (length (bookmark-tree-links (load-bookmarks #:file path)))
             #:name "the move is in the file, because every change writes it")))))))

(define (a-furnished-tree-with-file path)
  (make-bookmark-tree #:file path #:datum (bookmark-tree-datum (a-furnished-tree))))

(define (the-bookmarks-page-is-a-buffer-of-its-own)
  (let* ((session (a-session #:tree (a-furnished-tree)))
         (buffer (session-dispatch session 'bookmark-list '())))
    (assert-equal #:expect "*Bookmarks*"
      #:got (buffer-title buffer)
      #:name "the command shows a buffer named *Bookmarks*")
    (assert-equal #:expect "anansi:bookmarks"
      #:got (buffer-url buffer)
      #:name "addressed by a name of its own, so reload can rebuild it")
    (assert-true (eq? buffer (session-buffer session))
      #:name "in the focused window, keeping the page in its tab")))

(define (every-bookmark-command-is-registered)
  (let ((session (a-session)))
    (for-each
     (lambda (name)
       (let ((command (session-command session name)))
         (assert-true (and command #t)
           #:name (format #f "~a is in the registry M-x reads" name))
         (assert-true (and (command-interactive-spec command) #t)
           #:name (format #f "~a is reachable from M-x" name))))
     '(bookmark-add bookmark-add-folder bookmark-delete bookmark-rename
                    bookmark-move bookmark-jump bookmark-list bookmark-save
                    bookmark-import bookmark-export))))

(define bookmark-suite
  (suite "a bookmark tree is one tree, one file, and the lenkesamler shape"
    #:concurrent? #f
    (test "a tree adds, finds and replaces folders and links by their paths"
      (a-tree-adds-found-and-replaces))
    (test "renaming a folder renames the path of everything it holds"
      (renaming-a-folder-moves-its-children))
    (test "renaming a link keeps its identity, its date and its tags"
      (renaming-a-link-keeps-its-identity))
    (test "a bookmark moves into a folder and back to the root"
      (a-bookmark-moves-into-a-folder-and-back))
    (test "deleting a folder deletes its subtree"
      (deleting-a-folder-deletes-its-subtree))
    (test "merging fills a folder instead of copying it"
      (merging-fills-a-folder-instead-of-copying-it))
    (test "a written tree is read back identically, in a file only its owner reads"
      (a-written-tree-is-read-back-identically))
    (test "a missing file is an empty tree that remembers its path"
      (a-missing-file-is-an-empty-tree))
    (test "attaching reads what the file holds before the first write"
      (attaching-reads-what-is-there-before-writing))
    (test "a malformed file is ignored with one sentence and left alone"
      (a-malformed-file-is-ignored-with-a-sentence))
    (test "the file is byte for byte what the pinned lenkesamler writes"
      (the-file-is-what-the-sibling-writes))
    (test "the real lenkesamler CLI writes the same file as this tree"
      #:skip? (let ((available? (lenkesamler-cli-available?)))
                (unless available?
                  (format (current-error-port)
                          (string-append "veritas unit bookmark: skipping the CLI "
                                         "comparison: no `lenkesamler` executable "
                                         "on PATH~%")))
                (not available?))
      (the-real-cli-writes-the-same-file))
    (test "the default file follows ANANSI_BOOKMARKS_FILE, then XDG, then HOME"
      (the-default-file-follows-the-data-home))
    (test "the session owns one tree, and bookmark-add writes it"
      (the-session-owns-one-tree))
    (test "the session refuses to bookmark a page it composed itself"
      (the-session-refuses-a-page-it-composed))
    (test "a jump row is labelled with the name and detailed with the folder"
      (jump-rows-show-the-folder-path))
    (test "a move chosen in the prompts edits the tree and its file"
      (moving-through-the-prompts-edits-the-tree))
    (test "the *Bookmarks* page is a buffer of its own"
      (the-bookmarks-page-is-a-buffer-of-its-own))
    (test "every bookmark command is in the registry and reachable from M-x"
      (every-bookmark-command-is-registered))))

(define (spec)
  (veritas-run bookmark-suite))
