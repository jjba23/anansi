;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The bookmark tree: folders and links in lenkesamler's own shape, and the one
;; file they are written to (README.md, the trees; task M4-05).
;;
;; The trees names bookmarks as the one tree whose canonical form is not an
;; anansi s-expression: it is the lenkesamler bookmarks module itself, a list of
;; `(dir "Name" child ...)' and `(url "link" #:name "..." #:added "..." #:tags
;; (tag ...))' forms.  So this module's value *is* that list.  Nothing here
;; invents a field, an id or a wrapper: a bookmark data value written by this
;; module is a bookmark data value `lenkesamler --file <ours>' reads and writes,
;; which is what M4-05's *done when* asks a test to prove.
;;
;; *Identity is the path, because the file has no ids.*  A folder answers to its
;; name, and a link answers to its address; the path to either is the names that
;; lead to it from the root, with a link's own address as its last segment.  So
;; `bookmark-tree-find', `-delete!', `-rename!' and `-move!' all take a path, and
;; renaming a folder renames the paths of everything it holds without touching
;; one of them -- the names *are* the path.  Two folders of one name underneath
;; one parent would make a path name either of them, so `bookmark-tree-add!'
;; refuses to create one; a file that already holds two keeps them, because the
;; file is the truth and a reader that silently dropped one would be a reader
;; that lost a bookmark.
;;
;; *One mutable value, rebuilt on every edit.*  The tree is a record holding the
;; list; an edit answers a new list along the edited path and nowhere else.  A
;; nested mutable list would make "the tree the file holds" depend on which pairs
;; somebody else still pointed at, and a bookmark list is thousands of forms, not
;; millions: a rebuild per command is not a cost worth a second representation.
;;
;; *The file is the truth* (the trees, rule 3).  A tree that knows its file
;; writes it after every change, through `write-atomic-file!' -- temporary file,
;; mode 0600, rename -- so a reader sees the old tree or the new one and never a
;; half-written one.  A tree with no file is a value in memory: that is what a
;; test builds, and what a session starts with, because a browser must not read a
;; person's disk merely to exist.  `bookmark-tree-attach!' is how the first
;; command that changes such a tree reads the file in before writing it back, and
;; that order is the one order that cannot lose a bookmark.
;;
;; *Reading is not evaluating.*  A bookmarks file is a Scheme module, and
;; lenkesamler reads it by loading it.  Anansi reads it as *data*: the forms come
;; from `read' and the one `(define lenkesamler-bookmarks ...)' is taken apart.
;; A browser that evaluated any file it was handed would be a browser whose
;; bookmarks file can run code, and the shape this reader accepts is exactly the
;; shape the sibling's writer produces, which a test checks against the sibling's
;; own output.
;;
;; Nothing here knows about sessions, buffers or prompts, and nothing here
;; resolves a path of its own: `bookmark-file' reads the environment the way the
;; history file's default does, and the caller decides whether a run without one
;; is a run without persistence or a refusal.

(define-module (anansi bookmark)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module ((anansi internal lenkesamler)
                #:select (bookmark-datum? bookmarks-source))
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-13)
  #:export (make-bookmark-tree
            bookmark-tree?
            bookmark-tree-datum
            bookmark-tree-file
            bookmark-tree-attach!
            bookmark-tree-add!
            bookmark-tree-merge!
            bookmark-tree-move!
            bookmark-tree-rename!
            bookmark-tree-delete!
            bookmark-tree-find
            bookmark-tree-nodes
            bookmark-tree-folders
            bookmark-tree-links
            bookmark-tree-path
            make-bookmark-folder
            make-bookmark-link
            bookmark-folder?
            bookmark-link?
            bookmark-folder-name
            bookmark-folder-children
            bookmark-link-url
            bookmark-link-name
            bookmark-link-tags
            bookmark-path->list
            bookmark-path-parent
            bookmark-path-label
            bookmark-file
            load-bookmarks
            save-bookmarks))

;; Raise a `bookmark-error' naming the refusing procedure, the sentence a person
;; reads and the values it talks about.  One key for the whole module, so a caller
;; that loads a file or edits a tree catches the bookmark layer's refusals and
;; nothing else -- `(anansi bookmark io)' raises the same key for the same reason.
(define (refuse procedure message . arguments)
  (apply scm-error 'bookmark-error procedure message arguments (list #f)))

;; ====== The datum: a folder or a link ======

(define (bookmark-folder? value)
  "Return @code{#t} when @var{value} is a bookmark folder.

A folder is @code{(dir \"Name\" child ...)}: a symbol, a non-empty name and the
children it holds in file order.  It is the DSL itself and not a record, because
the file is the record (the trees, rule 1).

@example
(bookmark-folder? '(dir \"Lisp\"))
@result{} #t
@end example"
  (and (pair? value)
    (eq? (car value) 'dir)
    (pair? (cdr value))
    (string? (cadr value))
    #t))

(define (bookmark-link? value)
  "Return @code{#t} when @var{value} is a bookmark link.

A link is @code{(url \"link\" #:name ... #:added ... #:tags ...)}, the three
keywords being the whole vocabulary the file has: a fourth would be an
anansi-only key in a file another program reads (the sibling rules, rule 4).

@example
(bookmark-link? '(url \"https://example.org/\"))
@result{} #t
@end example"
  (and (pair? value)
    (eq? (car value) 'url)
    (pair? (cdr value))
    (string? (cadr value))
    #t))

(define (require-folder procedure value)
  (unless (bookmark-folder? value)
    (refuse procedure
            "a bookmark folder is (dir \"name\" child ...), not ~s"
            value))
  value)

;; The value a link datum gives KEY, or #f.  A link's tail is the keyword
;; arguments the DSL understands and `bookmark-datum?' has already refused a tail
;; that is not one, so this is a lookup and not a parse.
(define (link-keyword link key)
  (let ((entry (memq key (cddr link))))
    (and entry (pair? (cdr entry)) (cadr entry))))

(define (bookmark-folder-name folder)
  "Return the name of @var{folder}, which is also its path segment.

The name is one path segment: a folder is found by the names leading to it, so
its name is what `bookmark-tree-find' is given to reach it.  A name taken from an
imported file may contain a slash, in which case it is still one name, and only a
path *text* splits on slashes.

@example
(bookmark-folder-name '(dir \"Lisp\"))
@result{} \"Lisp\"
@end example"
  (require-folder 'bookmark-folder-name folder)
  (cadr folder))

(define (bookmark-folder-children folder)
  "Return the children @var{folder} holds, in file order, as bookmark data.

The list is the folder's own: read it and compare it, and add, move, rename or
delete through the tree procedures, which are what keep the file in step.

@example
(bookmark-folder-children '(dir \"Lisp\" (url \"https://example.org/\")))
@result{} ((url \"https://example.org/\"))
@end example"
  (require-folder 'bookmark-folder-children folder)
  (cddr folder))

(define (bookmark-link-url link)
  "Return the address of @var{link}: the string the file jumps to.

It is the link's identity inside its folder as well as its destination, which is
why renaming a link never moves it.

@example
(bookmark-link-url '(url \"https://example.org/\" #:name \"Example\"))
@result{} \"https://example.org/\"
@end example"
  (unless (bookmark-link? link)
    (refuse 'bookmark-link-url "a bookmark link is (url \"link\" ...), not ~s" link))
  (cadr link))

(define (bookmark-link-name link)
  "Return what @var{link} is called, which is @var{link}'s own address when it
was given no name.

A name is text the engine reported as a page title, so unlike a folder's it may
hold anything, slashes included; a link whose name is its address is written
without a @code{#:name}, and this answers the address in that case so a row
always has something to show.

@example
(bookmark-link-name '(url \"https://example.org/\"))
@result{} \"https://example.org/\"
@end example"
  (unless (bookmark-link? link)
    (refuse 'bookmark-link-name "a bookmark link is (url \"link\" ...), not ~s" link))
  (let ((name (link-keyword link #:name)))
    (if (string? name) name (cadr link))))

(define (bookmark-link-tags link)
  "Return the tags @var{link} was given, as a list of symbols, or @code{#f}.

Tags are a browser's own data -- Firefox writes them in a @code{TAGS} attribute
-- and they travel with the link through an import, a move and a rename because
they are part of the form the file holds, not a second table anansi keeps beside
it.

@example
(bookmark-link-tags '(url \"https://example.org/\" #:tags (lisp web)))
@result{} (lisp web)
@end example"
  (unless (bookmark-link? link)
    (refuse 'bookmark-link-tags "a bookmark link is (url \"link\" ...), not ~s" link))
  (let ((tags (link-keyword link #:tags)))
    (and (list? tags) tags)))

(define* (make-bookmark-folder name #:key (children '()))
  "Return a folder called @var{name} holding @var{children}, as bookmark data.

@var{name} is one path segment, so it may not be empty or contain a slash: a
person who typed a slash meant two folders, and the tree refuses to make a name
that a path text could not name.  Every child is checked here, so a tree never
holds a form that is not a folder or a link.

@example
(make-bookmark-folder \"Lisp\" #:children (list (make-bookmark-link \"https://example.org/\")))
@result{} (dir \"Lisp\" (url \"https://example.org/\"))
@end example"
  (unless (and (string? name) (not (string-null? (string-trim-both name))))
    (refuse 'make-bookmark-folder
            "a folder's name is a non-empty string, not ~s"
            name))
  (when (string-contains name "/")
    (refuse 'make-bookmark-folder
            "a folder's name is one path segment, so it may not contain a slash: ~s"
            name))
  (unless (list? children)
    (refuse 'make-bookmark-folder
            "a folder's children are a list of bookmarks, not ~s"
            children))
  (for-each (lambda (child) (require-bookmark 'make-bookmark-folder child))
            children)
  (cons* 'dir name children))

(define (require-bookmark procedure value)
  (unless (bookmark-datum? value)
    (refuse procedure
            (string-append "a bookmark is (dir \"name\" child ...) or (url \"link\" "
                           "#:name ... #:added ... #:tags ...), not ~s")
            value))
  value)

(define* (make-bookmark-link url #:key name added tags)
  "Return a link to @var{url}, as bookmark data, with @var{name}, @var{added} and
@var{tags}.

@var{name} is the page's title, @var{added} the day it was bookmarked as text
(@code{\"2026-02-11\"}) and @var{tags} a list -- symbols, in the DSL's spelling, but
any list is passed through as it was, because a tag a browser wrote is the
person's data and not a place for this browser to be strict.  A part that was not
given is left out of the form rather than written as @code{#f}, and a name equal
to the address is left out too, because @code{(url \"x\")} already names a link
@code{x}: that is the same rule the file's writer applies, so reading a file and
writing it back says what it said.

@example
(make-bookmark-link \"https://example.org/\" #:name \"Example\" #:tags '(lisp))
@result{} (url \"https://example.org/\" #:name \"Example\" #:tags (lisp))
@end example"
  (unless (and (string? url) (not (string-null? url)))
    (refuse 'make-bookmark-link "a link's address is a non-empty string, not ~s" url))
  (when (and name (not (string? name)))
    (refuse 'make-bookmark-link "a link's name is a string or #f, not ~s" name))
  (when (and added (not (string? added)))
    (refuse 'make-bookmark-link "a link's date is a string or #f, not ~s" added))
  (when (and tags (not (list? tags)))
    (refuse 'make-bookmark-link "a link's tags are a list or #f, not ~s" tags))
  (append (list 'url url)
          (if (and (string? name) (not (equal? name url)))
            (list #:name name)
            '())
          (if added (list #:added added) '())
          (if (list? tags) (list #:tags tags) '())))

;; ====== Paths ======

(define (bookmark-path->list path)
  "Return @var{path} as a list of folder names, the root being the empty list.

A path is written three ways and this is the one reader for all of them: the
empty list, the empty string and @code{\"/\"} name the root; a string splits on
slashes, so @code{\"Work/lisp\"} is two folders; and a list is taken as it is.
Empty segments are dropped, so a leading, trailing or doubled slash means the
same folders -- a person typing @code{\"/Work/\"} meant the folder @code{Work}.

A link's path is its folder's path followed by the link's address, because the
file gives a link no id: the address is what names it inside its folder.

@example
(bookmark-path->list \"/Work/lisp/\")
@result{} (\"Work\" \"lisp\")
@end example"
  (cond
    [(null? path) '()]
    [(string? path)
     (filter (lambda (segment) (not (string-null? segment)))
             (string-split path #\/))]
    [(list? path)
     (for-each (lambda (segment)
                 (unless (and (string? segment) (not (string-null? segment)))
                   (refuse 'bookmark-path->list
                           "a path segment is a non-empty string, not ~s"
                           segment)))
               path)
     path]
    [else
      (refuse 'bookmark-path->list
              (string-append "a bookmark path is a list of names or one "
                             "slash-separated string, not ~s")
              path)]))

(define (bookmark-path-label path)
  "Return @var{path} as the text a prompt row and a page show.

The root is @code{\"/\"} and a folder or link is its path with a slash in front,
which is the shortest spelling that says where a bookmark sits and reads the same
as the path text a person types in `bookmark-move'.

@example
(bookmark-path-label '(\"Work\" \"lisp\"))
@result{} \"/Work/lisp\"
@end example"
  (let ((segments (bookmark-path->list path)))
    (if (null? segments)
      "/"
      (string-append "/" (string-join segments "/")))))

(define (bookmark-path-parent path)
  "Return the path of the folder @var{path} sits in, or the empty list for the
root.

A folder's parent is its path without its name and a link's is its whole folder
path, which is what a row's detail says: the folder a bookmark is in, not the
bookmark's own name.

@example
(bookmark-path-parent '(\"Work\" \"lisp\" \"https://example.org/\"))
@result{} (\"Work\" \"lisp\")
@end example"
  (let ((segments (bookmark-path->list path)))
    (if (null? segments) '() (path-butlast segments))))

;; PATH without its last segment, or the empty list for the root.  This is
;; `drop-right' and not `butlast', because `butlast' is Guile's own list library
;; and not SRFI-1's: a module that imported it by name would read as a portable
;; one and load nowhere else.
(define (path-butlast path)
  (if (null? path) '() (drop-right path 1)))

;; ====== The tree ======

(define-record-type <bookmark-tree>
  (%make-bookmark-tree datum file)
  %bookmark-tree?
  ;; The list of forms, in file order.  It is replaced, never edited in place.
  (datum %bookmark-tree-datum %set-bookmark-tree-datum!)
  ;; The file the tree is written to, or #f for a tree that lives in memory.
  (file %bookmark-tree-file %set-bookmark-tree-file!))

(define (bookmark-tree? value)
  "Return @code{#t} when @var{value} is a bookmark tree."
  (%bookmark-tree? value))

(define (require-tree procedure value)
  (unless (bookmark-tree? value)
    (refuse procedure "a bookmark tree is expected here, not ~s" value))
  value)

(define* (make-bookmark-tree #:key (datum '()) (file #f))
  "Return a bookmark tree holding @var{datum}, written to @var{file}.

@var{datum} is the list of bookmark forms the tree holds, in the order the file
has them, and every form is checked here: a tree is never a value carrying an
anansi-only key (the sibling rules, rule 4).  @var{file} is the file every change writes
(see `bookmark-tree-add!'); @code{#f} -- the default -- is a tree that lives in
memory, which is what a test builds and what `make-session' starts with.

@example
(bookmark-tree-datum (make-bookmark-tree #:datum (list (make-bookmark-folder \"Lisp\"))))
@result{} ((dir \"Lisp\"))
@end example"
  (unless (list? datum)
    (refuse 'make-bookmark-tree
            "a bookmark tree holds a list of bookmarks, not ~s"
            datum))
  (for-each (lambda (bookmark) (require-bookmark 'make-bookmark-tree bookmark))
            datum)
  (when (and file (not (and (string? file) (not (string-null? file)))))
    (refuse 'make-bookmark-tree
            "a bookmark tree's file is a path or #f, not ~s"
            file))
  (%make-bookmark-tree datum file))

(define (bookmark-tree-datum tree)
  "Return the forms @var{tree} holds, in file order: the lenkesamler DSL itself.

This is the value the file is written from and the value a test compares, which is
why it is the DSL and not a record of anansi's own.  It is the tree's own list:
compare it and render it, and change the tree through `bookmark-tree-add!',
`bookmark-tree-move!', `bookmark-tree-rename!', `bookmark-tree-delete!' and
`bookmark-tree-merge!', which are what keep the file in step.

@example
(bookmark-tree-datum (make-bookmark-tree))
@result{} ()
@end example"
  (require-tree 'bookmark-tree-datum tree)
  (%bookmark-tree-datum tree))

(define (bookmark-tree-file tree)
  "Return the file @var{tree} is written to, or @code{#f} for a tree in memory.

A tree with no file writes nothing, which is the honest answer for a value a test
built and for a session that has not yet met its bookmarks file; the file is read
in by `bookmark-tree-attach!' before the first change is saved.

@example
(bookmark-tree-file (make-bookmark-tree))
@result{} #f
@end example"
  (require-tree 'bookmark-tree-file tree)
  (%bookmark-tree-file tree))

;; The path segment a node answers to: a folder's name, a link's address.
(define (node-segment node)
  (if (bookmark-folder? node)
    (bookmark-folder-name node)
    (bookmark-link-url node)))

;; Whether two forms answer to the same segment: the same folder name or the same
;; link address.  It is what "the link this folder already has" means, and what
;; "a folder of that name is already here" means.
(define (same-slot? left right)
  (cond
    [(and (bookmark-folder? left) (bookmark-folder? right))
     (equal? (bookmark-folder-name left) (bookmark-folder-name right))]
    [(and (bookmark-link? left) (bookmark-link? right))
     (equal? (bookmark-link-url left) (bookmark-link-url right))]
    [else #f]))

(define (bookmark-tree-find tree path)
  "Return the bookmark at @var{path} in @var{tree}, or @code{#f}.

@var{path} is a folder path to reach a folder and that path followed by the link's
address to reach a link (see `bookmark-path->list').  A segment names a folder
first and a link second, because a folder named like an address is the rarer
mistake.  The root is not a node -- the file's top level is a list -- so the empty
path answers @code{#f}, and a bookmarks file with two folders of one name is
answered by the first of them.

@example
(bookmark-tree-find tree '(\"Lisp\" \"https://example.org/\"))
@result{} (url \"https://example.org/\")
@end example"
  (require-tree 'bookmark-tree-find tree)
  (let loop ((siblings (%bookmark-tree-datum tree))
             (segments (bookmark-path->list path)))
    (if (null? segments)
      #f
      (let ((node (or (find (lambda (candidate)
                              (and (bookmark-folder? candidate)
                                (equal? (bookmark-folder-name candidate)
                                        (car segments))))
                            siblings)
                    (find (lambda (candidate)
                            (and (bookmark-link? candidate)
                              (equal? (bookmark-link-url candidate) (car segments))))
                          siblings))))
        (cond
          [(not node) #f]
          [(null? (cdr segments)) node]
          [(bookmark-folder? node) (loop (bookmark-folder-children node)
                                         (cdr segments))]
          [else #f])))))

(define (bookmark-tree-nodes tree)
  "Return every folder and link in @var{tree}, depth first and in file order.

Each entry is a pair of the node's path and the form itself: a folder's entry has
the names leading to it, and a link's entry has those names followed by its
address.  A path is exactly what the editing procedures take and what a prompt
row carries, so one walk answers a page, a prompt and a move.

@example
(map car (bookmark-tree-nodes tree))
@result{} ((\"Lisp\") (\"Lisp\" \"https://example.org/\"))
@end example"
  (require-tree 'bookmark-tree-nodes tree)
  (let walk ((siblings (%bookmark-tree-datum tree)) (prefix '()))
    (append-map (lambda (node)
                  (let ((path (append prefix (list (node-segment node)))))
                    (if (bookmark-folder? node)
                      (cons (cons path node)
                            (walk (bookmark-folder-children node) path))
                      (list (cons path node)))))
                siblings)))

(define (bookmark-tree-folders tree)
  "Return every folder in @var{tree}, depth first, as @code{(path . folder)} pairs.

The path is the folder's own, so it is what `bookmark-tree-find' is given to reach
it and what a move names as a destination.

@example
(map car (bookmark-tree-folders tree))
@result{} ((\"Lisp\") (\"Lisp\" \"web\"))
@end example"
  (require-tree 'bookmark-tree-folders tree)
  (filter (lambda (entry) (bookmark-folder? (cdr entry)))
          (bookmark-tree-nodes tree)))

(define (bookmark-tree-links tree)
  "Return every link in @var{tree}, depth first, as @code{(path . link)} pairs.

A link's path ends with its address, so the folder it sits in is
@code{(bookmark-path-parent path)} -- which is what a row's detail shows.

@example
(map car (bookmark-tree-links tree))
@result{} ((\"Lisp\" \"https://example.org/\"))
@end example"
  (require-tree 'bookmark-tree-links tree)
  (filter (lambda (entry) (bookmark-link? (cdr entry)))
          (bookmark-tree-nodes tree)))

(define (bookmark-tree-path tree node)
  "Return the path @var{node} has in @var{tree}, or @code{#f} when it holds none.

@var{node} is the form itself, as `bookmark-tree-nodes' answered it or as a caller
kept it.  Identity is tried before equality, because the same address may be
bookmarked in two folders and the value alone cannot say which one was meant.

@example
(bookmark-tree-path tree (make-bookmark-folder \"Lisp\"))
@result{} (\"Lisp\")
@end example"
  (require-tree 'bookmark-tree-path tree)
  (let* ((entries (bookmark-tree-nodes tree))
         (hit (or (find (lambda (entry) (eq? (cdr entry) node)) entries)
                (find (lambda (entry) (equal? (cdr entry) node)) entries))))
    (and hit (car hit))))

;; ====== Editing one ======

;; Rebuild SIBLINGS along SEGMENTS, calling UPDATE on the list of forms the folder
;; at SEGMENTS holds -- the top level for the empty path -- and answering the new
;; list.  Only the branch that matches is copied; every other folder is the same
;; value it was.
(define (update-at siblings segments update)
  (if (null? segments)
    (update siblings)
    (map (lambda (node)
           (if (and (bookmark-folder? node)
                 (equal? (bookmark-folder-name node) (car segments)))
             (cons* 'dir
                    (bookmark-folder-name node)
                    (update-at (bookmark-folder-children node)
                               (cdr segments)
                               update))
             node))
         siblings)))

;; Answer SEGMENTS, refusing by name when the tree holds no folder there.  The
;; root is a folder in this sense: the file's top level is a list of forms.
(define (require-folder-at procedure tree segments)
  (when (pair? segments)
    (let ((node (bookmark-tree-find tree segments)))
      (unless (and node (bookmark-folder? node))
        (refuse procedure
                "the bookmark tree holds no folder at ~a"
                (bookmark-path-label segments)))))
  segments)

;; The file is the truth, so a tree that has one writes it after every change: a
;; process that dies has at most the last command to lose.  A tree with no file is
;; a value in memory and writes nothing.
(define (save-when-filed! tree)
  (let ((file (%bookmark-tree-file tree)))
    (when file
      (write-atomic-file! file
                          (bookmarks-source (%bookmark-tree-datum tree))))
    tree))

;; Replace the forms of the folder at PATH with what UPDATE answers, write the file
;; when the tree has one, and answer the tree.
(define (update-folder! procedure tree path update)
  (let* ((segments (require-folder-at procedure tree (bookmark-path->list path)))
         (datum (update-at (%bookmark-tree-datum tree) segments update)))
    (%set-bookmark-tree-datum! tree datum)
    (save-when-filed! tree)))

(define (bookmark-tree-add! tree path bookmark)
  "Add @var{bookmark}, a folder or a link, to the folder at @var{path} in
@var{tree}, and return @var{tree}.

The form is appended to the folder's children, so the file keeps the order a person
built; a link whose address the folder already holds replaces that link where it
stands, so bookmarking a page twice does not make two rows that jump to the same
place.  A folder of a name the parent already holds is refused: two folders of one
name underneath one parent would make a path name either of them, and
`bookmark-tree-merge!' is the procedure that fills an existing folder rather than
duplicating it.  The tree's file, when it has one, is written at once.

@example
(bookmark-tree-add! tree '() (make-bookmark-folder \"Lisp\"))
@end example"
  (require-tree 'bookmark-tree-add! tree)
  (require-bookmark 'bookmark-tree-add! bookmark)
  (update-folder! 'bookmark-tree-add! tree path
                  (lambda (siblings)
                    (let ((existing (list-index (lambda (node)
                                                  (same-slot? node bookmark))
                                                siblings)))
                      (cond
                        [(not existing) (append siblings (list bookmark))]
                        [(bookmark-folder? bookmark)
                         (refuse 'bookmark-tree-add!
                                 "the folder ~a already holds a folder called ~a"
                                 (bookmark-path-label path)
                                 (bookmark-folder-name bookmark))]
                        ;; A link is replaced where it stands, so a re-bookmark
                        ;; keeps the position the person last chose for it.
                        [else (replace-at siblings existing bookmark)])))))

;; SIBLINGS with the element at INDEX set to REPLACEMENT.
(define (replace-at siblings index replacement)
  (map (lambda (node position)
         (if (= position index) replacement node))
       siblings
       (iota (length siblings))))

(define (bookmark-tree-merge! tree datum)
  "Merge @var{datum}, a list of bookmark forms, into @var{tree} and return
@var{tree}.

Merging is what an import is: a folder of a name the tree already holds is filled
rather than duplicated -- its children merged in turn -- and a link the folder
already holds is replaced by the incoming one, so importing the same file twice
leaves one copy of everything and importing a newer export updates the links it
mentions.  Everything else is appended in @var{datum}'s own order, and the file is
written once, after the whole merge, rather than once per form.

@example
(bookmark-tree-merge! tree (list (make-bookmark-folder \"Lisp\")))
@end example"
  (require-tree 'bookmark-tree-merge! tree)
  (unless (list? datum)
    (refuse 'bookmark-tree-merge! "a merge takes a list of bookmarks, not ~s" datum))
  (for-each (lambda (bookmark) (require-bookmark 'bookmark-tree-merge! bookmark))
            datum)
  (%set-bookmark-tree-datum! tree
                             (merge-forms (%bookmark-tree-datum tree) datum))
  (save-when-filed! tree))

(define (merge-forms siblings incoming)
  (fold (lambda (form result) (merge-form result form)) siblings incoming))

(define (merge-form siblings form)
  (let* ((index (list-index (lambda (node) (same-slot? node form)) siblings))
         (existing (and index (list-ref siblings index))))
    (cond
      [(not index) (append siblings (list form))]
      [(bookmark-folder? form)
       (replace-at siblings
                   index
                   (cons* 'dir
                          (bookmark-folder-name existing)
                          (merge-forms (bookmark-folder-children existing)
                                       (bookmark-folder-children form))))]
      [else (replace-at siblings index form)])))

(define (bookmark-tree-delete! tree path)
  "Delete the bookmark at @var{path} in @var{tree} and return @var{tree}.

Deleting a folder deletes everything it holds: the children are inside its form, so
removing the form removes the subtree, which is what the file's own nesting means.
The root is not a bookmark and cannot be deleted.  The file is written at once.

@example
(bookmark-tree-delete! tree '(\"Lisp\"))
@end example"
  (require-tree 'bookmark-tree-delete! tree)
  (let ((segments (bookmark-path->list path)))
    (unless (pair? segments)
      (refuse 'bookmark-tree-delete!
              "the root of the bookmark tree is not a bookmark to delete"))
    (let ((node (bookmark-tree-find tree segments)))
      (unless node
        (refuse 'bookmark-tree-delete!
                "the bookmark tree holds no bookmark at ~a"
                (bookmark-path-label segments)))
      (update-folder! 'bookmark-tree-delete! tree (path-butlast segments)
                      (lambda (siblings)
                        (remove (lambda (child) (eq? child node)) siblings))))))

(define (bookmark-tree-rename! tree path name)
  "Rename the bookmark at @var{path} in @var{tree} to @var{name}, and return
@var{tree}.

Renaming a folder renames the path of everything it holds, because a path is the
names that lead to it: the children are not touched, they are simply reachable by
the new name.  Renaming a link sets what its rows say and leaves its address, its
date and its tags exactly as they were.  @var{name} may not be blank, a folder's
name may not contain a slash -- it is one path segment -- and it may not repeat the
name of a folder beside it.  The file is written at once.

@example
(bookmark-tree-rename! tree '(\"Lisp\") \"Scheme\")
@end example"
  (require-tree 'bookmark-tree-rename! tree)
  (unless (and (string? name) (not (string-null? (string-trim-both name))))
    (refuse 'bookmark-tree-rename!
            "a bookmark's name is a non-empty string, not ~s"
            name))
  (let* ((name (string-trim-both name))
         (segments (bookmark-path->list path)))
    (unless (pair? segments)
      (refuse 'bookmark-tree-rename!
              "the root of the bookmark tree has no name to change"))
    (let ((node (bookmark-tree-find tree segments)))
      (unless node
        (refuse 'bookmark-tree-rename!
                "the bookmark tree holds no bookmark at ~a"
                (bookmark-path-label segments)))
      (let ((parent (path-butlast segments)))
        (update-folder! 'bookmark-tree-rename! tree parent
                        (lambda (siblings)
                          (when (and (bookmark-folder? node)
                                  (string-contains name "/"))
                            (refuse 'bookmark-tree-rename!
                                    (string-append "a folder's name is one path "
                                                   "segment, so it may not contain "
                                                   "a slash: ~s")
                                    name))
                          (when (and (bookmark-folder? node)
                                  (any (lambda (child)
                                         (and (not (eq? child node))
                                           (bookmark-folder? child)
                                           (equal? (bookmark-folder-name child) name)))
                                       siblings))
                            (refuse 'bookmark-tree-rename!
                                    "the folder ~a already holds a folder called ~a"
                                    (bookmark-path-label parent)
                                    name))
                          (map (lambda (child)
                                 (if (eq? child node)
                                   (if (bookmark-folder? node)
                                     (cons* 'dir name (bookmark-folder-children node))
                                     (make-bookmark-link
                                      (bookmark-link-url node)
                                      #:name name
                                      #:added (link-keyword node #:added)
                                      #:tags (link-tags-or-false node)))
                                   child))
                               siblings)))))))

;; The tags a link form gives, or #f.  `bookmark-link-tags' answers #f for a link
;; with none and for one whose `#:tags' is not a list, and rebuilding a renamed
;; link must keep the second case as it was rather than drop it.
(define (link-tags-or-false link)
  (let ((tags (link-keyword link #:tags)))
    (and (list? tags) tags)))

(define (bookmark-tree-move! tree path destination)
  "Move the bookmark at @var{path} into the folder at @var{destination}, and return
@var{tree}.

@var{destination} is a folder path, so @code{\"\"}, @code{\"/\"} and @code{'()} all
name the root and @code{\"Work/lisp\"} names a folder inside another.  The moved
bookmark keeps its own name, address, date, tags and children; a folder keeps its
subtree, and because a path is the names that lead to it, moving a folder changes
the paths of everything inside it without touching any of them.  Moving a bookmark
into the folder it is already in changes nothing, moving a folder into itself or
into one of its own folders is refused (the tree would stop being a tree), and a
folder may not go where a folder of its name already is.  The file is written at
once.

@example
(bookmark-tree-move! tree '(\"https://example.org/\") \"Lisp\")
@end example"
  (require-tree 'bookmark-tree-move! tree)
  (let* ((segments (bookmark-path->list path))
         (destination (bookmark-path->list destination)))
    (unless (pair? segments)
      (refuse 'bookmark-tree-move!
              "the root of the bookmark tree is not a bookmark to move"))
    (let ((node (bookmark-tree-find tree segments))
          (target (and (pair? destination) (bookmark-tree-find tree destination))))
      (unless node
        (refuse 'bookmark-tree-move!
                "the bookmark tree holds no bookmark at ~a"
                (bookmark-path-label segments)))
      (when (and (pair? destination) (not (bookmark-folder? target)))
        (refuse 'bookmark-tree-move!
                "~a is not a folder to move ~a into"
                (bookmark-path-label destination)
                (bookmark-path-label segments)))
      (cond
        ;; Already there: the move would sort the bookmark to the end of the
        ;; folder, which is a change nobody asked for.
        [(equal? (path-butlast segments) destination) tree]
        [(and (bookmark-folder? node) (path-prefix? segments destination))
         (refuse 'bookmark-tree-move!
                 "the folder ~a cannot be moved into itself or into ~a"
                 (bookmark-path-label segments)
                 (bookmark-path-label destination))]
        [(and (bookmark-folder? node)
           (any (lambda (child)
                  (and (bookmark-folder? child)
                    (equal? (bookmark-folder-name child)
                            (bookmark-folder-name node))))
                (bookmark-folder-children target)))
         (refuse 'bookmark-tree-move!
                 "the folder ~a already holds a folder called ~a"
                 (bookmark-path-label destination)
                 (bookmark-folder-name node))]
        [else
          ;; Take the form out first and put it in second.  The destination path
          ;; still resolves after the removal because a folder may not be moved
          ;; inside itself, which is what the refusal above is for.
          (%set-bookmark-tree-datum!
           tree
           (update-at (without-node (%bookmark-tree-datum tree) segments node)
                      destination
                      (lambda (siblings) (append siblings (list node)))))
          (save-when-filed! tree)]))))

;; Whether A is a prefix of B: whether the folder A names holds the folder B names.
(define (path-prefix? a b)
  (and (<= (length a) (length b))
    (equal? a (list-head b (length a)))))

;; DATUM with NODE, which the caller found at SEGMENTS, taken out.  The walk does
;; not re-check that the folder is there: the caller looked a moment ago, and a
;; second walk that refused differently from the first would be two sentences for
;; one state.
(define (without-node datum segments node)
  (update-at datum
             (path-butlast segments)
             (lambda (siblings)
               (remove (lambda (child) (eq? child node)) siblings))))

(define* (bookmark-tree-attach! tree file
                                #:key (on-torn (lambda (message) #t)))
  "Point @var{tree} at @var{file}, taking the bookmarks @var{file} already holds
into it, and return @var{tree}.

A tree made by `make-bookmark-tree' has no file and lives in memory, which is how a
session starts: a browser must not read a person's disk merely to exist.  The first
command that changes such a tree attaches the file here, so the save that follows
writes what the file already held as well as what the session added -- reading
before writing is the one order that cannot lose a bookmark.  A file that is not
there adds nothing, and a torn one is reported through @var{on-torn} and left for
the next save to replace with the tree the session now holds.

@example
(bookmark-tree-attach! tree \"/home/someone/.local/share/anansi/bookmarks.scm\")
@end example"
  (require-tree 'bookmark-tree-attach! tree)
  (unless (and (string? file) (not (string-null? file)))
    (refuse 'bookmark-tree-attach!
            "a bookmark tree is attached to a file, not to ~s"
            file))
  (unless (procedure? on-torn)
    (refuse 'bookmark-tree-attach!
            "a torn-file reporter is a procedure, not ~s"
            on-torn))
  (let ((loaded (load-bookmarks #:file file #:on-torn on-torn)))
    (%set-bookmark-tree-datum! tree
                               (merge-forms (%bookmark-tree-datum tree)
                                            (%bookmark-tree-datum loaded)))
    (%set-bookmark-tree-file! tree file)
    tree))

;; ====== The file ======

(define (bookmark-file)
  "Return the bookmarks file a run uses when nothing names another, or @code{#f}.

The rule is the data one, because bookmarks are the person's data rather than
configuration or run state: @code{ANANSI_BOOKMARKS_FILE} when it names a file,
else @code{$XDG_DATA_HOME/anansi/bookmarks.scm}, else
@code{$HOME/.local/share/anansi/bookmarks.scm}.  A machine with none of the three
answers @code{#f}, and the caller decides whether that is a run without
persistence or a refusal -- this module never guesses a home directory.

@example
(bookmark-file)
@result{} \"/home/someone/.local/share/anansi/bookmarks.scm\"
@end example"
  (let ((named (getenv "ANANSI_BOOKMARKS_FILE"))
        (data (getenv "XDG_DATA_HOME"))
        (home (getenv "HOME")))
    (cond
      [(and named (not (string-null? named))) named]
      [(and data (not (string-null? data)))
       (string-append data "/anansi/bookmarks.scm")]
      [(and home (not (string-null? home)))
       (string-append home "/.local/share/anansi/bookmarks.scm")]
      [else #f])))

;; The sentence an exception's arguments spell, in the two shapes this module
;; catches: the operating system's ("No such file or directory") and the reader's
;; ("unexpected end of input").  Both arrive as a message template plus arguments.
(define (exception-sentence arguments fallback)
  (or (and (>= (length arguments) 2)
        (string? (cadr arguments))
        (false-if-exception (apply format #f (cadr arguments) (cddr arguments))))
    fallback))

;; Every datum the file at PATH holds, read and not evaluated.
(define (read-forms path)
  (catch 'system-error
         (lambda ()
           (call-with-input-file path
                                 (lambda (port)
                                   (set-port-encoding! port "UTF-8")
                                   (let loop ((forms '()))
                                     (let ((form (catch 'read-error
                                                        (lambda () (read port))
                                                        (lambda (key . arguments)
                                                          (refuse
                                                           'load-bookmarks
                                                           (string-append
                                                            "~a does not hold a readable "
                                                            "s-expression: ~a")
                                                           path
                                                           (exception-sentence
                                                            arguments
                                                            "the reader refused it"))))))
                                       (if (eof-object? form)
                                         (reverse forms)
                                         (loop (cons form forms))))))))
         (lambda (key . arguments)
           (refuse 'load-bookmarks
                   "~a cannot be read: ~a"
                   path
                   (exception-sentence arguments
                                       "the operating system refused it")))))

;; A value the file spells `(quote X)', which is how the writer spells a list:
;; `#:tags '(lisp web)'.  `read' answers the quote form and not the list, so a
;; reader that compared forms would see two spellings of one bookmark; this is the
;; one place the file's spelling becomes the value a tree holds.
(define (unquote-value value)
  (if (and (pair? value)
        (eq? (car value) 'quote)
        (pair? (cdr value))
        (null? (cddr value)))
    (cadr value)
    value))

;; FORM as the bookmark a tree holds: the same form with every quoted value read
;; back as the value it quotes, children included.
(define (normalize-bookmark form)
  (cond
    [(bookmark-folder? form)
     (cons* 'dir
            (bookmark-folder-name form)
            (map normalize-bookmark (bookmark-folder-children form)))]
    [(bookmark-link? form)
     (append (list 'url (bookmark-link-url form))
             (let loop ((rest (cddr form)))
               (if (null? rest)
                 '()
                 (cons (car rest)
                       (cons (unquote-value (cadr rest))
                             (loop (cddr rest)))))))]
    [else form]))

;; The bookmarks VALUE names, as a list of forms.  The file's writer spells them
;; `(list form ...)', a hand edit may quote a list instead, and a single form is a
;; list of one -- all three are read here, and anything else is refused by name.
(define (value->bookmarks value)
  (let ((raw (cond
               [(and (pair? value) (eq? (car value) 'list)) (cdr value)]
               [(and (pair? value) (eq? (car value) 'quote)) (cadr value)]
               [else value])))
    (cond
      [(null? raw) '()]
      [(bookmark-datum? raw) (list (normalize-bookmark raw))]
      [(and (list? raw) (every bookmark-datum? raw))
       (map normalize-bookmark raw)]
      [else
        (refuse 'load-bookmarks
                (string-append "the file's lenkesamler-bookmarks is not a list of "
                               "(dir ...) and (url ...) forms: ~s")
                value)])))

;; The bookmarks the definition in FORMS holds, refusing a file with no definition
;; by name: a file that defines no bookmarks is not an empty bookmarks file.
(define (forms->bookmarks forms)
  (let ((definition (find (lambda (form)
                            (and (pair? form)
                              (eq? (car form) 'define)
                              (pair? (cdr form))
                              (eq? (cadr form) 'lenkesamler-bookmarks)))
                          forms)))
    (unless definition
      (refuse 'load-bookmarks
              (string-append "the file defines no (define lenkesamler-bookmarks ...), "
                             "so it is not a lenkesamler bookmarks file")))
    (unless (and (pair? (cddr definition)) (null? (cdddr definition)))
      (refuse 'load-bookmarks
              (string-append "the file's lenkesamler-bookmarks definition is not one "
                             "value, so it is not a bookmarks file")))
    (value->bookmarks (caddr definition))))

;; The bookmarks the file at PATH holds, or a `bookmark-error' naming the file.
(define (bookmarks-of-file path)
  (forms->bookmarks (read-forms path)))

(define* (load-bookmarks #:key (file (bookmark-file))
                         (on-torn (lambda (message) #t)))
  "Return the bookmark tree the file @var{file} holds, or an empty one.

This is what a session calls at start, and it is deliberately forgiving in the two
ways a start must be: a file that is not there is an empty tree -- the first run of
a browser has no bookmarks -- and a file that cannot be read, holds no
@code{lenkesamler-bookmarks} definition or holds something that is not bookmark
data is *ignored rather than loaded*: the answer is an empty tree and @var{on-torn}
receives one sentence saying why.  The bad file is left where it is, because
overwriting it would destroy the only copy of what went wrong; the next save
replaces it, and `bookmark-tree-attach!' is the caller that says so out loud.

There is one reader and no second one: `forms->bookmarks' is what refuses a file by
name, so the sentence @var{on-torn} is handed is the one a strict caller would have
seen raised.

@example
(bookmark-tree-datum (load-bookmarks #:file \"missing.scm\"))
@result{} ()
@end example"
  (unless (procedure? on-torn)
    (refuse 'load-bookmarks
            "a torn-file reporter is a procedure, not ~s"
            on-torn))
  (cond
    [(not (and (string? file) (file-exists? file)))
     (make-bookmark-tree #:file (and (string? file) file))]
    [else
      (catch 'bookmark-error
             (lambda () (make-bookmark-tree #:file file
                                            #:datum (bookmarks-of-file file)))
             (lambda (key procedure message arguments data)
               (on-torn (apply format #f message arguments))
               (make-bookmark-tree #:file file)))]))

(define* (save-bookmarks tree #:key (file #f))
  "Write @var{tree} to @var{file} as a lenkesamler bookmarks file, and return the
path written.

The text is `bookmarks-source': lenkesamler's own writer when the pinned sibling is
on the load path, and the same format written here otherwise, so the browser's file
and @code{lenkesamler --file <ours>} cannot disagree.  It is written with
`write-atomic-file!' -- a temporary file in the same directory, mode 0600, renamed
over the destination -- so a reader sees the old tree or the new one, never a
half-written one, and no other user sees either.  The tree remembers the file, so a
later change writes to the same place.

@example
(save-bookmarks tree #:file \"bookmarks.scm\")
@result{} \"bookmarks.scm\"
@end example"
  (require-tree 'save-bookmarks tree)
  (let ((path (or file (%bookmark-tree-file tree))))
    (unless (and (string? path) (not (string-null? path)))
      (refuse 'save-bookmarks
              (string-append "the bookmark tree has no file to be saved to; name one, "
                             "or set ANANSI_BOOKMARKS_FILE, XDG_DATA_HOME or HOME")))
    (write-atomic-file! path (bookmarks-source (%bookmark-tree-datum tree)))
    (%set-bookmark-tree-file! tree path)
    path))
