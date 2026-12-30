;; anansi -- hooks, implementation and spec for `(anansi hook)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A hook is how a mode learns that something happened without the core knowing
;; the mode exists (README.md, the object model; task M3-02).
;;
;; The design's sentence is "named, ordered, error-isolated handlers with a policy
;; for aborting".  This module is that sentence as values:
;;
;;   name          the event a hook listens for, a symbol (`view.load-changed');
;;   documentation what the hook is for, one paragraph a person reads;
;;   handlers      procedures called `(session event)', in the order added;
;;   budget        milliseconds the hook may spend within any one second;
;;   strict?       whether an over-budget hook is disabled, or only reported.
;;
;; *Why a budget, and why per second.*  A hook runs on the background path: an
;; engine event arrives, the core applies it, and then the hook runs before the
;; next event.  A handler that is slow once is a slow event; a handler that is slow
;; on every event is a browser that stops responding, and an event like a title
;; change can arrive many times in one second.  The budget is therefore a stopwatch
;; over a one-second window, not a deadline per event: it measures how much of the
;; second a hook has taken.  A hook that goes over is reported once for that
;; window; in strict mode it is disabled and the remaining handlers of that
;; dispatch do not run.  A disabled hook stays in the registry -- a report can say
;; what it was -- but it no longer runs; M3-05's reload is what replaces it.
;;
;; *Why errors are isolated.*  A mode is a file a user loaded; a handler is code
;; nobody reviewed.  If a raising handler aborted the event, the core's own work --
;; the buffer update, the error page, the strip -- would be lost because of a hook
;; nobody needed.  So every handler runs inside `catch', a failure becomes a
;; report, and the operation continues.  That is M3-02's *done when*.
;;
;; *Why the registry is a value.*  For the same reason the mode registry is: a
;; test builds the one it needs, no global list outlives a session, and the clock
;; is an argument, so a budget can be tested without waiting a second.
;;
;; Nothing here touches the host or a frame.  The registry's clock is an argument
;; (by default a millisecond clock), and the reports are strings a caller shows
;; where it shows every other message.

(define-module (anansi hook)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:export (make-hook-registry
            hook-registry?
            hook-registry-ref
            hook-registry-hooks
            hook-registry-snapshot
            restore-hook-registry!
            define-hook
            hook-record?
            hook-name
            hook-documentation
            hook-budget-ms
            hook-strict?
            hook-enabled?
            hook-handlers
            add-hook-handler!
            remove-hook-handler!
            dispatch-hook!))

;; ====== Refusing, not guessing ======

;; Raise a `hook-error' naming the refusing procedure, the sentence a human reads
;; and the values it talks about.  The key is this layer's own, so a caller can
;; catch a bad hook with `(catch 'hook-error ...)' and not every error in the
;; process.
(define (refuse procedure message . arguments)
  (apply scm-error 'hook-error procedure message arguments (list #f)))

;; ====== A docstring is a sentence ======

;; Whether VALUE says something: the empty string and a line of spaces are both
;; "no documentation" written differently, and a hook nobody can describe is a
;; hook a report cannot explain.  The same rule `define-command' and `define-mode'
;; apply, stated here rather than imported so the layers can change their
;; sentences independently.
(define (documentation? value)
  (and (string? value)
    (let loop ((index 0))
      (cond
        [(= index (string-length value)) #f]
        [(char-whitespace? (string-ref value index)) (loop (+ index 1))]
        [else #t]))))

;; ====== The record ======

;; One hook.  The budget state is three fields and not a separate value: the
;; window start, the milliseconds spent in it, and whether its overrun has already
;; been reported.  Keeping them beside the handlers is what makes `dispatch-hook!'
;; a procedure over one value instead of a table keyed by name.
(define-record-type <hook>
  (%make-hook name documentation handlers budget-ms strict?
              window-start spent reported? enabled?)
  %hook?
  (name %hook-name)
  (documentation %hook-documentation)
  (handlers %hook-handlers %set-hook-handlers!)
  (budget-ms %hook-budget-ms)
  (strict? %hook-strict?)
  (window-start %hook-window-start %set-hook-window-start!)
  (spent %hook-spent %set-hook-spent!)
  (reported? %hook-reported? %set-hook-reported?!)
  (enabled? %hook-enabled? %set-hook-enabled?!))

(define (hook-record? value)
  "Return @code{#t} when @var{value} is a hook.

A hook is what @code{define-hook} files in a registry: the name of the event it
listens for, its documentation, its ordered handlers, its budget and its strictness
(M3-02)."
  (%hook? value))

(define (hook-name hook)
  "Return @var{hook}'s name, the event it listens for, as a symbol.

The name is a symbol like @code{view.load-changed} and is compared with the
@code{event} field of the message the host sent, converted to a symbol.  It is the
whole of a hook's public identity: a mode names it, an event triggers it, and a
report prints it."
  (%hook-name hook))

(define (hook-documentation hook)
  "Return @var{hook}'s documentation, the paragraph that says what it is for.

A hook without one is refused at definition time, for the same reason a command
without one is: a thing a user cannot discover is a thing that will surprise them."
  (%hook-documentation hook))

(define (hook-budget-ms hook)
  "Return the milliseconds @var{hook} may spend within any one second.

The budget is a stopwatch over a one-second window, not a deadline per event: an
event that arrives many times a second cannot let a hook take the second.  A hook
that goes over is reported once for that window, and disabled in strict mode."
  (%hook-budget-ms hook))

(define (hook-strict? hook)
  "Return @code{#t} when @var{hook} is disabled after it goes over its budget.

In strict mode the handlers that have not run yet in that dispatch do not run, and
later dispatches skip the hook; a non-strict hook is reported and keeps running."
  (%hook-strict? hook))

(define (hook-enabled? hook)
  "Return @code{#t} while @var{hook} still runs its handlers.

A strict hook is disabled by `dispatch-hook!' when it goes over its budget; every
other hook stays enabled.  A disabled hook is not removed from the registry, so a
report can still say what it was, but `dispatch-hook!' runs nothing for it."
  (%hook-enabled? hook))

(define (hook-handlers hook)
  "Return @var{hook}'s handlers, in the order they will run.

A handler is a procedure called as @code{(HANDLER session event)} by
`dispatch-hook!'.  The result is a fresh list, so a caller may read or sort it
without changing the hook; `add-hook-handler!' and `remove-hook-handler!' are the
writers."
  (append (%hook-handlers hook) '()))

;; ====== The registry ======

;; The hooks a session knows, as an alist of name to hook, newest first (a
;; definition is constant time and an enumeration is one reverse), and the clock
;; its budgets are measured with.  The clock defaults to a millisecond clock but
;; is an argument: a test hands over a vector it moves, so a one-second budget is
;; asserted without sleeping.
(define-record-type <hook-registry>
  (%make-hook-registry entries now)
  %hook-registry?
  (entries %hook-registry-entries %set-hook-registry-entries!)
  (now %hook-registry-clock))

;; Milliseconds from the system's real-time clock, the default the session hands
;; over when it builds its registry.  Guile exposes no portable monotonic clock
;; here, so a backwards adjustment of the wall clock can only postpone a budget
;; window; the values are read as differences and never as dates.
(define (milliseconds-now)
  (inexact->exact (round (/ (* 1000 (get-internal-real-time))
                            internal-time-units-per-second))))

(define* (make-hook-registry #:key (now milliseconds-now))
  "Return an empty hook registry whose budgets are measured with @var{now}.

A registry is a value, not a global: `define-hook' writes into the one it is
handed, so a test starts from an empty one and the session holds the one its event
dispatch reads.  @var{now} is a procedure of no arguments returning whole
milliseconds; a test passes a clock it controls, so the per-second budget is a
property of the code and not of the machine's speed."
  (unless (procedure? now)
    (refuse 'make-hook-registry "a hook registry's clock is a procedure, not ~s" now))
  (%make-hook-registry '() now))

(define (hook-registry? value)
  "Return @code{#t} when @var{value} is a hook registry.

A registry is what @code{make-hook-registry} returns and what @code{define-hook}
writes into; nothing else in the core is one."
  (%hook-registry? value))

;; The registry REGISTRY, or a refusal naming PROCEDURE: every procedure below that
;; takes a registry checks it first, because a registry-shaped mistake should be
;; one sentence and not a record error from three frames down.
(define (check-registry procedure registry)
  (unless (%hook-registry? registry)
    (refuse procedure "the hook registry given to ~a is ~s" procedure registry))
  registry)

(define (hook-registry-ref registry name)
  "Return the hook @var{registry} holds under @var{name}, or @code{#f}.

The lookup is by name, which is the whole of a hook's identity.  @code{#f} means
no such hook -- an empty answer a caller can turn into a refusal that lists the
names it does have."
  (check-registry 'hook-registry-ref registry)
  (let ((entry (and (symbol? name) (assq name (%hook-registry-entries registry)))))
    (and entry (cdr entry))))

(define (hook-registry-hooks registry)
  "Return every hook @var{registry} holds, in the order they were defined.

The order is the one the definitions happened in and not the order the alist keeps
them (newest first): it is the order the files were loaded in, which is what a
report reads and what completion lists before a user types.  The result is a fresh
list, so a caller may sort or filter it without changing the registry."
  (check-registry 'hook-registry-hooks registry)
  (reverse (map cdr (%hook-registry-entries registry))))

(define (hook-registry-snapshot registry)
  "Return a snapshot of @var{registry}'s hooks and handler lists for rollback.

This is internal machinery for loading a user mode file atomically: every hook's
handlers and budget state are copied so a failed file can be undone."
  (check-registry 'hook-registry-snapshot registry)
  (map (lambda (entry)
         (let ((hook (cdr entry)))
           (list (car entry)
                 hook
                 (append (%hook-handlers hook) '())
                 (%hook-window-start hook)
                 (%hook-spent hook)
                 (%hook-reported? hook)
                 (%hook-enabled? hook))))
       (%hook-registry-entries registry)))

(define (restore-hook-registry! registry snapshot)
  "Restore @var{registry}'s hooks and hook state from @var{snapshot} and return it."
  (check-registry 'restore-hook-registry! registry)
  (for-each
   (lambda (row)
     (let ((hook (cadr row)))
       (%set-hook-handlers! hook (append (caddr row) '()))
       (%set-hook-window-start! hook (cadddr row))
       (%set-hook-spent! hook (car (cddddr row)))
       (%set-hook-reported?! hook (cadr (cddddr row)))
       (%set-hook-enabled?! hook (caddr (cddddr row)))))
   snapshot)
  (%set-hook-registry-entries!
   registry
   (map (lambda (row) (cons (car row) (cadr row))) snapshot))
  registry)

(define* (define-hook registry name documentation
                      #:key (budget-ms 50) (strict? #f))
  "Define a hook in @var{registry} and return it.

This is what a mode's file calls when it is loaded: a hook is defined once for
the session, and its handlers are added at load and removed when the file is
unloaded (M3-05).  Enable and disable are per buffer and never touch the registry;
a session-wide hook hears every event, whichever buffer is focused.
@var{name} is the event the hook listens for (a symbol such as
@code{view.load-changed}), @var{documentation} says what it is for, @var{budget-ms}
is the whole number of milliseconds it may spend within any one second, and
@var{strict?} says whether going over that budget disables it.  The defaults are
50 milliseconds and non-strict mode.

@example
(define-hook (session-hooks session) 'view.load-changed
  \"Follow a page's title after a load.\"
  #:budget-ms 40)
@end example

A name that is already defined is refused: a registry that held both would make an
event run one and a report name the other, and the difference would depend on which
file was loaded last.  Two modes that want one event share its hook: the second
looks it up with `hook-registry-ref' and adds its handler, rather than defining the
name again.  A file cannot redefine a hook in place yet; M3-05's reload will
replace the registry rather than edit it."
  (check-registry 'define-hook registry)
  (unless (symbol? name)
    (refuse 'define-hook "a hook's name is a symbol, not ~s" name))
  (unless (documentation? documentation)
    (refuse 'define-hook
            "the hook ~s has no documentation: a hook nobody can describe is undiscoverable"
            name))
  (unless (and (integer? budget-ms) (exact? budget-ms) (> budget-ms 0))
    (refuse 'define-hook
            "a hook's budget is a positive whole number of milliseconds, not ~s"
            budget-ms))
  (unless (boolean? strict?)
    (refuse 'define-hook "a hook's strict mode is a boolean, not ~s" strict?))
  (when (hook-registry-ref registry name)
    (refuse 'define-hook "the hook ~s is already defined" name))
  (let ((hook (%make-hook name documentation '() budget-ms strict? #f 0 #f #t)))
    (%set-hook-registry-entries! registry
                                 (cons (cons name hook)
                                       (%hook-registry-entries registry)))
    hook))

(define (add-hook-handler! registry name handler)
  "Add @var{handler} to the hook @var{name} in @var{registry}, and return the hook.

Handlers run in the order they were added: the first added runs first, and a later
one cannot jump the queue.  @var{handler} is a procedure called as
@code{(HANDLER session event)}, and an unknown name, a value that is not a
procedure and a handler already on the hook are each refused by name -- the last one
because removing a handler would otherwise be ambiguous."
  (check-registry 'add-hook-handler! registry)
  (let ((hook (or (hook-registry-ref registry name)
                (refuse 'add-hook-handler!
                        "there is no hook named ~s; this registry has ~s"
                        name
                        (map hook-name (hook-registry-hooks registry))))))
    (unless (procedure? handler)
      (refuse 'add-hook-handler! "a hook's handler is a procedure, not ~s" handler))
    (when (memq handler (%hook-handlers hook))
      (refuse 'add-hook-handler! "the handler is already on the hook ~s" name))
    (%set-hook-handlers! hook (append (%hook-handlers hook) (list handler)))
    hook))

(define (remove-hook-handler! registry name handler)
  "Remove @var{handler} from the hook @var{name} in @var{registry}, and return the hook.

A handler that is not on the hook is refused rather than silently ignored: a mode
that removed the wrong procedure would otherwise keep running a handler it thinks
is gone.  An unknown hook name is refused the same way."
  (check-registry 'remove-hook-handler! registry)
  (let ((hook (or (hook-registry-ref registry name)
                (refuse 'remove-hook-handler!
                        "there is no hook named ~s; this registry has ~s"
                        name
                        (map hook-name (hook-registry-hooks registry))))))
    (unless (memq handler (%hook-handlers hook))
      (refuse 'remove-hook-handler! "the handler is not on the hook ~s" name))
    (%set-hook-handlers! hook (delq handler (%hook-handlers hook)))
    hook))

;; ====== Running a hook ======

;; The length of a budget window, in milliseconds.  A constant and not a setting:
;; the budget is "per second" in the milestone, and a hook that wants a different
;; amount of work per second says so in its own number.
(define %window-ms 1000)

;; The sentence a raised value gets in a report.  `error' throws `misc-error`
;; with the format template and its irritants in the argument list, so the
;; template is rendered here; a throw of another shape is named by its key,
;; because a report that said "an error" would not say which.
(define (error-sentence key arguments)
  (cond
    [(and (pair? arguments) (string? (car arguments))) (car arguments)]
    [(and (pair? (cdr arguments))
       (string? (cadr arguments))
       (pair? (cddr arguments))
       (list? (caddr arguments)))
     (catch #t
            (lambda () (apply format #f (cadr arguments) (caddr arguments)))
            (lambda (failure . rest) (cadr arguments)))]
    [else (format #f "~a" key)]))

;; Start a fresh budget window at NOW: nothing spent, nothing reported yet.
(define (start-window! hook now)
  (%set-hook-window-start! hook now)
  (%set-hook-spent! hook 0)
  (%set-hook-reported?! hook #f))

;; Start a new window when NOW has left the old one, including a clock that went
;; backwards.  A window is [start, start + 1000); the first dispatch starts one.
(define (tick-window! hook now)
  (let ((start (%hook-window-start hook)))
    (when (or (not start)
            (< now start)
            (>= (- now start) %window-ms))
      (start-window! hook now))))

;; Run HOOK's handlers for SESSION and EVENT, answering the reports in the order
;; they happened.  Each handler is measured and isolated; a failure is a report and
;; the next handler still runs.  When the window's spend goes over the budget, the
;; overrun is reported once and, in strict mode, the hook is disabled and the
;; remaining handlers do not run.
(define (run-handlers! hook name session event clock)
  (let loop ((handlers (%hook-handlers hook)) (position 1) (reports '()))
    (if (null? handlers)
      (reverse reports)
      (let* ((handler (car handlers))
             (before (clock))
             (failure (catch #t
                             (lambda () (handler session event) #f)
                             (lambda (key . arguments) (error-sentence key arguments))))
             (after (clock))
             (elapsed (max 0 (- after before)))
             (reports (if failure
                        (cons (format #f "the hook ~a handler ~a failed: ~a"
                                      name
                                      position
                                      failure)
                              reports)
                        reports)))
        (%set-hook-spent! hook (+ (%hook-spent hook) elapsed))
        (cond
          [(and (> (%hook-spent hook) (%hook-budget-ms hook))
             (not (%hook-reported? hook)))
           (%set-hook-reported?! hook #t)
           (let ((report
                  (format #f
                          "the hook ~a spent ~a ms in one second, over its ~a ms budget"
                          name
                          (%hook-spent hook)
                          (%hook-budget-ms hook))))
             (if (%hook-strict? hook)
               (begin
                 (%set-hook-enabled?! hook #f)
                 (reverse (cons (string-append report "; strict mode disabled it")
                                reports)))
               (loop (cdr handlers) (+ position 1) (cons report reports))))]
          [else (loop (cdr handlers) (+ position 1) reports)])))))

(define (dispatch-hook! registry name session event)
  "Run the hook @var{name} in @var{registry} for @var{session} and @var{event}.

This is the one entry point an event loop calls: the hook is looked up by name, a
disabled or absent hook runs nothing, and the handlers run in the order they were
added.  Each handler is called as @code{(HANDLER session event)} and each is
isolated: a handler that raises is reported and the ones after it still run, so a
hook can never abort the operation that produced the event.

The result is the list of reports, in the order they happened: a failed handler,
and at most one over-budget report per second.  An empty list means every handler
ran and the hook stayed inside its budget.  The reports are plain strings because
the caller shows them where it shows every other message; this module has no echo
area and no host."
  (check-registry 'dispatch-hook! registry)
  (let ((hook (hook-registry-ref registry name)))
    (cond
      [(not hook) '()]
      [(not (%hook-enabled? hook)) '()]
      [else
        (let* ((clock (%hook-registry-clock registry))
               (now (clock)))
          (tick-window! hook now)
          (run-handlers! hook name session event clock))])))
