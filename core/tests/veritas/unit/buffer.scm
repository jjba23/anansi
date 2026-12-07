;; navigisto -- the core's buffer record, spec for `(navigisto buffer)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the value M0-07 asks for: a buffer as an id, a URL, a title, a
;; load state, an engine, its own variables and a reserved visit cursor
;; (README.org, Section 4.2).
;;
;; Every property here is about a value, so this file needs no socket, no thread
;; and no fixture: a buffer that cannot be built and looked at in three lines is
;; a buffer that has borrowed somebody else's job.  Some of the properties are
;; about what the module *refuses* -- a buffer with no id, a fifth load state, a
;; title that is not text -- because a record that accepts anything is a record
;; whose bugs are found by the host, one process away, in a message that looked
;; fine.
;;
;; M1-01 moved the engine view handle out of the buffer and onto the window: a
;; buffer may be shown in more than one window and each pane needs a view of its
;; own (Section 4.6), so a buffer is content and nothing else.  The properties at
;; the end say so in the only way a record can: the export list has no
;; `buffer-view' and no `set-buffer-view!' any more, and the spec of
;; `(navigisto window)' is where the handle is proved.
;;
;; M1-08 filled the visit cursor: it is the id of the visit in the session's
;; tree the buffer is on, or #f before the first navigation.  The writer is
;; exported because the session is the only writer and it lives in another
;; module, but the slot stays the core's: a mode reads the cursor through
;; `buffer-visit-cursor' and moves a buffer by running `back' or `forward'.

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
    (test "a new buffer is unloaded and unnamed"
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
      (assert-matches #:pattern (make-regexp "url")
        #:got (refusal-message (lambda () (make-buffer #:id "b1" #:url 8080)))
        #:name "a URL is text or #f, not a port number")
      (assert-matches #:pattern (make-regexp "alist")
        #:got (refusal-message
               (lambda () (make-buffer #:id "b1" #:variables '(url))))
        #:name "variables are an alist, not a list of names"))
    (test "the constructor keeps what it was given"
      (let ((buffer (make-buffer #:id "b9"
                                 #:url "https://example.org/"
                                 #:title "Example Domain"
                                 #:load-state 'finished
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
          #:name "a setter refuses variables that are not an alist")
        (assert-true (eq? buffer (set-buffer-engine! buffer "mock"))
          #:name "set-buffer-engine! answers the buffer it wrote")
        (assert-equal #:expect "mock"
          #:got (buffer-engine buffer)
          #:name "it writes the engine name the switch chose")
        (assert-equal #:expect "https://example.org/"
          #:got (buffer-url buffer)
          #:name "and leaves the URL exactly where it was")
        (assert-equal #:expect "Example"
          #:got (buffer-title buffer)
          #:name "with the title")
        (assert-equal #:expect 'started
          #:got (buffer-load-state buffer)
          #:name "the load state")
        (assert-equal #:expect '((read-mode . #t))
          #:got (buffer-variables buffer)
          #:name "and the variables, which is where modes and zoom live")
        (assert-matches #:pattern (make-regexp "engine is one of")
          #:got (refusal-message (lambda () (set-buffer-engine! buffer "")))
          #:name "an empty engine name is refused, not written")
        (assert-matches #:pattern (make-regexp "engine is one of")
          #:got (refusal-message (lambda () (set-buffer-engine! buffer "foo")))
          #:name "a name the protocol does not define is refused too")))
    (test "the internal page and the engine's document move together"
      (let ((buffer (make-buffer #:id "b1")))
        (assert-equal #:expect #f
          #:got (buffer-page buffer)
          #:name "an ordinary buffer is on no internal page")
        (assert-equal #:expect #f
          #:got (buffer-page-url buffer)
          #:name "and has no data URL for one")
        (set-buffer-page! buffer 'start "data:text/html;charset=utf-8,start")
        (assert-equal #:expect 'start
          #:got (buffer-page buffer)
          #:name "set-buffer-page! marks the start page")
        (assert-equal #:expect "data:text/html;charset=utf-8,start"
          #:got (buffer-page-url buffer)
          #:name "and keeps the document the engine loads")
        (set-buffer-page! buffer #f #f)
        (assert-equal #:expect #f
          #:got (buffer-page buffer)
          #:name "clearing the page clears the marker")
        (assert-equal #:expect #f
          #:got (buffer-page-url buffer)
          #:name "and the document with it")
        (assert-matches #:pattern (make-regexp "#f, start, error or crash")
          #:got (refusal-message
                 (lambda () (set-buffer-page! buffer 'blank #f)))
          #:name "a page the core does not build is refused by name")
        (assert-matches #:pattern (make-regexp "string or #f")
          #:got (refusal-message
                 (lambda () (set-buffer-page! buffer 'start 42)))
          #:name "a document is text or #f, not a number")
        (assert-matches #:pattern (make-regexp "written together")
          #:got (refusal-message
                 (lambda () (set-buffer-page! buffer 'start #f)))
          #:name "a page without its document is refused")
        (assert-matches #:pattern (make-regexp "written together")
          #:got (refusal-message
                 (lambda () (set-buffer-page! buffer #f "data:text/html,x")))
          #:name "and so is a document without the page it belongs to")))
    (test "the retired internal document is recorded and cleared by name"
      (let ((buffer (make-buffer #:id "b1")))
        (assert-equal #:expect #f
          #:got (buffer-retired-page buffer)
          #:name "a new buffer has retired no internal document")
        (set-buffer-retired-page! buffer "data:text/html;charset=utf-8,crash")
        (assert-equal #:expect "data:text/html;charset=utf-8,crash"
          #:got (buffer-retired-page buffer)
          #:name "a recovery records the document it left behind")
        (set-buffer-retired-page! buffer #f)
        (assert-equal #:expect #f
          #:got (buffer-retired-page buffer)
          #:name "and a new navigation clears it")
        (assert-matches #:pattern (make-regexp "string or #f")
          #:got (refusal-message
                 (lambda () (set-buffer-retired-page! buffer 42)))
          #:name "a retired page is a URL, not a number")))
    (test "the engine view is the pane's, so the buffer has none of it"
      (assert-equal #:expect #f
        #:got (memq 'buffer-view (exported-names))
        #:name "M1-01 removed the accessor: one buffer may have several views")
      (assert-equal #:expect #f
        #:got (memq 'set-buffer-view! (exported-names))
        #:name "and the writer went with it, to `(navigisto window)'"))
    (test "the visit cursor is a visit id, and the writer refuses anything else"
      (let ((buffer (make-buffer #:id "b1" #:url "https://example.org/")))
        (assert-equal #:expect #f
          #:got (buffer-visit-cursor buffer)
          #:name "before its first navigation a buffer is on no visit")
        (set-buffer-visit-cursor! buffer 7)
        (assert-equal #:expect 7
          #:got (buffer-visit-cursor buffer)
          #:name "the session writes the id of the visit it recorded")
        (assert-true (and (memq 'set-buffer-visit-cursor! (exported-names)) #t)
          #:name "the writer is exported, because the session lives in another module")
        (assert-matches #:pattern (make-regexp "visit id or #f")
          #:got (refusal-message
                 (lambda () (set-buffer-visit-cursor! buffer 0)))
          #:name "an id that could never exist is refused")
        (assert-matches #:pattern (make-regexp "visit id or #f")
          #:got (refusal-message
                 (lambda () (set-buffer-visit-cursor! buffer "7")))
          #:name "an id is a number, not the string of one")
        (assert-equal #:expect 7
          #:got (buffer-visit-cursor buffer)
          #:name "a refused write leaves the cursor where it was")))
    (test "the enabled modes are names, in enable order"
      (let ((buffer (make-buffer #:id "b1")))
        (assert-equal #:expect '()
          #:got (buffer-modes buffer)
          #:name "a new buffer has no modes")
        (set-buffer-modes! buffer '(reader dark))
        (assert-equal #:expect '(reader dark)
          #:got (buffer-modes buffer)
          #:name "the session writes the names in the order they were enabled")
        (assert-equal #:expect '(reader dark)
          #:got (buffer-modes (make-buffer #:id "b2" #:modes '(reader dark)))
          #:name "make-buffer takes the list a restored session would have")
        (assert-true (and (memq 'buffer-modes (exported-names)) #t)
          #:name "a mode reads the list through buffer-modes")
        (assert-true (and (memq 'set-buffer-modes! (exported-names)) #t)
          #:name "and the session writes it through one writer")
        (assert-matches #:pattern (make-regexp "modes are a list of mode names")
          #:got (refusal-message
                 (lambda () (set-buffer-modes! buffer '(reader "dark"))))
          #:name "a name is a symbol, not the string of one")
        (assert-matches #:pattern (make-regexp "name a mode twice")
          #:got (refusal-message
                 (lambda () (set-buffer-modes! buffer '(reader reader))))
          #:name "a mode cannot be enabled twice")
        (assert-equal #:expect '(reader dark)
          #:got (buffer-modes buffer)
          #:name "a refused write leaves the buffer where it was")))))

(define (spec)
  (veritas-run buffer-suite))
