;; anansi -- the browser's page tree, written out where a screen reader can read it.
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M7-03 asks for the chrome's accessible tree *and* a page tree export.  The
;; chrome's half is the window's: the tab strip is a tab list, the mode line and
;; the echo area are status regions, the prompt is a named group of rows, and
;; `host/crates/chrome/tests/native.rs` asserts all three with GTK's own test
;; helpers.
;;
;; This module is the other half that the core owns: the pages a browser has open,
;; as a tree rather than a picture.  Each tab in the strip is a node with its
;; parent, its title, its pin and lifecycle, whether it is expanded (it has
;; children in the strip), and the panes of its frame -- each pane's focus, its
;; scroll and the buffer it shows.  A screen reader can walk that; so can a test,
;; and so can a person reading the file.
;;
;; *Why a file and not a widget.*  The page's *content* tree is the engine's and
;; travels as `view.command accessibility-tree' (the engine capability matrix: both real engines
;; export one since v1.1.8 -- WebKit from the AT-SPI bus, Chromium from CEF's
;; accessibility handler).  The
;; page *tree* -- which pages exist, where they are and what they show -- is the
;; core's, and the core has no window to draw it in: the window is a process of
;; its own (ADR-043).  An export file is the same shape outline-file and
;; session-file already use, with the same envelope (a version and a digest over
;; the written datum), so a reader can tell a complete file from a torn one and a
;; later version can refuse what it does not understand.
;;
;; *What is deliberately not here.*  No path resolution and no environment
;; variable in the datum's meaning; the tree is a value the session hands over
;; (`session-page-tree'), the digest is `(anansi sha256)'s and the atomic write is
;; `(anansi file)'s.  Nothing here knows about tabs, buffers or windows: it
;; writes and reads bytes, which is what makes it testable without a session.

(define-module (anansi page-tree)
  #:declarative? #t
  #:use-module (anansi file)
  #:use-module (anansi sha256)
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-13)
  #:export (page-tree-version
            page-tree-datum
            page-tree-text
            write-page-tree!
            default-page-tree-file))

;; The envelope version this module writes.  The tree *datum* has a version of
;; its own (`(version 1)' inside the tree) and the two move independently: the
;; envelope is a file shape, the tree is the value a session produced.
(define %version
  1)

(define (page-tree-version)
  "Return the page tree file version this module writes.

Version 1 is the envelope: a version, a digest over the tree's written text and
the tree itself.

@example
(page-tree-version)
@result{} 1
@end example"
  %version)

(define (refuse procedure message . arguments)
  (apply scm-error 'page-tree-error procedure message arguments (list #f)))

(define (tree-text tree)
  (with-output-to-string (lambda () (write tree))))

(define (require-tree procedure tree)
  (unless (and (pair? tree) (eq? (car tree) 'anansi-page-tree))
    (refuse procedure "a page tree datum starts with anansi-page-tree, not ~s" tree)))

(define (page-tree-datum tree)
  "Return @var{tree} as the file envelope holds it.

The envelope is @code{(anansi-page-tree-file (version 1) (digest
\"sha256:...\") (tree TREE))}, with the digest over the tree datum's written
text.  It is a value, not text, so a test compares it whole and the writer
decides how it is spelled.

@example
(car (page-tree-datum (list 'anansi-page-tree '(version 1))))
@result{} anansi-page-tree-file
@end example"
  (require-tree 'page-tree-datum tree)
  (list 'anansi-page-tree-file
        (list 'version %version)
        (list 'digest (sha256-file-digest (tree-text tree)))
        (list 'tree tree)))

(define %header
  (string-append
   ";; anansi page tree -- version " (number->string %version) ".\n"
   ";;\n"
   ";; The pages this browser has open, as a tree a screen reader can walk:\n"
   ";; each tab, its children in the strip, and each pane's buffer.\n"))

(define (page-tree-text tree)
  "Return @var{tree} as the complete text of a page tree file.

The header, a blank line, the envelope datum written with @code{write} and a
newline: the digest covers the exact text, so a formatter that reflowed the
datum would make the file unreadable by the reader that checks it.

@example
(string-prefix? \";; anansi page tree\" (page-tree-text tree))
@result{} #t
@end example"
  (string-append %header
                 "\n"
                 (with-output-to-string
                   (lambda () (write (page-tree-datum tree))))
                 "\n"))

(define (write-page-tree! path tree)
  "Write @var{tree} to @var{path} atomically and return @var{path}.

Mode 0600 through the shared writer: the page tree names the pages a person has
open, and another user on the machine has no business reading them.  A failed
write leaves the previous file untouched rather than a torn one.

@example
(write-page-tree! \"/tmp/page-tree.scm\" tree)
@end example"
  (unless (string? path)
    (refuse 'write-page-tree! "a page tree file name is a string, not ~s" path))
  (require-tree 'write-page-tree! tree)
  (write-atomic-file! path (page-tree-text tree)))

;; A machine with neither variable answers #f, and the caller decides whether
;; that is a run without an export or a refusal -- the rule `outline-file' and
;; `session-file' already follow.
(define (default-page-tree-file)
  "Return the page tree file a session writes when nothing names another.

The rule is the XDG state one, beside the session and the history:
@code{$XDG_STATE_HOME/anansi/page-tree.scm}, or
@code{$HOME/.local/state/anansi/page-tree.scm} when the variable is unset.  A
machine with neither variable answers @code{#f}, and the caller decides whether
that is a run without an export or a refusal.

@example
(default-page-tree-file)
@result{} \"/home/someone/.local/state/anansi/page-tree.scm\"
@end example"
  (let ((state (getenv "XDG_STATE_HOME"))
        (home (getenv "HOME")))
    (cond
      [(and state (not (string-null? state)))
       (string-append state "/anansi/page-tree.scm")]
      [(and home (not (string-null? home)))
       (string-append home "/.local/state/anansi/page-tree.scm")]
      [else #f])))
