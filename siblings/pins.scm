;; anansi -- a keyboard-driven browser whose policy is Guile Scheme
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The pinned siblings (README.md, the roadmap, task M4-01; the sibling rules).
;;
;; `lenkesamler' and `araneola' are anansi's two sibling libraries: bookmarks
;; and crawling.  The sibling rules' rule is *pinned, not vendored*: the tag and the
;; commit are written down here, `manifest.scm', `guix.scm' and `flake.nix'
;; repeat the tag, and `maak siblings' fails when they disagree or when a
;; checkout sits on another commit.  Nothing is copied into this tree; a
;; checkout lives in `siblings/checkouts/', which git ignores.
;;
;; This module is deliberately data and pure predicates.  It does no I/O and
;; runs no git: `scripts/siblings.scm' supplies the probes that read a real
;; checkout, which is what lets a test prove that a mismatch is a finding
;; without a network and without a repository.
;;
;; The `modules' field is what M4-01's *done when* means by "the upstream tests
;; we depend on": the modules anansi consumes, named as they are imported, so a
;; reader can see the contract a pin is guarding.

(define-module (siblings pins)
  #:declarative? #t
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (sibling-pins
            sibling-pin
            sibling-pin?
            pin-name
            pin-url
            pin-tag
            pin-commit
            pin-modules
            pin-directory
            pin-findings
            mention-findings
            pin-file-findings))

;; The pins.  A pin is an alist so that `manifest.scm', a test and a report can
;; all read the same datum without importing a record type.
;;
;; `commit' is the full forty-character object name of `tag' in the upstream
;; repository, not a short prefix: a short prefix is ambiguous in principle and
;; a tag can be moved, so the commit is what a checkout is compared against.
(define %pins
  '(((name . "lenkesamler")
     (url . "https://github.com/jjba23/lenkesamler")
     (tag . "v0.2.7")
     (commit . "eff5d2fda17527aa96efc3142ae96a08c2310216")
     (modules . ("lenkesamler prelude"
                 "lenkesamler renderer scheme"
                 "lenkesamler importer"
                 "lenkesamler importer netscape"
                 "lenkesamler importer json"
                 "lenkesamler checker")))
    ((name . "araneola")
     (url . "https://github.com/jjba23/araneola")
     (tag . "v0.2.20")
     (commit . "1721ad66ffe79c6df4cfc105a5a61852babcd1c6")
     (modules . ("araneola url"
                 "araneola http"
                 "araneola html"
                 "araneola robots"
                 "araneola sitemap")))))

;; The three files that must repeat a pin's tag: a manifest, a package and a
;; dev shell each install what they name, and a pin that only one of them knows
;; is a dependency the other two would resolve differently.
(define %pin-files
  '("manifest.scm" "guix.scm" "flake.nix"))

(define (sibling-pins)
  "Return the pinned sibling libraries, as alists.

Each pin carries @code{name}, @code{url}, @code{tag}, @code{commit} and
@code{modules}.  The list is the truth @code{manifest.scm}, @code{guix.scm},
@code{flake.nix} and @code{maak siblings} are checked against; a later sibling
is one entry, not a second mechanism.

@example
(map pin-name (sibling-pins))
@result{} (\"lenkesamler\" \"araneola\")
@end example"
  (map (lambda (pin) (map (lambda (entry) (cons (car entry) (cdr entry))) pin))
       %pins))

(define (sibling-pin name)
  "Return the pin named @var{name}, or @code{#f}.

@var{name} is the sibling's module prefix -- @code{\"lenkesamler\"} or
@code{\"araneola\"} -- because that is what a checkout directory and a report
call it.  A name no pin holds is @code{#f}, so a caller asks once."
  (find (lambda (pin) (equal? (pin-name pin) name)) (sibling-pins)))

(define (sibling-pin? value)
  "Return @code{#t} when @var{value} is a pin.

A pin is an alist with a string @code{name}, @code{url}, @code{tag} and
@code{commit}, and a list of module names."
  (and (list? value)
    (every (lambda (key)
             (let ((entry (assq key value)))
               (and entry (string? (cdr entry)))))
           '(name url tag commit))
    (let ((modules (assq 'modules value)))
      (and modules
        (list? (cdr modules))
        (every string? (cdr modules))))))

(define (require-pin procedure value)
  (unless (sibling-pin? value)
    (scm-error 'siblings-error procedure
               "a sibling pin is expected here, not ~s" (list value) #f))
  value)

(define (pin-name pin)
  "Return @var{pin}'s name, the sibling's module prefix.

The name is the checkout directory's name and the word a finding begins with, so
a report about a wrong commit says which library it is about."
  (cdr (assq 'name (require-pin 'pin-name pin))))

(define (pin-url pin)
  "Return @var{pin}'s repository URL, as @code{maak siblings-fetch} clones it."
  (cdr (assq 'url (require-pin 'pin-url pin))))

(define (pin-tag pin)
  "Return @var{pin}'s release tag, as the sibling's own release names it.

The tag is what a person reads and what @code{manifest.scm}, @code{guix.scm} and
@code{flake.nix} repeat; @code{pin-commit} is what a checkout is compared to,
because a tag can be moved and a commit cannot."
  (cdr (assq 'tag (require-pin 'pin-tag pin))))

(define (pin-commit pin)
  "Return @var{pin}'s commit, the full object name the tag pointed at.

A checkout is correct when its @code{HEAD} is this commit; a short prefix is not
enough, because two commits can share one."
  (cdr (assq 'commit (require-pin 'pin-commit pin))))

(define (pin-modules pin)
  "Return the sibling modules anansi consumes from @var{pin}, as name strings.

The names are the modules the wrapper imports and the smoke tests exercise; they
are what @emph{the upstream tests we depend on} means in M4-01's *done when*."
  (list-copy (cdr (assq 'modules (require-pin 'pin-modules pin)))))

(define (pin-directory pin)
  "Return where @var{pin}'s checkout lives, relative to the tree's root.

The directory is @code{siblings/checkouts/<name>} and git ignores it: the
checkout is a pin, not a copy in this tree (the sibling rules, rule 2)."
  (string-append "siblings/checkouts/" (pin-name pin)))

;; ====== Checking a checkout ======

;; A finding is one sentence a person can act on.  The procedures below take
;; their probes as arguments instead of running git, so a test can hand them a
;; checkout that is wrong in exactly one way and read the sentence back.
(define (finding template . arguments)
  (apply format #f template arguments))

(define* (pin-findings pins #:key (commit-probe (lambda (name) #f))
                       (tag-probe (lambda (name) #f)))
  "Return the findings for a set of checkouts, each a sentence.

@var{pins} is a list of pins, and the two probes answer what a checkout says
about itself: @var{commit-probe} returns its @code{HEAD} object name and
@var{tag-probe} the tag that points at it, or @code{#f} when the checkout is not
there.  A checkout that is not there is a skip rather than a finding, because a
fresh checkout has no siblings and @code{maak ci} must still run offline.

A wrong commit and a wrong tag are two findings, not one: a checkout can sit on
the right commit under the wrong tag, and that is a pin file that lies about
which release it is."
  (append-map
   (lambda (pin)
     (let* ((name (pin-name pin))
            (expected (pin-commit pin))
            (actual (commit-probe name)))
       (if actual
         (let ((tag (tag-probe name)))
           (append
            (if (equal? actual expected)
              '()
              (list (finding "~a: the checkout is at ~a, and the pin is ~a (~a)"
                             name actual expected (pin-tag pin))))
            (if (equal? tag (pin-tag pin))
              '()
              (list (finding "~a: the checkout is at tag ~a, and the pin is ~a"
                             name
                             (or tag "no tag")
                             (pin-tag pin))))))
         '())))
   pins))

(define* (mention-findings pins #:key (file-text (lambda (path) #f)))
  "Return the findings for the files that must repeat each pinned tag.

@var{file-text} answers a file's contents, or @code{#f} when it is not there.
Every path in @code{manifest.scm}, @code{guix.scm} and @code{flake.nix} must
name each pin's tag: a dependency one file resolves and another does not is the
drift the sibling rules call *no silent drift*.  A file that is missing is itself a
finding, because the pin check must not pass by reading nothing."
  (append-map
   (lambda (path)
     (let ((text (file-text path)))
       (if text
         (append-map
          (lambda (pin)
            (if (string-contains text (pin-tag pin))
              '()
              (list (finding "~a does not name ~a's pin ~a"
                             path
                             (pin-name pin)
                             (pin-tag pin)))))
          pins)
         (list (finding "~a is missing, so its sibling pins cannot be checked"
                        path)))))
   %pin-files))

(define* (pin-file-findings pins #:key (file-text (lambda (path) #f)))
  "Return every finding about the pin file's own consistency.

Two pins with one name, a tag that is not a release-shaped string, a commit that
is not forty lower-case hexadecimal characters: a pin file that is wrong about
itself would make every other check a guess."
  (let ((names (map pin-name pins)))
    (append
     (let loop ((rest names) (seen '()) (out '()))
       (cond
         [(null? rest) (reverse out)]
         [(member (car rest) seen)
          (loop (cdr rest)
                seen
                (cons (finding "the pin file names ~a twice" (car rest)) out))]
         [else (loop (cdr rest) (cons (car rest) seen) out)]))
     (append-map
      (lambda (pin)
        (let ((name (pin-name pin))
              (tag (pin-tag pin))
              (commit (pin-commit pin)))
          (append
           (if (and (> (string-length tag) 1)
                 (char=? (string-ref tag 0) #\v))
             '()
             (list (finding "~a: ~s is not a release tag (it starts with v)" name tag)))
           (if (and (= (string-length commit) 40)
                 (string-every (lambda (character)
                                 (or (char-numeric? character)
                                   (memv character '(#\a #\b #\c #\d #\e #\f))))
                               commit))
             '()
             (list (finding "~a: ~s is not a full lower-case commit" name commit))))))
      pins))))
