;; navigisto -- hooks, spec for `(navigisto hook)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The spec of M3-02's value half (README.org, Section 4.2; task M3-02).
;;
;; The task's *done when* is one sentence: "a raising handler does not abort the
;; operation, and an over-budget hook is reported (and disabled in strict mode)".
;; Both halves are proved here, at the layer that owns them, with a clock the test
;; moves: a one-second budget is asserted without sleeping, so the property cannot
;; pass or fail because the machine was busy.
;;
;; The properties below are deliberately about *orders* and *counts*: the first
;; handler added runs first, a failure is one report and the handler after it still
;; runs, the overrun is reported once for a second and again in the next one, and
;; strict mode stops the handlers that had not run yet.  A test that only asserted
;; "no exception escaped" would pass for a hook that ran nobody.
;;
;; The session's use of a hook -- looking one up by the event name that arrived,
;; leaving its reports in the echo area -- is proved in `(veritas unit session)',
;; because a hook has no session and no echo of its own.

(define-module (veritas unit hook)
  #:use-module (veritas veritas)
  #:use-module (navigisto hook)
  #:export (spec))

;; ====== Tools ======

;; The sentence of the `hook-error' THUNK raised, or `#f' when it raised none.
(define (refusal-message thunk)
  (catch 'hook-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; A clock the test can move, in whole milliseconds.  A vector and not a variable
;; so the closures below can advance it without rebinding anything.
(define (make-clock start)
  (vector start))

(define (clock-now clock)
  (vector-ref clock 0))

(define (clock-advance! clock milliseconds)
  (vector-set! clock 0 (+ (vector-ref clock 0) milliseconds)))

;; A registry whose budgets are measured by CLOCK.
(define (clocked-registry clock)
  (make-hook-registry #:now (lambda () (clock-now clock))))

;; An event the properties below dispatch, in the shape the host sends.
(define (load-event)
  '(("event" . "view.load-changed") ("state" . "finished")))

(define hook-suite
  (suite "a hook runs ordered handlers, isolates them, and minds its budget"
    ;; ====== The record ======
    (test "a hook carries its name, documentation, budget and strictness"
      (let* ((registry (make-hook-registry))
             (hook (define-hook registry 'view.load-changed
                                "React when a page's load state changes."
                                #:budget-ms 25
                                #:strict? #t)))
        (assert-true (hook-record? hook)
          #:name "define-hook returns a hook")
        (assert-equal #:expect 'view.load-changed
          #:got (hook-name hook)
          #:name "the name is the event it listens for")
        (assert-equal #:expect "React when a page's load state changes."
          #:got (hook-documentation hook)
          #:name "the documentation is the paragraph a report prints")
        (assert-equal #:expect 25
          #:got (hook-budget-ms hook)
          #:name "the budget is the number of milliseconds it was given")
        (assert-true (hook-strict? hook)
          #:name "and strict mode is the boolean it was given")
        (assert-true (hook-enabled? hook)
          #:name "a new hook is enabled")
        (assert-equal #:expect '()
          #:got (hook-handlers hook)
          #:name "and it starts with no handlers")
        (assert-eq #:expect hook
          #:got (hook-registry-ref registry 'view.load-changed)
          #:name "the registry looks it up by name")))

    (test "a hook's defaults are a 50 ms budget and non-strict mode"
      (let ((hook (define-hook (make-hook-registry)
                               'view.crashed
                               "A renderer ended.")))
        (assert-equal #:expect 50
          #:got (hook-budget-ms hook)
          #:name "the default budget is the documented 50 ms")
        (assert-false (hook-strict? hook)
          #:name "and the default is not strict")))

    (test "a hook without a usable name, documentation, budget or strictness is refused"
      (let ((registry (make-hook-registry)))
        (assert-matches #:pattern (make-regexp "a hook's name is a symbol")
          #:got (refusal-message
                 (lambda () (define-hook registry "view.load-changed" "Doc.")))
          #:name "the name must be a symbol, not the string of one")
        (assert-matches #:pattern (make-regexp "has no documentation")
          #:got (refusal-message (lambda () (define-hook registry 'empty "  ")))
          #:name "a blank docstring is no docstring")
        (assert-matches #:pattern (make-regexp "positive whole number")
          #:got (refusal-message
                 (lambda () (define-hook registry 'free "Doc." #:budget-ms 0)))
          #:name "a budget of zero is refused")
        (assert-matches #:pattern (make-regexp "positive whole number")
          #:got (refusal-message
                 (lambda () (define-hook registry 'fractional "Doc."
                                         #:budget-ms 1.5)))
          #:name "and so is a fractional one")
        (assert-matches #:pattern (make-regexp "strict mode is a boolean")
          #:got (refusal-message
                 (lambda () (define-hook registry 'loose "Doc." #:strict? 'yes)))
          #:name "strict mode is a boolean, not a symbol")
        (assert-matches #:pattern
          (make-regexp "hook registry given to define-hook")
          #:got (refusal-message
                 (lambda () (define-hook 'not-a-registry 'reader "Doc.")))
          #:name "the registry is checked before anything is written")
        (assert-matches #:pattern (make-regexp "clock is a procedure")
          #:got (refusal-message (lambda () (make-hook-registry #:now 5)))
          #:name "and a registry's clock must be a procedure")))

    (test "a registry holds each hook once, in definition order"
      (let* ((registry (make-hook-registry))
             (load (define-hook registry 'view.load-changed "A load changed."))
             (title (define-hook registry 'view.title-changed "A title changed.")))
        (assert-eq #:expect load
          #:got (hook-registry-ref registry 'view.load-changed)
          #:name "each hook is looked up by its own name")
        (assert-eq #:expect title
          #:got (hook-registry-ref registry 'view.title-changed)
          #:name "and so is the second, not only the newest")
        (assert-equal #:expect '(view.load-changed view.title-changed)
          #:got (map hook-name (hook-registry-hooks registry))
          #:name "the hooks come back in the order they were defined")
        (assert-false (hook-registry-ref registry 'view.crashed)
          #:name "an unknown name is #f, not a refusal")
        (assert-matches #:pattern (make-regexp "already defined")
          #:got (refusal-message
                 (lambda () (define-hook registry 'view.load-changed "Again.")))
          #:name "defining one name twice is refused")))

    ;; ====== Handlers ======
    (test "handlers run in the order they were added"
      (let* ((registry (make-hook-registry))
             (hook (define-hook registry 'view.load-changed "A load changed."))
             (ran '()))
        (for-each
         (lambda (label)
           (add-hook-handler! registry 'view.load-changed
                              (lambda (session event)
                                (set! ran (cons label ran)))))
         '(first second third))
        (assert-equal #:expect 3
          #:got (length (hook-handlers hook))
          #:name "all three handlers are on the hook")
        (let ((handlers (hook-handlers hook)))
          (set-cdr! handlers '()))
        (assert-equal #:expect 3
          #:got (length (hook-handlers hook))
          #:name "the list is a copy, so mutating it cannot remove a handler")
        (assert-equal #:expect '()
          #:got (dispatch-hook! registry 'view.load-changed 'session (load-event))
          #:name "a dispatch with nothing wrong reports nothing")
        (assert-equal #:expect '(first second third)
          #:got (reverse ran)
          #:name "the first added ran first, and the last added last")))

    (test "a second mode joins an existing hook instead of defining it again"
      (let* ((registry (make-hook-registry))
             (first (define-hook registry 'view.load-changed "A load changed."))
             (second (hook-registry-ref registry 'view.load-changed))
             (ran '()))
        (assert-true (eq? first second)
          #:name "the lookup answers the hook that is already there")
        (add-hook-handler! registry 'view.load-changed
                           (lambda (session event)
                             (set! ran (cons 'first ran))))
        (add-hook-handler! registry 'view.load-changed
                           (lambda (session event)
                             (set! ran (cons 'second ran))))
        (dispatch-hook! registry 'view.load-changed 'session (load-event))
        (assert-equal #:expect '(second first)
          #:got ran
          #:name "and both modes' handlers ran, in the order they joined")))

    (test "adding and removing a handler refuses what it cannot do"
      (let* ((registry (make-hook-registry))
             (hook (define-hook registry 'view.load-changed "A load changed."))
             (handler (lambda (session event) #t)))
        (assert-matches #:pattern (make-regexp "there is no hook named nope")
          #:got (refusal-message
                 (lambda () (add-hook-handler! registry 'nope handler)))
          #:name "an unknown hook is refused before the handler is looked at")
        (assert-matches #:pattern (make-regexp "handler is a procedure, not 42")
          #:got (refusal-message
                 (lambda () (add-hook-handler! registry 'view.load-changed 42)))
          #:name "a handler must be a procedure")
        (add-hook-handler! registry 'view.load-changed handler)
        (assert-matches #:pattern (make-regexp "already on the hook")
          #:got (refusal-message
                 (lambda () (add-hook-handler! registry 'view.load-changed handler)))
          #:name "the same handler cannot be added twice")
        (assert-eq #:expect hook
          #:got (remove-hook-handler! registry 'view.load-changed handler)
          #:name "removing answers the hook it changed")
        (assert-equal #:expect '()
          #:got (hook-handlers hook)
          #:name "and the handler is gone")
        (assert-matches #:pattern (make-regexp "not on the hook")
          #:got (refusal-message
                 (lambda () (remove-hook-handler! registry 'view.load-changed handler)))
          #:name "removing it again is refused, not silently ignored")
        (assert-matches #:pattern (make-regexp "there is no hook named nope")
          #:got (refusal-message
                 (lambda () (remove-hook-handler! registry 'nope handler)))
          #:name "and an unknown hook is refused the same way")))

    (test "a handler receives the session and the event as they arrived"
      (let* ((registry (make-hook-registry))
             (hook (define-hook registry 'view.load-changed "A load changed."))
             (seen '()))
        (add-hook-handler! registry 'view.load-changed
                           (lambda (session event)
                             (set! seen (list session event))))
        (assert-equal #:expect 1
          #:got (length (hook-handlers hook))
          #:name "the handler was added to the hook that was defined")
        (dispatch-hook! registry 'view.load-changed 'the-session (load-event))
        (assert-eq #:expect 'the-session
          #:got (car seen)
          #:name "the session is passed through unchanged")
        (assert-equal #:expect (load-event)
          #:got (cadr seen)
          #:name "and so is the event the host sent")))

    ;; ====== Error isolation ======
    (test "a raising handler is reported and the handlers after it still run"
      (let* ((registry (make-hook-registry))
             (hook (define-hook registry 'view.load-changed "A load changed."))
             (ran '())
             (reports #f))
        (add-hook-handler! registry 'view.load-changed
                           (lambda (session event)
                             (set! ran (cons 'broken ran))
                             (error "the first handler broke")))
        (add-hook-handler! registry 'view.load-changed
                           (lambda (session event)
                             (set! ran (cons 'after ran))))
        (assert-equal #:expect 2
          #:got (length (hook-handlers hook))
          #:name "both handlers were added to the hook")
        (set! reports
              (dispatch-hook! registry 'view.load-changed 'session (load-event)))
        (assert-equal #:expect '(broken after)
          #:got (reverse ran)
          #:name "the failure did not stop the handler added after it")
        (assert-equal #:expect 1
          #:got (length reports)
          #:name "one failure is one report, not an exception")
        (assert-matches #:pattern
          (make-regexp "the hook view.load-changed handler 1 failed")
          #:got (car reports)
          #:name "the report names the hook")
        (assert-matches #:pattern (make-regexp "the first handler broke")
          #:got (car reports)
          #:name "and carries the sentence the handler raised")))

    ;; ====== The budget ======
    (test "an over-budget hook is reported once per second and keeps running"
      (let* ((clock (make-clock 0))
             (registry (clocked-registry clock))
             (hook (define-hook registry 'view.title-changed
                                "A title changed."
                                #:budget-ms 10))
             (runs (vector 0))
             (reports #f))
        (add-hook-handler! registry 'view.title-changed
                           (lambda (session event)
                             (vector-set! runs 0 (+ 1 (vector-ref runs 0)))
                             (clock-advance! clock 20)))
        (set! reports
              (dispatch-hook! registry 'view.title-changed 'session (load-event)))
        (assert-equal #:expect 1
          #:got (length reports)
          #:name "the dispatch that went over reports it")
        (assert-matches #:pattern
          (make-regexp "spent 20 ms in one second, over its 10 ms budget")
          #:got (car reports)
          #:name "the report says how much it spent and what the budget was")
        (assert-true (hook-enabled? hook)
          #:name "a non-strict hook stays enabled")
        (assert-equal #:expect '()
          #:got (dispatch-hook! registry 'view.title-changed 'session (load-event))
          #:name "the same second does not report the overrun twice")
        (assert-equal #:expect 2
          #:got (vector-ref runs 0)
          #:name "and the handler still ran")
        (clock-advance! clock 1000)
        (set! reports
              (dispatch-hook! registry 'view.title-changed 'session (load-event)))
        (assert-equal #:expect 1
          #:got (length reports)
          #:name "a new second gets its own overrun report")
        (assert-equal #:expect 3
          #:got (vector-ref runs 0)
          #:name "because the hook is still running")))

    (test "strict mode disables an over-budget hook and stops that dispatch"
      (let* ((clock (make-clock 0))
             (registry (clocked-registry clock))
             (hook (define-hook registry 'view.title-changed
                                "A title changed."
                                #:budget-ms 10
                                #:strict? #t))
             (ran '())
             (reports #f))
        (add-hook-handler! registry 'view.title-changed
                           (lambda (session event)
                             (set! ran (cons 'slow ran))
                             (clock-advance! clock 20)))
        (add-hook-handler! registry 'view.title-changed
                           (lambda (session event)
                             (set! ran (cons 'after ran))))
        (set! reports
              (dispatch-hook! registry 'view.title-changed 'session (load-event)))
        (assert-equal #:expect '(slow)
          #:got (reverse ran)
          #:name "the handlers after the overrun did not run")
        (assert-false (hook-enabled? hook)
          #:name "strict mode disabled the hook")
        (assert-matches #:pattern (make-regexp "strict mode disabled it")
          #:got (car reports)
          #:name "and said so in the report")
        (assert-equal #:expect '()
          #:got (dispatch-hook! registry 'view.title-changed 'session (load-event))
          #:name "a disabled hook runs nothing")
        (assert-equal #:expect '(slow)
          #:got (reverse ran)
          #:name "and its handlers do not run again")))

    (test "dispatching a hook nobody defined is silent"
      (let ((registry (make-hook-registry)))
        (assert-equal #:expect '()
          #:got (dispatch-hook! registry 'view.load-changed 'session (load-event))
          #:name "an unknown name answers an empty report list")
        (assert-matches #:pattern (make-regexp "hook registry given to dispatch-hook!")
          #:got (refusal-message
                 (lambda () (dispatch-hook! 'not-a-registry 'view.load-changed
                                            'session (load-event))))
          #:name "but a value that is not a registry is still refused")))))

(define (spec)
  (veritas-run hook-suite))
