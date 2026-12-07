;; navigisto -- the generic node tree, spec for `(navigisto tree)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M1-08's tree layer.  The visit tree, the bookmark tree and a site's
;; outline are all this shape (README.org, Section 4.5), so what is asserted here
;; is the shape itself: ids are minted and kept, parents link nodes that exist,
;; children come back in insertion order, and the canonical s-expression is a
;; round trip that loses neither a node nor a field nor an id.
;;
;; The round-trip test is the one the task's *done when* names: a tree goes
;; through `tree->sexp' and `sexp->tree' and comes back as the same tree.
;; Everything around it is what makes that sentence mean something -- a round trip
;; that kept the text but renumbered the nodes would pass a string comparison and
;; break every buffer cursor in the session.

(define-module (veritas unit tree)
  #:use-module (veritas veritas)
  #:use-module (navigisto tree)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; The sentence of the `tree-error' THUNK raised, or #f when it raised none.
;; `scm-error' throws a format string and its arguments, so the sentence a user
;; reads is what the properties match against.
(define (refusal-message thunk)
  (catch 'tree-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

;; A small tree used by most properties: one root, two children, one grandchild.
;;
;;   root
;;   ├── a
;;   │   └── b
;;   └── c
(define (sample-tree)
  (let* ((tree (make-tree #:kind 'navigisto-test))
         (root (tree-add! tree #f (list (cons 'name "root"))))
         (a (tree-add! tree (tree-node-id root) (list (cons 'name "a"))))
         (b (tree-add! tree (tree-node-id a) (list (cons 'name "b"))))
         (c (tree-add! tree (tree-node-id root) (list (cons 'name "c")))))
    (list tree root a b c)))

(define (ids nodes)
  (map tree-node-id nodes))

(define tree-suite
  (suite "the generic node tree: ids, parents, order and the s-expression"
    (test "an empty tree has a kind, version 1, no nodes and its first id ready"
      (let ((tree (make-tree #:kind 'navigisto-test)))
        (assert-true (tree? tree)
          #:name "make-tree returns a tree")
        (assert-equal #:expect 'navigisto-test
          #:got (tree-kind tree)
          #:name "the kind is the symbol the s-expression starts with")
        (assert-equal #:expect 1
          #:got (tree-version tree)
          #:name "the version is the only one this module writes")
        (assert-equal #:expect 0
          #:got (tree-node-count tree)
          #:name "there are no nodes yet")
        (assert-equal #:expect '()
          #:got (tree-roots tree)
          #:name "and no roots, as an empty list rather than #f")))

    (test "tree-add! mints ids, links parents and keeps insertion order"
      (let* ((parts (sample-tree))
             (tree (car parts))
             (root (list-ref parts 1))
             (a (list-ref parts 2))
             (b (list-ref parts 3))
             (c (list-ref parts 4)))
        (assert-equal #:expect '(1 2 3 4)
          #:got (map tree-node-id (list root a b c))
          #:name "ids are minted from 1 in the order nodes are added")
        (assert-equal #:expect 4
          #:got (tree-node-count tree)
          #:name "the count is every node, once")
        (assert-equal #:expect #f
          #:got (tree-node-parent root)
          #:name "the first node is a root")
        (assert-equal #:expect 1
          #:got (tree-node-parent a)
          #:name "a child names its parent's id")
        (assert-equal #:expect (list 1)
          #:got (ids (tree-roots tree))
          #:name "a single root is a single-rooted tree")
        (assert-equal #:expect '(2 4)
          #:got (ids (tree-children tree 1))
          #:name "children come back in the order they were added, not sorted")
        (assert-equal #:expect '(3)
          #:got (ids (tree-children tree 2))
          #:name "each node has its own children")
        (assert-equal #:expect '(1 2 3)
          #:got (ids (tree-path tree 3))
          #:name "the path starts at the root and ends at the node")
        (assert-equal #:expect '(1 2 3 4)
          #:got (ids (tree-subtree tree 1))
          #:name "a subtree is pre-order: the node, then each child's subtree")
        (assert-equal #:expect '(2 3)
          #:got (ids (tree-subtree tree 2))
          #:name "and a child's subtree starts at the child")
        (assert-equal #:expect 0
          #:got (tree-depth tree 1)
          #:name "a root is depth 0")
        (assert-equal #:expect 2
          #:got (tree-depth tree 3)
          #:name "a grandchild is depth 2")))

    (test "a node's fields are an ordered alist and its own to change"
      (let* ((tree (make-tree #:kind 'navigisto-test))
             (node (tree-add! tree #f (list (cons 'url "https://example.org/")
                                            (cons 'tags '(lisp web))))))
        (assert-equal #:expect '(url tags)
          #:got (map car (tree-node-fields node))
          #:name "the fields keep the order the module wrote them in")
        (assert-equal #:expect "https://example.org/"
          #:got (tree-node-field node 'url)
          #:name "a field is read by name")
        (assert-equal #:expect '(lisp web)
          #:got (tree-node-field node 'tags)
          #:name "a list of atoms is a field value")
        (assert-equal #:expect #f
          #:got (tree-node-field node 'missing)
          #:name "a field the node does not have is #f")
        (let ((fields (tree-node-fields node)))
          (set-cdr! (car fields) "changed")
          (assert-equal #:expect "https://example.org/"
            #:got (tree-node-field node 'url)
            #:name "the alist is a copy, so a reader cannot change the node"))))

    (test "a field can be set in place, and the setter shares nothing"
      (let* ((tree (make-tree #:kind 'navigisto-test))
             (node (tree-add! tree #f (list (cons 'url "https://example.org/")
                                            (cons 'title #f)))))
        (tree-set-field! node 'title "Example")
        (assert-equal #:expect "Example"
          #:got (tree-node-field node 'title)
          #:name "the field names the new value")
        (assert-equal #:expect '(url title)
          #:got (map car (tree-node-fields node))
          #:name "and keeps its place in the canonical order")
        (let ((value (tree-node-field node 'title)))
          (string-set! value 0 #\Z)
          (assert-equal #:expect "Example"
            #:got (tree-node-field node 'title)
            #:name "the accessor answers a copy, so a reader cannot change the node"))
        (assert-matches #:pattern (make-regexp "has no field")
          #:got (refusal-message
                 (lambda () (tree-set-field! node 'missing 1)))
          #:name "setting a field the node does not have is refused, not appended")
        (assert-matches #:pattern (make-regexp "node's own")
          #:got (refusal-message
                 (lambda () (tree-set-field! node 'id 2)))
          #:name "the node's own id is not a payload field")))

    (test "the tree shares no field pair or list with a caller"
      (let* ((tree (make-tree #:kind 'navigisto-test))
             (fields (list (cons 'url "https://example.org/")
                           (cons 'tags '(lisp web))))
             (node (tree-add! tree #f fields))
             (datum (tree->sexp tree))
             (clause (find (lambda (entry) (eq? (car entry) 'tags))
                           (cddr (caddr datum)))))
        (set-cdr! (car fields) "changed")
        (assert-equal #:expect "https://example.org/"
          #:got (tree-node-field node 'url)
          #:name "changing the alist after tree-add! leaves the node alone")
        (set-car! (cdr clause) 'changed)
        (assert-equal #:expect '(lisp web)
          #:got (tree-node-field node 'tags)
          #:name "changing the datum tree->sexp answered leaves the tree alone")))

    (test "a malformed tree is refused by name, not repaired"
      (let ((tree (make-tree #:kind 'navigisto-test)))
        (assert-matches #:pattern (make-regexp "parent 9 is not a node")
          #:got (refusal-message
                 (lambda () (tree-add! tree 9 (list (cons 'name "x")))))
          #:name "an unknown parent is refused with its id in the sentence")
        (assert-matches #:pattern (make-regexp "field id is the node's own")
          #:got (refusal-message
                 (lambda () (tree-add! tree #f (list (cons 'id 7)))))
          #:name "a node may not carry its own id as a field")
        (assert-matches #:pattern (make-regexp "twice")
          #:got (refusal-message
                 (lambda () (tree-add! tree #f (list (cons 'url "a")
                                                     (cons 'url "b")))))
          #:name "a field named twice is refused")
        (assert-matches #:pattern (make-regexp "atom or a list of atoms")
          #:got (refusal-message
                 (lambda () (tree-add! tree #f (list (cons 'bad (cons 1 2))))))
          #:name "an improper pair is not a field value")
        (assert-matches #:pattern (make-regexp "kind is a symbol")
          #:got (refusal-message
                 (lambda () (make-tree #:kind "navigisto-test")))
          #:name "a tree needs a symbol kind")
        (assert-matches #:pattern (make-regexp "holds no node 9")
          #:got (refusal-message (lambda () (tree-children tree 9)))
          #:name "asking for the children of a missing node is a refusal")
        (assert-matches #:pattern (make-regexp "positive whole number")
          #:got (refusal-message (lambda () (tree-node tree 0)))
          #:name "an id that could never exist is refused")))

    (test "tree->sexp writes the canonical adjacency list"
      (let* ((tree (car (sample-tree)))
             (sexp (tree->sexp tree)))
        (assert-equal
          #:expect
          '(navigisto-test
            (version 1)
            (node (id 1) (parent #f) (name "root"))
            (node (id 2) (parent 1) (name "a"))
            (node (id 3) (parent 2) (name "b"))
            (node (id 4) (parent 1) (name "c")))
          #:got sexp
          #:name "the kind, the version and one node per line, in insertion order")
        (assert-equal #:expect 'navigisto-test
          #:got (car sexp)
          #:name "the first element is the tree's kind")))

    (test "the tree round-trips through tree->sexp and sexp->tree"
      (let* ((tree (car (sample-tree)))
             (sexp (tree->sexp tree))
             (back (sexp->tree sexp)))
        (assert-true (tree? back)
          #:name "sexp->tree rebuilds a tree")
        (assert-equal #:expect (tree->sexp tree)
          #:got (tree->sexp back)
          #:name "the datum that comes back is the datum that went in")
        (assert-equal #:expect (tree-node-count tree)
          #:got (tree-node-count back)
          #:name "every node is there")
        (assert-equal #:expect '(1 2 3 4)
          #:got (ids (tree-subtree back 1))
          #:name "the ids and their order survive")
        (assert-equal #:expect "root"
          #:got (tree-node-field (tree-node back 1) 'name)
          #:name "a node's fields survive with their values")
        (assert-equal #:expect 2
          #:got (tree-node-parent (tree-node back 3))
          #:name "a parent link survives as the same id")
        (let ((next (tree-add! back 4 (list (cons 'name "next")))))
          (assert-equal #:expect 5
            #:got (tree-node-id next)
            #:name "the next id is one past the largest the file held"))))

    (test "an empty tree round-trips as itself"
      (let* ((tree (make-tree #:kind 'navigisto-test))
             (sexp (tree->sexp tree)))
        (assert-equal #:expect '(navigisto-test (version 1))
          #:got sexp
          #:name "the empty tree is a kind and a version, with no node clauses")
        (assert-equal #:expect 0
          #:got (tree-node-count (sexp->tree sexp))
          #:name "and comes back empty")))

    (test "sexp->tree refuses what a reader cannot trust"
      (let ((valid-node '(node (id 1) (parent #f) (name "a"))))
        (assert-matches #:pattern (make-regexp "starts with its kind")
          #:got (refusal-message (lambda () (sexp->tree '(1 2 3))))
          #:name "a datum with no kind symbol is refused")
        (assert-matches #:pattern (make-regexp "proper list")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree (cons 'navigisto-test
                                     (cons (list 'version 1) 5)))))
          #:name "a datum that is not a proper list is refused, not crashed on")
        (assert-matches #:pattern (make-regexp "proper list")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree '(navigisto-test (version 1)
                                                (node (id 1) . 5)))))
          #:name "a node entry that is not a proper list is refused too")
        (assert-matches #:pattern (make-regexp "version 1")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    '(navigisto-test (version 2) (node (id 1) (parent #f))))))
          #:name "a version this module does not read is refused")
        (assert-matches #:pattern (make-regexp "names the id 1 twice")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    (list 'navigisto-test
                          (list 'version 1)
                          valid-node
                          valid-node))))
          #:name "two nodes with one id are refused")
        (assert-matches #:pattern (make-regexp "parent 9")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    (list 'navigisto-test
                          (list 'version 1)
                          (list 'node (list 'id 1) (list 'parent 9))))))
          #:name "a parent that names no node in the file is refused")
        (assert-matches #:pattern (make-regexp "names no id")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    (list 'navigisto-test (list 'version 1)
                          (list 'node (list 'parent #f))))))
          #:name "a node without an id is refused")
        (assert-matches #:pattern (make-regexp "names no parent")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    (list 'navigisto-test (list 'version 1)
                          (list 'node (list 'id 1))))))
          #:name "a node that names no parent is refused, even for a root")
        (assert-matches #:pattern (make-regexp "cycle")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    (list 'navigisto-test
                          (list 'version 1)
                          (list 'node (list 'id 1) (list 'parent 2))
                          (list 'node (list 'id 2) (list 'parent 1))))))
          #:name "a parent cycle is refused, because it has no root")
        (assert-matches #:pattern (make-regexp "name and one value")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    (list 'navigisto-test (list 'version 1)
                          (list 'node (list 'id 1 2) (list 'parent #f))))))
          #:name "a clause with two values is refused")
        (assert-matches #:pattern (make-regexp "starts with the symbol node")
          #:got (refusal-message
                 (lambda ()
                   (sexp->tree
                    (list 'navigisto-test (list 'version 1)
                          (list 'leaf (list 'id 1) (list 'parent #f))))))
          #:name "a node entry that is not one is refused")))

    (test "a thousand nodes round-trip with their shape"
      ;; The 10k-node fixture and the identical-text assertion are M4-02's; this
      ;; is the v0 proof that the reader and the writer agree on a tree that is
      ;; big enough to have many branches and a shared id space.
      (let ((tree (make-tree #:kind 'navigisto-test)))
        (let loop ((index 0) (last #f))
          (unless (= index 1000)
            (let ((node (tree-add! tree
                                   (if (or (not last) (= 0 (modulo index 7)))
                                     #f
                                     (tree-node-id last))
                                   (list (cons 'index index)))))
              (loop (+ index 1) node))))
        (let ((back (sexp->tree (tree->sexp tree))))
          (assert-equal #:expect 1000
            #:got (tree-node-count back)
            #:name "all thousand nodes come back")
          (assert-equal #:expect (tree->sexp tree)
            #:got (tree->sexp back)
            #:name "with the same ids, parents, fields and order"))))))

(define (spec)
  (veritas-run tree-suite))
