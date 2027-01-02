;; anansi -- the jobs the core is watching
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A job's state in the core: what the host reported, in a shape the *Jobs* buffer
;; and the echo area can draw (README.md, the event loop and the concurrency; task M3-09).
;;
;; The *work* is not here.  A job is a child process the host spawns, signals and
;; bounds; the core asks for one (`job.start`), cancels one (`job.cancel`) and is
;; told what happened (`job.progress`, `job.finished`).  This module is the part the
;; core owns: the registry of what is running, the newest progress for each job, and
;; the sentences a person reads.
;;
;; *Why progress is coalesced and the end is not.*  The protocol says so, and the
;; reason is the same one a title has: only the newest fraction of a job's work is
;; meaningful, so an undelivered progress may be dropped.  A finished report may
;; not: a dropped end leaves a job on screen forever, so the registry keeps the end
;; and a job that has ended stays in the list until it is cleared.
;;
;; *A job's state is its status.*  `running`, then one of the four ends the protocol
;; names -- `exited`, `failed`, `cancelled`, `budget`.  The four are separate because
;; the person's next action differs: only `failed` is a fault, and `budget` is the
;; answer to "why did my crawl stop at 1,000 pages?".
;;
;; Nothing here spawns a process, reads a file, names an OS or runs on the frame
;; path (invariant 12, and the reason a job is a process the host owns).

(define-module (anansi job)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (job-statuses
            make-job
            job?
            job-id
            job-kind
            job-status
            job-fraction
            job-urls
            job-message
            job-reason
            job-code
            job-started
            job-finished
            job-running?
            job-note
            job-finish
            job-summary
            job-row
            make-job-registry
            job-registry?
            job-registry-record!
            job-registry-ref
            job-registry-jobs
            job-registry-latest
            job-registry-running?

            job-registry-report
            job-registry-rows))

;; The statuses a job may have, in the order the schema lists the four ends.
(define (job-statuses)
  "Return a job's statuses: @code{running} and the four ends the protocol names.

@code{exited} is a clean end, @code{failed} is a fault, @code{cancelled} is somebody
asking it to stop, and @code{budget} is its time or URL bound running out.  The four
are separate because a person's next action differs for each."
  '(running exited failed cancelled budget))

(define (refuse procedure message . arguments)
  (apply scm-error 'job-error procedure message arguments (list #f)))

;; ====== One job ======

(define-record-type <job>
  (%make-job id kind status fraction urls message reason code started finished)
  %job?
  (id %job-id)
  (kind %job-kind)
  ;; The status: `running` or one of the four ends.
  (status %job-status %set-job-status!)
  ;; How far it says it has got, from 0 to 1, or #f when it has not said.
  (fraction %job-fraction %set-job-fraction!)
  ;; How many addresses it has visited, or #f.
  (urls %job-urls %set-job-urls!)
  ;; The newest line it said, or #f.
  (message %job-message %set-job-message!)
  ;; Why it ended, or #f for a clean exit.
  (reason %job-reason %set-job-reason!)
  ;; Its exit code, when it exited normally.
  (code %job-code %set-job-code!)
  ;; The moment the job was minted and the moment it ended, in seconds since the
  ;; epoch.  A job that is still running has no finished moment; the two let a
  ;; report say when the last run happened without keeping a second clock.
  (started %job-started)
  (finished %job-finished %set-job-finished!))

(define (job? value)
  "Return @code{#t} when @var{value} is a supervised job."
  (%job? value))

(define (job-id job)
  "Return @var{job}'s id, the host's name for the process tree."
  (%job-id job))

(define (job-kind job)
  "Return @var{job}'s kind: the command the job runs."
  (%job-kind job))

(define (job-status job)
  "Return @var{job}'s status: @code{running} or one of the four ends."
  (%job-status job))

(define (job-fraction job)
  "Return how far @var{job} says it has got, from 0 to 1, or @code{#f}."
  (%job-fraction job))

(define (job-urls job)
  "Return how many addresses @var{job} has visited, or @code{#f}."
  (%job-urls job))

(define (job-message job)
  "Return the newest line @var{job} said, or @code{#f}."
  (%job-message job))

(define (job-reason job)
  "Return why @var{job} ended, or @code{#f} for a clean exit."
  (%job-reason job))

(define (job-code job)
  "Return @var{job}'s exit code when it exited normally, or @code{#f}."
  (%job-code job))

(define (job-started job)
  "Return the seconds since the epoch when @var{job} was minted."
  (unless (job? job)
    (refuse 'job-started "a start time is asked of a job, not ~s" job))
  (%job-started job))

(define (job-finished job)
  "Return the seconds since the epoch when @var{job} ended, or @code{#f} while it runs."
  (unless (job? job)
    (refuse 'job-finished "a finish time is asked of a job, not ~s" job))
  (%job-finished job))

(define* (make-job #:key id kind (status 'running) (started (current-time)))
  "Return a job called @var{id} of @var{kind}, running unless @var{status} says otherwise."
  (unless (and (string? id) (not (string-null? id)))
    (refuse 'make-job "a job's id is a non-empty string, not ~s" id))
  (unless (and (string? kind) (not (string-null? kind)))
    (refuse 'make-job "a job's kind is a non-empty string, not ~s" kind))
  (unless (memq status (job-statuses))
    (refuse 'make-job "a job's status is one of ~s, not ~s" (job-statuses) status))
  (%make-job id kind status #f #f #f #f #f started #f))

(define (job-running? job)
  "Return @code{#t} when @var{job} has not ended."
  (eq? (job-status job) 'running))

;; Record one progress report: the fraction and URL count the newest line carried,
;; and the line itself.  A report is coalesced by the time it reaches the core, so
;; this is the newest state and never a history.
(define* (job-note job #:key fraction urls message)
  "Record @var{job}'s newest progress and return it.

A job that has ended is left alone: a late progress line from a process the host
already reported the end of describes work nobody is waiting for, and letting it
move the bar would make a finished job look alive."
  (unless (job? job)
    (refuse 'job-note "progress is noted on a job, not ~s" job))
  (when (job-running? job)
    (when (and (real? fraction) (>= fraction 0) (<= fraction 1))
      (%set-job-fraction! job fraction))
    (when (and (integer? urls) (>= urls 0))
      (%set-job-urls! job urls))
    (when (string? message)
      (%set-job-message! job message)))
  job)

(define* (job-finish job #:key status (reason #f) (code #f))
  "End @var{job} with @var{status}, and return it.

@var{status} is one of the four ends `job-statuses' names; @code{running} is
refused, because a job does not end by running.  A status the core does not know is
refused too: the protocol closes the set, and a job whose state came from a newer
host would be a job the *Jobs* buffer could not describe."
  (unless (job? job)
    (refuse 'job-finish "a job is finished, not ~s" job))
  (unless (and (memq status (job-statuses)) (not (eq? status 'running)))
    (refuse 'job-finish
            "a job ends as one of ~s, not ~s"
            (delete 'running (job-statuses))
            status))
  (%set-job-status! job status)
  (%set-job-reason! job reason)
  (%set-job-code! job code)
  (%set-job-finished! job (current-time))
  job)

;; One line of a job's state, for the *Jobs* buffer and the echo area: what it is,
;; how far it got, and how it ended.
(define (job-summary job)
  "Return @var{job} as one line a person reads.

A running job says its kind, its percentage and its URL count; an ended one says
its kind and how it ended, with the reason when it had one.  It is one line because
the *Jobs* buffer is a list and the echo area is a row, and a job that needed two
lines would be a job the two places draw differently."
  (unless (job? job)
    (refuse 'job-summary "a summary is asked of a job, not ~s" job))
  (let* ((urls (job-urls job))
         (said (job-message job))
         (reason (job-reason job)))
    (if (job-running? job)
      (string-append
       (format #f "~a ~a -- running" (job-id job) (job-kind job))
       (if (job-fraction job)
         (format #f ", ~a%" (inexact->exact (round (* 100 (job-fraction job)))))
         "")
       (if urls (format #f ", ~a urls" urls) "")
       (if said (string-append ": " said) ""))
      (string-append
       (format #f "~a ~a -- ~a" (job-id job) (job-kind job) (job-status job))
       (if urls (format #f " after ~a urls" urls) "")
       (cond
         [(and (eq? (job-status job) 'exited) (job-code job))
          (format #f " (exit ~a)" (job-code job))]
         [(job-code job) (format #f " (exit ~a)" (job-code job))]
         [else ""])
       (if reason (string-append ": " reason) "")))))

;; The strip row a job would make, for a chrome that lists them.
(define (job-row job)
  "Return @var{job} as a @code{(id summary running?)} triple.

It is the smallest shape a row can be: what to name it by, what to draw, and
whether it is still going, so a window can sort the running ones first without
parsing the sentence."
  (unless (job? job)
    (refuse 'job-row "a row is asked of a job, not ~s" job))
  (list (job-id job) (job-summary job) (job-running? job)))

;; ====== The registry ======

;; The jobs a session knows, newest first, as an alist of id to job.  A session has
;; tens of jobs at most, and the list is read when a command runs or an event
;; arrives -- never per frame -- so an alist with `assoc' is the right shape.
(define-record-type <job-registry>
  (%make-job-registry entries)
  %job-registry?
  (entries %job-registry-entries %set-job-registry-entries!))

(define (job-registry? value)
  "Return @code{#t} when @var{value} is a job registry."
  (%job-registry? value))

(define (make-job-registry)
  "Return an empty job registry."
  (%make-job-registry '()))

(define (check-registry procedure registry)
  (unless (job-registry? registry)
    (refuse procedure "a job registry is needed here, not ~s" registry))
  registry)

(define (job-registry-record! registry job)
  "Put @var{job} in @var{registry}, newest first, and return it.

A job the registry already holds is *replaced*: the host mints one id per process,
and the same id arriving again is a report about the same job, not a second one."
  (check-registry 'job-registry-record! registry)
  (unless (job? job)
    (refuse 'job-registry-record! "a registry holds jobs, not ~s" job))
  (%set-job-registry-entries!
   registry
   (cons (cons (job-id job) job)
         (assoc-remove! (%job-registry-entries registry) (job-id job))))
  job)

(define (assoc-remove! entries id)
  (filter (lambda (entry) (not (equal? (car entry) id))) entries))

(define (job-registry-ref registry id)
  "Return the job @var{registry} holds under @var{id}, or @code{#f}."
  (check-registry 'job-registry-ref registry)
  (let ((entry (and (string? id) (assoc id (%job-registry-entries registry)))))
    (and entry (cdr entry))))

(define (job-registry-jobs registry)
  "Return every job in @var{registry}, newest first."
  (check-registry 'job-registry-jobs registry)
  (map cdr (%job-registry-entries registry)))

(define (job-registry-latest registry kind)
  "Return the newest job in @var{registry} whose kind is @var{kind}, or @code{#f}.

It is the one question a report about the last refresh asks: the registry keeps
the ended jobs, and the first job of a kind in newest-first order is the run a
person means."
  (check-registry 'job-registry-latest registry)
  (find (lambda (job) (equal? (job-kind job) kind))
        (job-registry-jobs registry)))

(define (job-registry-running? registry)
  "Return @code{#t} when any job in @var{registry} is still running."
  (check-registry 'job-registry-running? registry)
  (any job-running? (job-registry-jobs registry)))

(define (job-registry-report registry)
  "Return @var{registry} as lines: a header, then one line per job, newest first."
  (check-registry 'job-registry-report registry)
  (let ((jobs (job-registry-jobs registry)))
    (cons (format #f "~a job~a: ~a running"
                  (length jobs)
                  (if (= 1 (length jobs)) "" "s")
                  (length (filter job-running? jobs)))
          (map job-summary jobs))))

(define (job-registry-rows registry)
  "Return @var{registry} as the rows the *Jobs* buffer shows.

It is `job-registry-report''s text, one row per line, which is what a page of rows
is: the header says how many are running, and each job's own line says what became
of it."
  (job-registry-report registry))
