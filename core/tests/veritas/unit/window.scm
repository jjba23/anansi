;; navigisto -- the core's window record, spec for `(navigisto window)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of the pane: a buffer, a focus, a scroll anchor and -- since M1-01 --
;; the engine view that draws it (README.org, Section 4.2).  What is proved here is
;; that the smallest useful window is a value: it starts showing nothing, it can be
;; pointed at a buffer and back at nothing, its focus is the core's to move, its
;; anchor is a whole number of pixels rather than whatever a caller had, and its
;; view handle is the host's answer stored on the *pane* rather than on the buffer.
;;
;; The frame that arranges several windows is the spec of `(navigisto frame)';
;; nothing here needs one, and no socket, thread or fixture is anywhere in sight: a
;; window that needs one is a window that has taken on the host's job.

(define-module (veritas unit window)
  #:use-module (veritas veritas)
  #:use-module (navigisto buffer)
  #:use-module (navigisto window)
  #:export (spec))

;; The sentence of the `window-error' THUNK raised, or `#f' when it raised none.
;; `scm-error' throws a format string and its arguments, so the sentence a user
;; reads is what the properties match against.
(define (refusal-message thunk)
  (catch 'window-error
         (lambda () (thunk) #f)
         (lambda (key subr message arguments data)
           (apply format #f message arguments))))

(define window-suite
  (suite "a window is a pane showing one buffer"
    (test "a new window is focused, at the top, shows nothing and has no view"
      (let ((window (make-window)))
        (assert-true (window? window)
          #:name "make-window returns a window")
        (assert-equal #:expect #f
          #:got (window-buffer window)
          #:name "a pane with no buffer is what a frame has before the first page")
        (assert-equal #:expect #t
          #:got (window-focus? window)
          #:name "the window a frame is built with is the focused one")
        (assert-equal #:expect 0
          #:got (window-scroll window)
          #:name "the scroll anchor starts at the top")
        (assert-equal #:expect #f
          #:got (window-view window)
          #:name "view.create has not answered for this pane yet")))
    (test "a window shows the buffer it was given, and can be pointed elsewhere"
      (let* ((first (make-buffer #:id "b1"))
             (second (make-buffer #:id "b2"))
             (window (make-window #:buffer first)))
        (assert-true (eq? first (window-buffer window))
          #:name "the window holds the buffer itself, not a copy of its id")
        (set-window-buffer! window second)
        (assert-true (eq? second (window-buffer window))
          #:name "set-window-buffer! points the pane at another buffer")
        (set-window-buffer! window #f)
        (assert-equal #:expect #f
          #:got (window-buffer window)
          #:name "a pane may be left showing nothing")
        (assert-true (eq? window (set-window-buffer! window second))
          #:name "the setter returns the window it wrote")))
    (test "the view handle is the pane's, and it is a handle or #f"
      (let ((window (make-window #:view "v7")))
        (assert-equal #:expect "v7"
          #:got (window-view window)
          #:name "a window can be built with the handle view.create answered with")
        (assert-true (eq? window (set-window-view! window "v8"))
          #:name "the setter returns the window it wrote")
        (assert-equal #:expect "v8"
          #:got (window-view window)
          #:name "set-window-view! stores a replacement handle")
        (set-window-view! window #f)
        (assert-equal #:expect #f
          #:got (window-view window)
          #:name "and #f is how a pane says its view is gone")
        (assert-matches #:pattern (make-regexp "non-empty handle")
          #:got (refusal-message (lambda () (set-window-view! window "")))
          #:name "an empty handle is refused: an absent view is #f")
        (assert-matches #:pattern (make-regexp "non-empty handle")
          #:got (refusal-message (lambda () (make-window #:view "")))
          #:name "and the constructor refuses one too")))
    (test "two windows on one buffer are two panes with two views"
      (let* ((buffer (make-buffer #:id "b1"))
             (first (make-window #:buffer buffer #:view "v1"))
             (second (make-window #:buffer buffer #:view "v2" #:focus #f)))
        (assert-true (eq? buffer (window-buffer first))
          #:name "both panes hold the buffer itself, not a copy of it")
        (assert-true (eq? buffer (window-buffer second))
          #:name "which is what Section 4.6 allows: one buffer, several windows")
        (assert-equal #:expect '("v1" "v2")
          #:got (list (window-view first) (window-view second))
          #:name "each pane holds its own view handle")
        (set-window-view! second "v3")
        (assert-equal #:expect "v1"
          #:got (window-view first)
          #:name "writing one pane's view leaves the other pane's alone")))
    (test "focus is the core's to move"
      (let ((window (make-window)))
        (assert-equal #:expect #f
          #:got (window-focus? (set-window-focus! window #f))
          #:name "set-window-focus! unfocuses a window")
        (assert-equal #:expect #t
          #:got (window-focus? (set-window-focus! window #t))
          #:name "and focuses it again")))
    (test "the scroll anchor is a whole number of pixels at or below the top"
      (let ((window (make-window #:scroll 640)))
        (assert-equal #:expect 640
          #:got (window-scroll window)
          #:name "the anchor is kept")
        (assert-equal #:expect 12
          #:got (window-scroll (set-window-scroll! window 12))
          #:name "set-window-scroll! writes the anchor")
        (assert-matches #:pattern (make-regexp "whole number")
          #:got (refusal-message (lambda () (set-window-scroll! window -1)))
          #:name "a negative anchor is refused")
        (assert-matches #:pattern (make-regexp "whole number")
          #:got (refusal-message (lambda () (make-window #:scroll 1.5)))
          #:name "a fractional anchor is refused")))
    (test "what cannot be a window is refused, not stored"
      (assert-matches #:pattern (make-regexp "shows a buffer")
        #:got (refusal-message (lambda () (make-window #:buffer "b1")))
        #:name "a window shows a buffer or nothing, not a string")
      (assert-matches #:pattern (make-regexp "shows a buffer")
        #:got (refusal-message (lambda () (set-window-buffer! (make-window) 'b1)))
        #:name "and the setter refuses one too")
      (assert-matches #:pattern (make-regexp "focus")
        #:got (refusal-message (lambda () (set-window-focus! (make-window) 'yes)))
        #:name "focus is a boolean"))))

(define (spec)
  (veritas-run window-suite))
