;; anansi -- the command palette's latency, spec for the M-x prompt
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The palette asks for every interactive command's row on every keystroke.  The
;; row's annotation names the keys the command runs on, and the first version of
;; that code composed the whole keymap once *per command*: seventy-seven
;; compositions of the same map made `M-x' take about a second and a half before
;; it appeared, and again on every character typed into it.
;;
;; Two properties keep that from coming back.  The first is a budget on the
;; uncached path, so a future row builder that asks for the keymap per command
;; fails here instead of in a window.  The second is a budget on the path the
;; prompt actually takes while a person types: the keymap the prompt opened with
;; is reused, so a keystroke costs rows and ranking and no composition.
;;
;; The budgets are generous on purpose -- an order of magnitude above what the
;; code needs -- because a loaded runner is not a regression.  The shape they
;; catch is a factor of a hundred, not a factor of two.

(define-module (veritas unit palette)
  #:use-module (veritas veritas)
  #:use-module (anansi session)
  #:use-module (anansi prompt)
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; A session that is never asked to talk: the palette's rows are built from the
;; registries, so no request or socket appears in this file.
(define (quiet-session)
  (make-session #:request (lambda (method parameters)
                            (error "the quiet session was asked to talk: ~a" method))
                #:close (lambda () #t)))

;; `command-choice-rows' and `command-key-map' are the palette's internals, not
;; part of `(anansi api)'.  A spec may still read them, as the session's other
;; specs reach private helpers: what is being proved is the cost of a path a
;; person waits on, not a name a mode would call.
(define palette-rows (@@ (anansi session) command-choice-rows))
(define palette-keys (@@ (anansi session) command-key-map))

(define (milliseconds thunk)
  (let ((started (get-internal-real-time)))
    (thunk)
    (/ (* 1000.0 (- (get-internal-real-time) started))
       internal-time-units-per-second)))

(define (row-titled rows title)
  (find (lambda (row) (equal? (prompt-row-title row) title)) rows))

(define palette-suite
  (suite
    "the command palette opens and filters inside a keystroke's patience"

    (test "a command's row names the keys that run it"
      (let* ((session (quiet-session))
             (rows (palette-rows session "reload"))
             (row (row-titled rows "reload")))
        (assert-true (and row #t)
          #:name "the reload command has a row")
        (assert-true (and (string-contains (prompt-row-annotation row) "F5") #t)
          #:name (format #f "its annotation names F5: ~s"
                         (prompt-row-annotation row)))
        (assert-true (and (string-contains (prompt-row-detail row) "focused") #t)
          #:name "and its detail is the first line of its docstring")))

    (test "a line that spells a command's arguments is one row"
      (let* ((session (quiet-session))
             (rows (palette-rows session "tab-new example.org")))
        (assert-equal #:expect 1 #:got (length rows)
          #:name "one row for the whole line")
        (assert-equal #:expect "tab-new example.org"
          #:got (prompt-row-title (car rows))
          #:name "the title is the line a person typed")))

    (test "ten uncached refreshes cost rows, not a keymap per command"
      ;; The pre-fix code composed the keymap seventy-seven times per refresh:
      ;; ten refreshes took about fourteen seconds.  The budget is two seconds,
      ;; which a loaded runner still meets and a regression cannot.
      (let* ((session (quiet-session))
             (elapsed (milliseconds
                       (lambda ()
                         (do ((index 0 (+ index 1))) ((= index 10))
                           (palette-rows session "reload"))))))
        (assert-true (< elapsed 2000)
          #:name (format #f "10 refreshes in ~,0f ms, under the 2 s budget"
                         elapsed))))

    (test "a prompt's keystroke reuses the keymap it opened with"
      (let* ((session (quiet-session))
             (keys (palette-keys session))
             (prompt (make-prompt #:title "Execute command" #:limit 10)))
        (prompt-add-source! prompt 'command
                            (lambda (query deliver)
                              (palette-rows session query keys)))
        (prompt-refresh! prompt)
        (let ((elapsed (milliseconds
                        (lambda ()
                          (do ((index 0 (+ index 1))) ((= index 50))
                            (prompt-refresh! prompt))))))
          (assert-true (< elapsed 500)
            #:name (format #f "50 keystrokes in ~,0f ms, under the 500 ms budget"
                           elapsed))
          (assert-equal #:expect 10 #:got (length (prompt-rows prompt))
            #:name "and the prompt still shows its ten best rows")
          (assert-true (> (prompt-total prompt) 10)
            #:name "with every match counted behind them"))))))

(define (spec)
  (veritas-run palette-suite))
