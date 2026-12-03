;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto keymap), the prefix trees a keystroke is
;;; looked up in.
;;;
;;; The case that matters is the prefix: `C-x' is not a command, it is a
;;; keymap, and a browser that ran `C-x' would be a browser where `C-x C-c'
;;; quit the moment `C-x' was pressed.  So `C-x' is looked up as a prefix,
;;; `C-x C-c' as the command inside it, and a `C-x q' nobody bound as
;;; nothing at all.

;;; Code:

(define-module (veritas unit keymap-spec)
  #:use-module (navigisto keymap)
  #:use-module (veritas veritas)
  #:export (spec))

(define keymap-test-suite
  (suite "keymap test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Key Sequence Is A List Of Keystrokes"
      (assert-equal #:expect '("C-x" "C-f")
        #:got (key-sequence "C-x C-f")
        #:name "A string of keystrokes is read apart")
      (assert-equal #:expect '("f")
        #:got (key-sequence "f")
        #:name "One keystroke is a sequence of one")
      (assert-equal #:expect '("C-x" "f")
        #:got (kbd "C-x f")
        #:name "And kbd is the same reading")
      (assert-equal #:expect "C-x f" #:got (key-description '("C-x" "f"))
        #:name "A sequence is written back the way it is typed"))

    (test "A Prefix Key Is A Keymap, Not A Command"
      (let* ((map (make-keymap))
             (with-c (keymap-set map "C-x C-c" 'navigisto-quit))
             (extended (keymap-set with-c "C-x C-f" 'navigisto-open-url)))
        (assert-true (keymap? (lookup-key extended "C-x"))
          #:name "The prefix itself is a keymap")
        (assert-equal #:expect 'navigisto-quit
          #:got (lookup-key extended "C-x C-c")
          #:name "The whole sequence is the command")
        (assert-equal #:expect 'navigisto-open-url
          #:got (key-binding extended (kbd "C-x C-f"))
          #:name "And a prefix key answers nothing, not a command")
        (assert-true (not (key-binding extended "C-x"))
          #:name "Because a prefix is not something a keystroke runs")
        (assert-true (not (lookup-key extended "C-x q"))
          #:name "An unbound key inside the prefix is nothing")))

    (test "A Binding Is Added Without Changing The Keymap It Came From"
      (let* ((map (make-keymap))
             (with-q (keymap-set map "q" 'navigisto-quit))
             (extended (keymap-set with-q "C-x C-c" 'navigisto-quit)))
        (assert-equal #:expect 'navigisto-quit
          #:got (lookup-key extended "q")
          #:name "The keymap still has its own key")
        (assert-true (not (lookup-key map "C-x C-c"))
          #:name "And it did not gain the key of the copy")))

    (test "A Keymap Asks Its Parent When It Has No Binding"
      (let* ((parent (keymap-set (make-keymap) "g" 'navigisto-reload))
             (child (make-keymap #:parent parent))
             (with-quit (keymap-set child "C-c" 'navigisto-quit)))
        (assert-equal #:expect 'navigisto-reload
          #:got (lookup-key with-quit "g")
          #:name "A key the child does not have is the parent's")
        (assert-equal #:expect 'navigisto-quit
          #:got (lookup-key with-quit "C-c")
          #:name "And the child's own key is found first")))

    (test "A Keymap Is Walked Through Its Prefixes"
      (let* ((map (keymap-set (make-keymap) "C-x C-c" 'navigisto-quit))
             (extended (keymap-set map "C-x C-f" 'navigisto-open-url))
             (found '()))
        (keymap-walk extended (lambda (keys binding)
                                (set! found (cons (cons (key-description keys)
                                                        binding)
                                                  found))))
        (assert-equal #:expect '(("C-x C-c" . navigisto-quit)
                                 ("C-x C-f" . navigisto-open-url))
          #:got (sort found (lambda (a b) (string<? (car a) (car b))))
          #:name "A walk visits the keys inside a prefix")))))

(define (spec)
  (veritas-run keymap-test-suite))
