;; anansi -- the budget gate M7-01 asks for, and the WebKit halves (M9-09, #48).
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The artifact is a measurement (`maak bench`, M0-10, `maak bench-webkit`,
;; M9-09, or `maak bench-webkit-native`, #48); this program is the rule that
;; turns it into a gate.  It reads the artifact and the baseline in
;; =config/budgets.scm=, compares every scenario *separately*, and fails when one
;; of them is more than the baseline plus its tolerance -- 10% by default, the
;; number README.org Section 7.5 sets.  A regression names the scenario, the
;; number it measured, the number the baseline allows and the factor.
;;
;; Three suites live in the baseline and stay apart: =scenarios= is the
;; walking-skeleton artifact (=reports/bench/walking-skeleton.json=, measured with
;; the scripted double), =webkit-scenarios= is the off-screen WebKit budget
;; artifact (=reports/bench/webkit.json=, measured against real WebKitGTK, M9-09),
;; and =webkit-native-scenarios= is the windowed WebKit session's artifact
;; (=reports/bench/webkit-native.json=, #48).  The WebKit rows are selected with
;; =--webkit= or =--webkit-native= and are named =webkit.<path>.p95_ms= or
;; =webkit-native.<path>.p95_ms=, so a WebKit regression cannot hide behind the
;; scripted double's fast numbers or the other way around.
;;
;; Within a suite the paths stay separate: startup, the IPC round trip and prompt
;; ranking are the input/command side, and each present backend is its own
;; scenario, so a frame regression cannot hide behind a fast command or the other
;; way around.
;;
;; A scenario the artifact does not carry is a failure, not a pass.  A run that
;; skipped the measurement has not met the budget, and the artifact's own =gaps=
;; list says why; the gate says which scenario was missing so a reader does not
;; mistake a skip for a green number.
;;
;; Options:
;;   --artifact PATH    the bench artifact  (default reports/bench/walking-skeleton.json)
;;   --baseline PATH    the budget baseline (default config/budgets.scm)
;;   --webkit           compare the WebKit suite (config/budgets.scm's
;;                      =webkit-scenarios=) against the WebKit artifact (default
;;                      reports/bench/webkit.json)
;;   --webkit-native   compare the windowed WebKit suite (config/budgets.scm's
;;                      =webkit-native-scenarios=) against its artifact (default
;;                      reports/bench/webkit-native.json)
;;   --seed FACTOR      pretend every scenario measured FACTOR x its baseline; this
;;                      is how the gate proves it catches a regression.  1.11 is the
;;                      first value over a 10% tolerance (1.10 is the boundary and
;;                      passes), and `maak budget-seed' runs it over all three suites.
;;   --expect-failure   exit 0 only when at least one scenario is over budget
;;   --quiet            print only the summary
;;
;; Exit status: 0 when every measured scenario is inside its budget (or when
;; --expect-failure saw a regression), 1 otherwise, 2 for an unusable input.

(use-modules (ice-9 format)
             (ice-9 match)
             (json)
             (srfi srfi-1)
             (srfi srfi-13))

(define %default-artifact "reports/bench/walking-skeleton.json")
(define %default-webkit-artifact "reports/bench/webkit.json")
(define %default-webkit-native-artifact "reports/bench/webkit-native.json")
(define %default-baseline "config/budgets.scm")

;; The value an option carries after it, or FALLBACK when the option is absent.
(define (option-value arguments flag fallback)
  (let ((rest (member flag arguments)))
    (if (and (pair? rest) (pair? (cdr rest)))
      (cadr rest)
      fallback)))

(define (option? arguments flag)
  (and (member flag arguments) #t))

(define (number-option arguments flag fallback)
  (let ((value (option-value arguments flag #f)))
    (if value
      (let ((number (string->number value)))
        (unless number
          (format (current-error-port) "budget-gate: ~a wants a number, not ~s~%"
                  flag value)
          (exit 2))
        number)
      fallback)))

;; A field of a JSON object (an alist with string keys), or #f.
(define (field object name)
  (and (list? object) (assoc-ref object name)))

;; One scenario's measured value in the artifact, or #f when it is not there.
;; The names are the baseline's, so a typo in one file is a missing scenario and
;; not a silently unchecked budget.
(define (measured artifact scenario)
  (define (histogram-value object)
    (field (field object "histogram") "p95_ms"))
  (cond
    [(string=? scenario "startup.host_listening_ms")
     (field (field artifact "startup") "host_listening_ms")]
    [(string=? scenario "startup.launcher_to_core_ms")
     (field (field artifact "startup") "launcher_to_core_ms")]
    [(string=? scenario "ipc_round_trip.p95_ms")
     (field (field artifact "ipc_round_trip") "p95_ms")]
    [(string=? scenario "prompt_rank.p95_ms")
     (histogram-value (field artifact "prompt_rank"))]
    [(string=? scenario "prompt_rank_handler.p95_ms")
     (histogram-value (field artifact "prompt_rank_handler"))]
    [(string=? scenario "chrome_render.p95_ms")
     (field (field artifact "chrome_render") "p95_ms")]
    [(string-prefix? "present." scenario)
     (let* ((backend (substring scenario (string-length "present.")
                                (- (string-length scenario)
                                   (string-length ".p95_ms"))))
            (presents (field artifact "present")))
       (and (vector? presents)
         (let ((entry (find (lambda (present)
                              (equal? (field present "backend") backend))
                            (vector->list presents))))
           (and entry (histogram-value entry)))))]
    ;; The WebKit budget artifact's rows are named after the path they measure:
    ;; `webkit.input-to-frame.p95_ms' reads the artifact's `input_to_frame.p95_ms'.
    ;; A row the artifact does not carry answers #f and fails as UNMEASURED below.
    [(string-prefix? "webkit." scenario)
     (let* ((suffix ".p95_ms")
            (stem (- (string-length scenario) (string-length suffix))))
       (and (> stem (string-length "webkit."))
         (equal? (substring scenario stem) suffix)
         (let* ((path (substring scenario (string-length "webkit.") stem))
                (key (string-join (string-split path #\-) "_")))
           (field (field artifact key) "p95_ms"))))]
    ;; The windowed WebKit artifact's rows follow the same rule with their own
    ;; prefix: `webkit-native.input-to-paint.p95_ms' reads `input_to_paint.p95_ms'.
    [(string-prefix? "webkit-native." scenario)
     (let* ((suffix ".p95_ms")
            (stem (- (string-length scenario) (string-length suffix))))
       (and (> stem (string-length "webkit-native."))
         (equal? (substring scenario stem) suffix)
         (let* ((path (substring scenario (string-length "webkit-native.") stem))
                (key (string-join (string-split path #\-) "_")))
           (field (field artifact key) "p95_ms"))))]
    [else #f]))

;; Every scenario the baseline names for one suite, with its budget.  A baseline
;; that is not a list of `(name . number)' pairs is an unusable input, not a pass.
(define (baseline-scenarios baseline suite)
  (let ((scenarios (assoc-ref baseline suite)))
    (unless (and (list? scenarios)
              (every (lambda (entry)
                       (and (pair? entry) (string? (car entry)) (number? (cdr entry))))
                     scenarios))
      (format (current-error-port)
              "budget-gate: the baseline's ~a are (name . milliseconds) pairs~%"
              suite)
      (exit 2))
    scenarios))

;; The whole gate: answer the number of scenarios over budget.
(define (check artifact scenarios tolerance seed quiet?)
  (define over 0)
  (for-each
   (lambda (entry)
     (let* ((scenario (car entry))
            (budget (cdr entry))
            (limit (* budget (+ 1 tolerance)))
            (value (or (and seed (* budget seed))
                     (measured artifact scenario))))
       (cond
         [(not (number? value))
          (set! over (+ over 1))
          (format (current-error-port)
                  "budget-gate: UNMEASURED ~a (a skip is not a pass)~%"
                  scenario)]
         [(> value limit)
          (set! over (+ over 1))
          (format (current-error-port)
                  "budget-gate: OVER ~a ~,3f > ~,3f ms (baseline ~,3f, ~,2fx)~%"
                  scenario value limit budget (/ value budget))]
         [(not quiet?)
          (format #t "budget-gate: ok ~a ~,3f ms (budget ~,3f)~%"
                  scenario value limit)])))
   scenarios)
  over)

(define (main arguments)
  (define webkit? (option? arguments "--webkit"))
  (define webkit-native? (option? arguments "--webkit-native"))
  (define suite (cond
                  [webkit-native? 'webkit-native-scenarios]
                  [webkit? 'webkit-scenarios]
                  [else 'scenarios]))
  (define artifact-path
    (option-value arguments "--artifact"
                  (cond
                    [webkit-native? %default-webkit-native-artifact]
                    [webkit? %default-webkit-artifact]
                    [else %default-artifact])))
  (define baseline-path (option-value arguments "--baseline" %default-baseline))
  (define tolerance 0.10)
  (define seed (number-option arguments "--seed" #f))
  (define expect-failure? (option? arguments "--expect-failure"))
  (define quiet? (option? arguments "--quiet"))
  (define baseline
    (catch #t
           (lambda () (call-with-input-file baseline-path read))
           (lambda (key . arguments)
             (format (current-error-port) "budget-gate: cannot read ~a: ~a~%"
                     baseline-path (if (pair? arguments) (car arguments) key))
             (exit 2))))
  (define artifact
    (if seed
      '()
      (catch #t
             (lambda () (call-with-input-file artifact-path json->scm))
             (lambda (key . arguments)
               (format (current-error-port) "budget-gate: cannot read ~a: ~a~%"
                       artifact-path (if (pair? arguments) (car arguments) key))
               (exit 2)))))
  (define scenarios (baseline-scenarios baseline suite))
  (define over (check artifact scenarios tolerance seed quiet?))
  (define total (length scenarios))
  (format #t "budget-gate: ~a scenario~a, ~a over budget~a~a~%"
          total (if (= total 1) "" "s") over
          (if seed (format #f " (seeded at ~,2fx the baseline)" seed) "")
          (cond
            [webkit-native? " [webkit-native]"]
            [webkit? " [webkit]"]
            [else ""]))
  (cond
    [expect-failure?
      ;; The gate must have refused the seeded artifact.  A clean run here is the
      ;; gate failing to catch what it exists for.
      (if (> over 0)
        (begin
          (format #t "budget-gate: the gate refused the seeded regression, as it must~%")
          (exit 0))
        (begin
          (format (current-error-port)
                  "budget-gate: the gate accepted a seeded ~,2fx artifact~%" seed)
          (exit 1)))]
    [else (exit (if (> over 0) 1 0))]))

(main (cdr (command-line)))
