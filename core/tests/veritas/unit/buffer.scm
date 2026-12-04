;; navigisto -- the core's buffer record, spec for `(navigisto buffer)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the value M0-07 asks for: a buffer as an id, a URL, a title, a
;; load state, an engine, a view handle, its own variables and a reserved visit
;; cursor (README.org, Section 4.2).
;;
;; Every property here is about a value, so this file needs no socket, no thread
;; and no fixture: a buffer that cannot be built and looked at in three lines is
;; a buffer that has borrowed somebody else's job.  Two of the properties are
;; about what the module *refuses* -- a buffer with no id, a fifth load state, a
;; view handle that is the empty string -- because a record that accepts
;; anything is a record whose bugs are found by the host, one process away, in a
;; message that looked fine.
;;
;; The last property is about what the module does not have: no setter for the
;; visit cursor.  The slot is reserved for M1-08 and the absence of a writer is
;; what keeps a later task from finding it full of guesses.

(define-module (veritas unit buffer)
  #:use-module (veritas veritas)
  #:use-module (navigisto buffer)
  #:export (spec))

;; ====== Tools ======

;; The value THUNK returns, or the sentence of the `buffer-error' it raised,
;; told apart by the car.  Written out rather than using `assert-raises', because
;; the properties below are about the *sentence* of a refusal as well as the fact
;; of one: `scm-error' throws the format string and its arguments, and a test that
;; matched the format string would be reading the source back instead of the
;; report a user sees.
(define (outcome thunk)
  (catch 'buffer-error
         (lambda () (cons #t (thunk)))
         (lambda (key subr message arguments data)
           (cons #f (apply format #f message arguments)))))

;; The sentence of a `buffer-error' raised by THUNK, or `#f' when it raised none.
(define (refusal-message thunk)
  (let ((result (outcome thunk)))
    (and (not (car result)) (cdr result))))

;; The names the module exports, sorted, so that a property about a name's
;; absence reads as a claim about the export list instead of a `catch'.  The
;; public interface is what every other module sees; the module itself holds the
;; internals too, which is why the interface is what gets mapped.
(define (exported-names)
  (sort (module-map (lambda (name variable) name)
                    (module-public-interface (resolve-module '(navigisto buffer))))
        (lambda (left right)
          (string<? (symbol->string left) (symbol->string right)))))

;; ====== The suite ======

(define buffer-suite
  (suite "a buffer is the core's record of one page"
    (test "a new buffer is unloaded, unnamed and has no view"
      (let ((buffer (make-buffer #:id (mint-buffer-id 1))))
        (assert-true (buffer? buffer)
          #:name "make-buffer returns a buffer")
        (assert-equal #:expect "b1"
          #:got (buffer-id buffer)
          #:name "the id is the one that was minted for it")
        (assert-equal #:expect #f
          #:got (buffer-url buffer)
          #:name "no URL has been asked for yet")
        (assert-equal #:expect #f
          #:got (buffer-title buffer)
          #:name "no engine has reported a title yet")
        (assert-equal #:expect 'unloaded
          #:got (buffer-load-state buffer)
          #:name "the state is the core's own unloaded")
        (assert-equal #:expect "chromium"
          #:got (buffer-engine buffer)
          #:name "the one engine M0 has is named, not branched on")
        (assert-equal #:expect #f
          #:got (buffer-view buffer)
          #:name "view.create has not answered yet")
        (assert-equal #:expect '()
          #:got (buffer-variables buffer)
          #:name "the buffer starts with no buffer-local variables")
        (assert-equal #:expect #f
          #:got (buffer-visit-cursor buffer)
          #:name "the visit cursor is reserved and unset")))
    (test "an id is minted from a number the caller owns, so the module holds no state"
      (assert-equal #:expect "b1"
        #:got (mint-buffer-id 1)
        #:name "the first id is b1")
      (assert-equal #:expect "b42"
        #:got (mint-buffer-id 42)
        #:name "a later id is the number it was minted from")
      (assert-equal #:expect (mint-buffer-id 7)
        #:got (mint-buffer-id 7)
        #:name "minting a number twice gives the same id, which shows there is no counter")
      (assert-true (and (refusal-message (lambda () (mint-buffer-id 0))) #t)
        #:name "zero is not a buffer number"))
    (test "a buffer that cannot be honest is refused instead of built"
      (assert-matches #:pattern (make-regexp "needs an id")
        #:got (refusal-message (lambda () (make-buffer)))
        #:name "a buffer with no id is refused by name")
      (assert-matches #:pattern (make-regexp "load state")
        #:got (refusal-message
               (lambda () (make-buffer #:id "b1" #:load-state 'loading)))
        #:name "a fifth load state is refused")
      (assert-matches #:pattern (make-regexp "engine")
        #:got (refusal-message (lambda () (make-buffer #:id "b1" #:engine #f)))
        #:name "an engine name is a string, never #f")
      (assert-matches #:pattern (make-regexp "non-empty handle")
        #:got (refusal-message (lambda () (make-buffer #:id "b1" #:view "")))
        #:name "an empty view handle is refused: an absent view is #f")
      (assert-matches #:pattern (make-regexp "alist")
        #:got (refusal-message
               (lambda () (make-buffer #:id "b1" #:variables '(url))))
        #:name "variables are an alist, not a list of names"))
    (test "the constructor keeps what it was given"
      (let ((buffer (make-buffer #:id "b9"
                                 #:url "https://example.org/"
                                 #:title "Example Domain"
                                 #:load-state 'finished
                                 #:view "v7"
                                 #:variables '((zoom . 1.0)))))
        (assert-equal #:expect "https://example.org/"
          #:got (buffer-url buffer)
          #:name "the URL is kept verbatim")
        (assert-equal #:expect "Example Domain"
          #:got (buffer-title buffer)
          #:name "the title is kept as the engine spelled it")
        (assert-equal #:expect 'finished
          #:got (buffer-load-state buffer)
          #:name "the load state is kept")
        (assert-equal #:expect "v7"
          #:got (buffer-view buffer)
          #:name "the view handle is kept")
        (assert-equal #:expect '((zoom . 1.0))
          #:got (buffer-variables buffer)
          #:name "the variables are kept")))
    (test "the setters write one slot, answer the buffer, and refuse a bad value"
      (let* ((buffer (make-buffer #:id "b1"))
             (same (set-buffer-url! buffer "https://example.org/")))
        (assert-equal #:expect "https://example.org/"
          #:got (buffer-url buffer)
          #:name "set-buffer-url! writes the URL")
        (assert-true (eq? buffer same)
          #:name "set-buffer-url! returns the buffer it wrote")
        (set-buffer-title! buffer "Example")
        (assert-equal #:expect "Example"
          #:got (buffer-title buffer)
          #:name "set-buffer-title! writes the title")
        (set-buffer-view! buffer "v7")
        (assert-equal #:expect "v7"
          #:got (buffer-view buffer)
          #:name "set-buffer-view! stores the handle the host answered with")
        (set-buffer-load-state! buffer 'started)
        (assert-equal #:expect 'started
          #:got (buffer-load-state buffer)
          #:name "set-buffer-load-state! writes the state")
        (set-buffer-variables! buffer '((read-mode . #t)))
        (assert-equal #:expect '((read-mode . #t))
          #:got (buffer-variables buffer)
          #:name "set-buffer-variables! replaces the whole list")
        (assert-matches #:pattern (make-regexp "load state")
          #:got (refusal-message
                 (lambda () (set-buffer-load-state! buffer 'navigating)))
          #:name "a setter refuses a state the four do not name")
        (assert-matches #:pattern (make-regexp "alist")
          #:got (refusal-message
                 (lambda () (set-buffer-variables! buffer 'zoom)))
          #:name "a setter refuses variables that are not an alist")))
    (test "the visit cursor has no setter, because the visit tree is M1-08"
      (assert-equal #:expect #f
        #:got (memq 'set-buffer-visit-cursor! (exported-names))
        #:name "the module exports no way to write the reserved slot")
      (assert-true (and (memq 'buffer-visit-cursor (exported-names)) #t)
        #:name "it does export the accessor, so the slot is readable today"))))

(define (spec)
  (veritas-run buffer-suite))
