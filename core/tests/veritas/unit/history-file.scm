;; anansi -- the visit tree on disk, spec for `(anansi sha256)' and
;; `(anansi history-file)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M4-02's *done when* has two halves, and both are below: a 10k-node fixture
;; round-trips identically, and a torn write is detected and ignored rather than
;; loaded.  The rest is what makes those two mean something -- the FIPS vectors
;; for the digest, the mode of the file, the atomic temporary, the refusals -- so
;; that a green run says the writer cannot quietly lose a node.
;;
;; The 10k tree is built here rather than shipped as a fixture: the shape is the
;; point (branches, duplicate URLs, titles with quotes and non-ASCII), and a
;; generator that makes it is easier to read than a file that has it.
;;
;; Each test's body is a named procedure.  A suite is a list of `test' forms and
;; a `test' is one expression; keeping the expressions short is what makes a
;; missing parenthesis a compile error at the top of a helper rather than a suite
;; that silently holds three tests instead of nine.

(define-module (veritas unit history-file)
  #:use-module (veritas veritas)
  #:use-module (anansi sha256)
  #:use-module (anansi tree)
  #:use-module (anansi history)
  #:use-module (anansi history-file)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-60)
  #:export (spec))

;; The environment's temporary directory when it names one, else /tmp.
(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

;; A directory nothing else is using, removed with everything in it afterwards.
;;
;; The cleanup is a `catch', not a `dynamic-wind': Veritas runs a suite's
;; children as fibers, and a fiber suspends by unwinding -- so a wind's
;; after-guard would delete the directory the moment a test did any I/O, and the
;; write would then fail with a chmod of a file that had just vanished.  The
;; same rule is why the core closes its socket with `catch' rather than a wind.
(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-history-file-"
                             (symbol->string (gensym "history-"))
                             "-"
                             (number->string (getpid))
                             "-"
                             (number->string (current-time)))))
    (mkdir path)
    (define (cleanup)
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (let ((entry (string-append path "/" name)))
                      (when (file-exists? entry) (delete-file entry)))))
                (scandir path)))
    (catch #t
           (lambda ()
             (let ((result (thunk path)))
               (cleanup)
               result))
           (lambda (key . arguments)
             (cleanup)
             (apply throw key arguments)))))

;; The sentence of the `history-file-error' THUNK raises, or #f when it raises none.
;; TEXT with the first NEEDLE replaced by REPLACEMENT.
(define (replace-once text needle replacement)
  (let ((at (string-contains text needle)))
    (if at
      (string-append (substring text 0 at)
                     replacement
                     (substring text (+ at (string-length needle))
                                (string-length text)))
      text)))

(define (refusal-message thunk)
  (catch 'history-file-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; A tree with BRANCHES branches under the root and VISITS visits in each, with
;; duplicate URLs, a title holding a quote, and a title outside ASCII.  Ids are
;; the tree's own, so a round trip that renumbered anything would fail the
;; comparison of `history->sexp'.
(define* (a-large-history #:key (branches 100) (visits 100))
  (let ((history (make-history)))
    (history-visit! history #f "https://example.org/start"
                    #:title "Start: \"the beginning\""
                    #:engine "chromium"
                    #:at 1000
                    #:merge? #f)
    (let branch-loop ((branch 0))
      (when (< branch branches)
        (let* ((parent (history-visit! history 1
                                       (format #f "https://example.org/branch/~a"
                                               branch)
                                       #:title (if (even? branch)
                                                 (format #f "Branch ~a — 日本語" branch)
                                                 #f)
                                       #:engine "chromium"
                                       #:at (+ 1001 branch)))
               (parent-id (history-node-id parent)))
          (let visit-loop ((visit 0))
            (when (< visit visits)
              (history-visit! history parent-id
                              ;; Every tenth visit repeats a URL: a history has
                              ;; duplicates, and the file must keep both nodes.
                              (if (zero? (modulo visit 10))
                                "https://example.org/same"
                                (format #f "https://example.org/branch/~a/~a"
                                        branch visit))
                              #:title (if (zero? (modulo visit 7))
                                        (format #f "A \"quoted\" title ~a" visit)
                                        #f)
                              #:engine "chromium"
                              #:at (+ 2000 branch visit)
                              #:merge? #f)
              (visit-loop (+ visit 1))))
          (branch-loop (+ branch 1)))))
    history))

;; ====== The tests ======

(define (sha-256-vectors)
  (assert-equal #:expect
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    #:got (sha256-hex "")
    #:name "the empty message")
  (assert-equal #:expect
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    #:got (sha256-hex "abc")
    #:name "abc")
  (assert-equal #:expect
    "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
    #:got (sha256-hex "The quick brown fox jumps over the lazy dog")
    #:name "a sentence that crosses a block boundary")
  (assert-equal #:expect
    "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
    #:got (sha256-hex (make-string 1000000 #\a))
    #:name "a megabyte, the length field's high word")
  (assert-equal #:expect (string-append "sha256:" (sha256-hex "x"))
    #:got (sha256-file-digest "x")
    #:name "a file digest names its algorithm"))

(define (a-ten-thousand-node-tree-round-trips)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/history.scm"))
            (history (a-large-history))
            (before (history->sexp history)))
       (assert-equal #:expect 10101
         #:got (tree-node-count history)
         #:name "the fixture is ten thousand and one nodes")
       (write-history-file! path history)
       ;; The writer stores UTF-8.  Force the reader's default encoding to
       ;; ASCII, as a forked test worker may have it, and require the titles
       ;; outside ASCII to survive: a reader that trusted the locale would
       ;; turn them into mojibake and then refuse its own file's digest.
       (assert-equal #:expect before
         #:got (with-fluid* %default-port-encoding "ANSI_X3.4-1968"
                            (lambda () (history->sexp (read-history-file path))))
         #:name "the tree that comes back is the tree that went in")))))

(define (the-file-is-0600-and-leaves-no-temporary)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/history.scm"))
            (history (a-large-history #:branches 1 #:visits 1)))
       (write-history-file! path history)
       (assert-equal #:expect #o600
         #:got (bitwise-and (stat:mode (stat path)) #o777)
         #:name "a visit tree is readable only by its owner")
       (assert-false (file-exists? (string-append path ".tmp"))
         #:name "the temporary file was renamed, not left beside it")
       (write-history-file! path history)
       (assert-true (file-exists? path)
         #:name "a second write replaces the file")))))

(define (a-torn-write-is-ignored)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/history.scm"))
            (history (a-large-history #:branches 2 #:visits 2))
            (text (history-file-text history))
            (torn (substring text 0 (- (string-length text) 60))))
       (write-atomic-file! path torn)
       (assert-true (and (refusal-message (lambda () (read-history-file path))) #t)
         #:name "the strict reader refuses the truncated file")
       (assert-equal #:expect 0
         #:got (tree-node-count (load-history-file path))
         #:name "a session starts with an empty history instead")
       (assert-true (file-exists? path)
         #:name "the bad file is left where it is, not overwritten")))))

(define (a-changed-tree-is-refused)
  (call-with-temporary-directory
   (lambda (directory)
     (let* ((path (string-append directory "/history.scm"))
            (history (a-large-history #:branches 1 #:visits 1))
            (text (history-file-text history))
            ;; Change the URL inside the tree, after the digest was computed:
            ;; exactly what a hand edit or a bad merge looks like.
            (tampered (replace-once text
                                    "https://example.org/start"
                                    "https://example.org/evel")))
       (write-atomic-file! path tampered)
       (let ((message (refusal-message (lambda () (read-history-file path)))))
         (assert-true (and message (string-contains message "digest") #t)
           #:name "the sentence names the digest"))))))

(define (an-envelope-of-another-shape-is-refused)
  (assert-true
    (and (refusal-message
          (lambda ()
            (file-datum->history
             (list 'anansi-history-file
                   (list 'version 2)
                   (list 'digest (string-append "sha256:" (make-string 64 #\0)))
                   (list 'tree '(anansi-history (version 1)))))))
      #t)
    #:name "version 2 is a file this build does not read")
  (assert-true
    (and (refusal-message
          (lambda () (file-datum->history '(anansi-history (version 1)))))
      #t)
    #:name "a bare tree is not a history file")
  (assert-true
    (and (refusal-message
          (lambda ()
            (file-datum->history
             '(anansi-history-file
               (version 1)
               (digest "not-a-digest")
               (tree (anansi-history (version 1)))))))
      #t)
    #:name "a digest that is not sha256: and 64 hex digits is refused"))

(define (trailing-data-is-refused)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((path (string-append directory "/history.scm")))
       (write-atomic-file!
        path
        (string-append (history-file-text (a-large-history #:branches 0 #:visits 0))
                       "(anansi-history (version 1))\n"))
       (assert-true (and (refusal-message (lambda () (read-history-file path))) #t)
         #:name "trailing data is not a second history")))))

(define (a-missing-file-is-an-empty-history)
  (call-with-temporary-directory
   (lambda (directory)
     (let ((path (string-append directory "/nothing-here.scm")))
       (assert-equal #:expect 0
         #:got (tree-node-count (load-history-file path))
         #:name "the first run of a browser has no history")))))

(define (the-default-file-follows-xdg)
  (let ((state (getenv "XDG_STATE_HOME"))
        (home (getenv "HOME")))
    (define (restore)
      (if state (setenv "XDG_STATE_HOME" state) (unsetenv "XDG_STATE_HOME"))
      (if home (setenv "HOME" home) (unsetenv "HOME")))
    (catch #t
           (lambda ()
             (setenv "XDG_STATE_HOME" "/state")
             (assert-equal #:expect "/state/anansi/history.scm"
               #:got (default-history-file)
               #:name "XDG_STATE_HOME wins")
             (setenv "XDG_STATE_HOME" "")
             (setenv "HOME" "/home/someone")
             (assert-equal #:expect "/home/someone/.local/state/anansi/history.scm"
               #:got (default-history-file)
               #:name "HOME's state directory is the fallback")
             (restore))
           (lambda (key . arguments)
             (restore)
             (apply throw key arguments)))))

(define history-file-suite
  (suite "a visit tree is a file, and the file refuses to be a different tree"
    #:concurrent? #f
    (test "SHA-256 answers the FIPS 180-4 vectors"
      (sha-256-vectors))
    (test "a ten-thousand-node tree round-trips identically"
      (a-ten-thousand-node-tree-round-trips))
    (test "the file is mode 0600 and writing it leaves no temporary behind"
      (the-file-is-0600-and-leaves-no-temporary))
    (test "a torn write is detected and ignored rather than loaded"
      (a-torn-write-is-ignored))
    (test "a changed tree under an unchanged digest is refused by name"
      (a-changed-tree-is-refused))
    (test "an envelope of another version, kind or shape is refused"
      (an-envelope-of-another-shape-is-refused))
    (test "a file with another datum after the tree is refused"
      (trailing-data-is-refused))
    (test "a missing file is an empty history, not a failure"
      (a-missing-file-is-an-empty-history))
    (test "the default file follows the XDG state home"
      (the-default-file-follows-xdg))))

(define (spec)
  (veritas-run history-file-suite))
