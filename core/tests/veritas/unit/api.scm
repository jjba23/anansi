;; navigisto -- the core's public surface, spec for `(navigisto api)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the one module user code is allowed to import.
;;
;; Four properties, of which the last two are gates.  The module publishes the
;; version as a procedure; the version has the shape of a release; the version
;; equals the one the workspace names in `Cargo.toml'; and the export list is
;; exactly the one M0-01 promised, so an accidental addition to the public
;; surface fails here rather than shipping (README.org, invariant 10).
;;
;; The expected version is never written in this file.  The drift gate reads
;; `Cargo.toml' -- the suite runs with the repository root as the working
;; directory -- and compares what the two say, so a version bump changes the
;; test by changing the tree.  When the file, the table or the key is missing,
;; the gate reports a failure with a sentence saying which of them is gone: a
;; drift test that cannot see what it compares against must not pass.

(define-module (veritas unit api)
  #:use-module (veritas veritas)
  #:use-module (navigisto api)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 rdelim)
  #:export (spec))

;; The file the host takes its version from, relative to the repository root.
(define %cargo-file
  "Cargo.toml")

;; A table header: `[name]'.  A `[[name]]' array of tables is not a table this
;; module reads, so the name is not allowed to contain a bracket.
(define %table-header-regexp
  (make-regexp "^\\[([^][]*)\\]"))

;; The key the workspace's own version is written as.
(define %version-line-regexp
  (make-regexp "^version[ \t]*=[ \t]*\"([^\"]*)\""))

;; The shape of a release: three numeric components, nothing else.  The version
;; is read as the workspace's, so a pre-release suffix would have to be added
;; here as well, deliberately.
(define %release-regexp
  (make-regexp "^[0-9]+\\.[0-9]+\\.[0-9]+$"))

(define (sorted-names module)
  "Return every name the public interface of @var{module} exports, sorted.

Sorting is what lets a test compare the export list as a list: the order an
interface is walked in is not part of any contract, and a failure should name
the set, not the walk."
  (sort (module-map (lambda (name variable)
                      name)
                    (module-public-interface module))
        (lambda (left right)
          (string<? (symbol->string left)
                    (symbol->string right)))))

(define (core-module)
  "Return the module @code{(navigisto api)}, or @code{#f} when it does not load."
  (catch #t
         (lambda () (resolve-module '(navigisto api)))
         (lambda (key . arguments) #f)))

(define (published-names)
  "Return the names @code{(navigisto api)} exports, or @code{#f} when it does not load."
  (let ((module (core-module)))
    (and module
      (module-public-interface module)
      (sorted-names module))))

(define (published-version)
  "Return what @code{(navigisto api)} publishes as @code{navigisto-version}.

The binding is taken at run time instead of from this file's import.  The core
is a declarative module, so the compiler may inline the imported procedure and
its constant, and a cached compiled copy of this spec would then keep answering
with the version the tree had when it was compiled.  In a drift gate a stale
answer is a wrong answer, so the value is looked up afresh."
  (let* ((module (core-module))
         (names (and module (published-names))))
    (and names
      (memq 'navigisto-version names)
      (module-ref module 'navigisto-version))))

(define (reported-version)
  "Return the version the published procedure answers, or @code{#f} if it cannot."
  (let ((version (published-version)))
    (and (procedure? version)
      (version))))

(define (table-name line)
  "Return the name in @var{line} when it opens a table, or @code{#f}."
  (let ((match (regexp-exec %table-header-regexp line)))
    (and match (match:substring match 1))))

(define (version-key line)
  "Return the version in @var{line} when it is a @code{version} key, or @code{#f}."
  (let ((match (regexp-exec %version-line-regexp line)))
    (and match (match:substring match 1))))

(define (all-lines port)
  "Return every line @var{port} holds, in order."
  (let loop ((line (read-line port)) (lines '()))
    (if (eof-object? line)
      (reverse lines)
      (loop (read-line port) (cons line lines)))))

(define (after-table lines name)
  "Return @var{lines} from the header of table @var{name} on, or the empty list."
  (cond
    [(null? lines) '()]
    [(equal? name (table-name (car lines))) (cdr lines)]
    [else (after-table (cdr lines) name)]))

(define (until-table lines)
  "Return @var{lines} up to the next table header."
  (cond
    [(null? lines) '()]
    [(table-name (car lines)) '()]
    [else (cons (car lines) (until-table (cdr lines)))]))

(define (first-version-key lines)
  "Return the version in the first of @var{lines} that is a @code{version} key."
  (if (null? lines)
    #f
    (or (version-key (car lines))
      (first-version-key (cdr lines)))))

(define (workspace-version-in port)
  "Return the version key of the @code{[workspace.package]} table @var{port} reads.

The table is found by its header and left at the next one, so a version key in
any other table -- a dependency's pin, a crate's own -- is passed over."
  (first-version-key
   (until-table (after-table (all-lines port) "workspace.package"))))

(define (cargo-workspace-version)
  "Return the version named in the repository's @code{Cargo.toml}.

The version is the first @code{version = \"...\"} key inside the
@code{[workspace.package]} table.  @code{#f} means there is nothing to compare
the core against: the file is not there, it has no such table, or the table has
no such key."
  (and (file-exists? %cargo-file)
    (call-with-input-file %cargo-file workspace-version-in)))

(define api-suite
  (suite "the core's public surface"
    (test "the module publishes the version as a procedure"
      (let ((module (core-module))
            (names (published-names)))
        (assert-true (and module #t)
          #:name "(navigisto api) resolves to a module")
        (assert-true (and names (memq 'navigisto-version names) #t)
          #:name "navigisto-version is exported")
        (assert-equal #:expect #t
          #:got (procedure? navigisto-version)
          #:name "navigisto-version is a procedure, not a string")))
    (test "the version has the shape of a release"
      (assert-matches #:pattern %release-regexp
        #:got (reported-version)
        #:name "the version is MAJOR.MINOR.PATCH, three numbers"))
    (test "the version is the one the workspace names"
      (let ((workspace-version (cargo-workspace-version)))
        (assert-true (and workspace-version #t)
          #:name
          "Cargo.toml names a version in [workspace.package]")
        (assert-equal #:expect workspace-version
          #:got (reported-version)
          #:name
          "the core reports what the workspace names")))
    (test "the module exports nothing else at M0-01"
      (let ((names (published-names)))
        (assert-length #:expect 1
          #:got names
          #:name "the module exports exactly one name")
        (assert-equal #:expect '(navigisto-version)
          #:got names
          #:name "that one name is navigisto-version")))))

(define (spec)
  (veritas-run api-suite))
