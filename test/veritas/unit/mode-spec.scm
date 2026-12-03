;;; navigisto
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Unit tests for (navigisto mode), what a buffer is for and the line it
;;; is drawn under.
;;;
;;; What matters is that a mode can be derived without copying the keys of
;;; the mode it came from, and that a mode line says where the person is:
;;; a mode line without the URL is a line that leaves a person guessing
;;; which page they are on.

;;; Code:

(define-module (veritas unit mode-spec)
  #:use-module (navigisto buffer)
  #:use-module (navigisto hooks)
  #:use-module (navigisto keymap)
  #:use-module (navigisto mode)
  #:use-module (navigisto util)
  #:use-module (srfi srfi-13)
  #:use-module (veritas veritas)
  #:export (spec))

(define page-mode-keymap
  (keymap-set (make-keymap #:name 'page-mode-keymap) "g" 'page-reload))

(define-major-mode! 'page-mode #:keymap page-mode-keymap)

(define (page-mode-spec-suite)
  (suite "mode test suite"
    #:shuffle? #f #:concurrent? #f
    (test "A Major Mode Is Defined By Its Name"
      (assert-true (not (not (major-mode? 'page-mode)))
        #:name "The mode is found after it was defined")
      (assert-equal #:expect 'page-mode #:got (mode-name (major-mode? 'page-mode))
        #:name "And its name is the one it was defined with"))

    (test "A Derived Mode Inherits The Keys It Did Not Bring"
      (define-major-mode! 'derived-page-mode #:parent 'page-mode)
      (let ((mode (major-mode? 'derived-page-mode)))
        (assert-equal #:expect 'page-reload
          #:got (lookup-key (mode-keymap mode) "g")
          #:name "The parent's key is still bound")
        (assert-true (derived-mode? mode 'page-mode)
          #:name "And the mode knows what it came from")))

    (test "A Mode That Is Not Derived Is Not A Parent"
      (assert-equal #:expect #f
        #:got (derived-mode? (major-mode? 'page-mode) 'not-a-mode)
        #:name "A mode that is not its parent is not it"))

    (test "Turning A Mode On Runs Its Hook"
      (define-hook! 'page-mode-hook "Runs when a page mode is turned on")
      (let ((ran #f)
            (buffer (make-buffer "*page*")))
        (add-to-hook! 'page-mode-hook (lambda () (set! ran #t)))
        (enable-mode! buffer 'page-mode)
        (assert-equal #:expect #t #:got ran
          #:name "The hook ran when the mode was turned on")
        (assert-equal #:expect 'page-mode
          #:got (buffer-major-mode buffer)
          #:name "And the buffer says which mode it is in")))

    (test "A Minor Mode Can Be Turned Off"
      (let ((buffer (make-buffer "*minor*")))
        (buffer-minor-modes! buffer '(read-only-mode))
        (assert-true (mode-enabled? buffer 'read-only-mode)
          #:name "The minor mode is on")
        (disable-mode! buffer 'read-only-mode)
        (assert-equal #:expect #f
          #:got (mode-enabled? buffer 'read-only-mode)
          #:name "And it is off after it was turned off")))

    (test "The Mode Line Says Where The Person Is"
      (let ((buffer (make-buffer "*navigisto*" #:text "one\ntwo\nthree")))
        (buffer-major-mode! buffer 'page-mode)
        (buffer-local! buffer 'navigisto-url "https://one.invalid")
        (let ((line (mode-line-string buffer)))
          (assert-true (not (eq? #f (string-contains line "https://one.invalid")))
            #:name "The URL is on the line")
          (assert-true (not (eq? #f (string-contains line "page-mode")))
            #:name "The mode is on the line")
          (assert-true (not (eq? #f (string-contains line "navigisto")))
            #:name "And the buffer's name is on it"))))))

(define (spec)
  (veritas-run (page-mode-spec-suite)))
