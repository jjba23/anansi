;; anansi -- the jobs the core watches, spec for `(anansi job)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M3-09's core half: the registry a job lives in, the sentences a person reads, and
;; the two commands that show and stop one.  The *work* is the host's (`anansi-jobs`
;; spawns, bounds and signals the child, and its own suite proves the hang-cancel in
;; under a second); this file proves what the core does with what the host reports.
;;
;; The session tests use a fake host, so the two methods are observed as the requests
;; they are: `job.start` with a kind, its arguments and a budget, and `job.cancel`
;; naming the job.  Nothing here starts a process.

(define-module (veritas unit job)
  #:use-module (veritas veritas)
  #:use-module (anansi job)
  #:use-module (anansi api)
  #:use-module ((anansi session)
                #:select (note-job-progress! note-job-finished! session-messages))
  #:use-module (anansi prompt)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; The sentence of the `job-error' THUNK raised, or #f.
(define (refusal-message thunk)
  (catch 'job-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; The sentence of the `command-error' THUNK raised, or #f.
(define (command-refusal thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; A session over a host that records the requests and mints job ids.
(define (job-session)
  (let ((requests '())
        (views 0))
    (let ((session
           (make-session
            #:request (lambda (method parameters)
                        (set! requests (append requests (list (cons method parameters))))
                        (cond
                          [(equal? "job.start" method)
                           (list (cons "job" (format #f "j~a"
                                                     (length (filter
                                                              (lambda (request)
                                                                (equal? "job.start"
                                                                        (car request)))
                                                              requests)))))]
                          [(equal? "view.create" method)
                           (set! views (+ views 1))
                           (list (cons "view" (format #f "v~a" views)))]
                          [else '()]))
            #:close (lambda () #t)
            #:send (lambda (message) #t))))
      (cons session (lambda () requests)))))

;; The requests a session made, newest last, as `(method . params)` pairs.
(define (requests-made pair)
  ((cdr pair)))

;; The first request a session made with METHOD, or #f.
(define (request-with pair method)
  (let ((found (find (lambda (request) (equal? method (car request)))
                     (requests-made pair))))
    (and found (cdr found))))

;; The buffer with ADDRESS, or #f.
(define (buffer-with session address)
  (find (lambda (buffer) (equal? (buffer-url buffer) address))
        (session-buffers session)))

(define job-suite
  (suite "a job is the host's process and the core's row"
    (test "a job's state is what the host reported, newest first"
      (let ((registry (make-job-registry)))
        (let ((first (job-registry-record! registry
                                           (make-job #:id "j1" #:kind "crawl")))
              (second (job-registry-record! registry
                                            (make-job #:id "j2" #:kind "check-bookmarks"))))
          (assert-equal #:expect '("j2" "j1")
            #:got (map job-id (job-registry-jobs registry))
            #:name "the newest job is first")
          (assert-true (eq? second (job-registry-ref registry "j2"))
            #:name "a job is looked up by the id the host minted")
          (assert-equal #:expect #f
            #:got (job-registry-ref registry "j9")
            #:name "an id nobody minted is #f, not a refusal")
          (assert-true (job-registry-running? registry)
            #:name "two running jobs mean the registry is running")
          (job-registry-record! registry first)
          (assert-equal #:expect 2
            #:got (length (job-registry-jobs registry))
            #:name "reporting the same id again replaces its job, never duplicates it"))))

    (test "progress moves a running job and never a finished one"
      (let ((job (make-job #:id "j1" #:kind "crawl")))
        (job-note job #:fraction 0.25 #:urls 10 #:message "ten pages")
        (assert-equal #:expect 0.25 #:got (job-fraction job)
          #:name "the fraction is the child's own estimate")
        (assert-equal #:expect 10 #:got (job-urls job)
          #:name "and the URL count, which is what the URL budget is compared with")
        (assert-equal #:expect "ten pages" #:got (job-message job)
          #:name "and the newest line it said")
        (job-note job #:fraction 7)
        (assert-equal #:expect 0.25 #:got (job-fraction job)
          #:name "a fraction outside 0..1 is ignored rather than drawn")
        (job-finish job #:status 'budget #:reason "the URL budget ran out")
        (job-note job #:fraction 0.9 #:urls 999)
        (assert-equal #:expect 0.25 #:got (job-fraction job)
          #:name "a late progress line cannot move a job that ended")
        (assert-equal #:expect 'budget #:got (job-status job)
          #:name "and the status stays the host's answer")))

    (test "a job ends as one of the four the protocol names, and never as running"
      (let ((job (make-job #:id "j1" #:kind "crawl")))
        (assert-equal #:expect 'running
          #:got (job-status (make-job #:id "j2" #:kind "crawl"))
          #:name "a job starts running")
        (assert-matches #:pattern (make-regexp "not running")
          #:got (refusal-message (lambda () (job-finish job #:status 'running)))
          #:name "ending a job by running it is refused")
        (assert-matches #:pattern (make-regexp "one of \\(exited failed cancelled budget\\)")
          #:got (refusal-message (lambda () (job-finish job #:status 'vanished)))
          #:name "a status the protocol does not name is refused and listed")
        (assert-equal #:expect 'exited
          #:got (job-status (job-finish job #:status 'exited #:code 0))
          #:name "a clean end is its own status")
        (assert-equal #:expect 0 #:got (job-code job)
          #:name "with the child's exit status")))

    (test "a job's line says what it is doing, or how it ended"
      (let ((job (make-job #:id "j1" #:kind "crawl")))
        (job-note job #:fraction 0.5 #:urls 12 #:message "half way")
        (assert-equal #:expect "j1 crawl -- running, 50%, 12 urls: half way"
          #:got (job-summary job)
          #:name "a running job names its kind, its share and its count")
        (job-finish job #:status 'budget #:reason "the time budget of 60 seconds ran out")
        (assert-equal #:expect
          "j1 crawl -- budget after 12 urls: the time budget of 60 seconds ran out"
          #:got (job-summary job)
          #:name "an ended one names its status and why")
        (assert-equal #:expect '(#t #f)
          #:got (list (and (string-contains (job-summary job) "-- budget") #t)
                      (job-running? job))
          #:name "and its row says it is not running any more")))

    (test "a job's moments are recorded, and the registry names the latest of a kind"
      (let* ((registry (make-job-registry))
             (job (make-job #:id "j1" #:kind "fetch-list")))
        (assert-true (number? (job-started job))
          #:name "a job records the moment it was minted")
        (assert-equal #:expect #f
          #:got (job-finished job)
          #:name "a running job has no finish moment")
        (job-registry-record! registry job)
        (job-registry-record! registry (make-job #:id "j2" #:kind "crawl"))
        (assert-equal #:expect "j1"
          #:got (job-id (job-registry-latest registry "fetch-list"))
          #:name "the latest job of a kind is found by that kind")
        (assert-equal #:expect #f
          #:got (job-registry-latest registry "import-history")
          #:name "a kind with no job answers #f")
        (job-finish job #:status 'exited #:code 0)
        (assert-true (number? (job-finished job))
          #:name "ending a job records the finish moment")))

    (test "the registry's report counts the running jobs and lists every one"
      (let ((registry (make-job-registry)))
        (job-registry-record! registry (make-job #:id "j1" #:kind "crawl"))
        (job-registry-record! registry (make-job #:id "j2" #:kind "import-history"))
        (job-finish (job-registry-ref registry "j2") #:status 'exited #:code 0)
        (let ((rows (job-registry-report registry)))
          (assert-equal #:expect "2 jobs: 1 running"
            #:got (car rows)
            #:name "the header counts what is still going")
          (assert-equal #:expect 3
            #:got (length rows)
            #:name "and every job gets its own row"))))

    ;; ====== The session's half ======
    (test "job.start asks for a budgeted job and records the id it was answered"
      (let* ((pair (job-session))
             (session (car pair)))
        (let ((job (session-start-job! session "crawl"
                                       #:arguments '(("url" . "https://example.org/"))
                                       #:seconds 60
                                       #:urls 50)))
          (assert-true (job? job)
            #:name "the procedure answers the job it recorded")
          (assert-equal #:expect "j1" #:got (job-id job)
            #:name "whose id is the host's")
          (assert-equal #:expect '("j1")
            #:got (map job-id (job-registry-jobs (session-jobs session)))
            #:name "and the registry holds it")
          (let ((params (request-with pair "job.start")))
            (assert-equal #:expect "crawl" #:got (assoc-ref params "kind")
              #:name "the request names the kind")
            (assert-equal #:expect 60
              #:got (assoc-ref (assoc-ref params "budget") "seconds")
              #:name "and the time budget")
            (assert-equal #:expect 50
              #:got (assoc-ref (assoc-ref params "budget") "urls")
              #:name "and the URL budget")
            (assert-equal #:expect '(("url" . "https://example.org/"))
              #:got (assoc-ref params "arguments")
              #:name "and the kind's own arguments")))))

    (test "a progress event moves the job it names and an unknown job is dropped"
      (let* ((pair (job-session))
             (session (car pair))
             (job (session-start-job! session "crawl")))
        (note-job-progress! session
                            '(("event" . "job.progress") ("job" . "j1")
                              ("kind" . "crawl") ("fraction" . 0.5)
                              ("urls" . 4) ("message" . "four pages")))
        (assert-equal #:expect 0.5 #:got (job-fraction job)
          #:name "the fraction reached the job")
        (assert-equal #:expect 4 #:got (job-urls job)
          #:name "and so did the URL count")
        (assert-equal #:expect #f
          #:got (note-job-progress!
                 session
                 '(("event" . "job.progress") ("job" . "j9") ("fraction" . 0.9)))
          #:name "a report for a job this session never started is dropped")))

    (test "a finished event ends the job, says why, and leaves a message"
      (let* ((pair (job-session))
             (session (car pair))
             (job (session-start-job! session "crawl")))
        (note-job-finished! session
                            '(("event" . "job.finished") ("job" . "j1")
                              ("kind" . "crawl") ("status" . "cancelled")
                              ("reason" . "SIGKILL from the browser asked it to stop")))
        (assert-equal #:expect 'cancelled #:got (job-status job)
          #:name "the status is the host's word")
        (assert-equal #:expect "SIGKILL from the browser asked it to stop"
          #:got (job-reason job)
          #:name "and the reason is the sentence the host sent")
        (assert-true
          (and (any (lambda (message) (string-contains message "-- cancelled"))
                    (session-messages session))
            #t)
          #:name "the end is left in *Messages*, where a person reads it later")))

    (test "a status the protocol does not have is recorded as failed"
      (let* ((pair (job-session))
             (session (car pair))
             (job (session-start-job! session "crawl")))
        (note-job-finished! session
                            '(("event" . "job.finished") ("job" . "j1")
                              ("status" . "vanished")))
        (assert-equal #:expect 'failed #:got (job-status job)
          #:name "a job the core cannot describe is over, not running forever")))

    (test "the jobs command shows a *Jobs* buffer built from the registry"
      (let* ((pair (job-session))
             (session (car pair)))
        (session-start-job! session "crawl")
        (session-dispatch session 'jobs '())
        (let ((buffer (buffer-with session "anansi:jobs")))
          (assert-true (and buffer (buffer? buffer))
            #:name "the *Jobs* buffer is showing")
          (when buffer
            (assert-equal #:expect "*Jobs*" #:got (buffer-title buffer)
              #:name "with its name on the mode line")
            (assert-equal #:expect 'transcript #:got (buffer-page buffer)
              #:name "and the core's row page as its document")))
        (assert-true
          (and (any (lambda (message) (string-contains message "running"))
                    (session-messages session))
            #t)
          #:name "and the rows say what is running")))

    (test "the job-cancel command names the running jobs and cancels the chosen one"
      (let* ((pair (job-session))
             (session (car pair)))
        (assert-matches #:pattern (make-regexp "there is no job to cancel")
          #:got (command-refusal (lambda () (session-dispatch session 'job-cancel '())))
          #:name "a session with no job says so by name")
        (session-start-job! session "crawl")
        (session-dispatch session 'job-cancel '())
        (let ((prompt (session-prompt-buffer session)))
          (assert-true (prompt? prompt)
            #:name "the command opens a prompt over the running jobs")
          (assert-equal #:expect '("j1")
            #:got (map prompt-row-id (prompt-rows prompt))
            #:name "with one row per running job")
          (session-submit-prompt! session)
          (assert-equal #:expect "j1"
            #:got (assoc-ref (request-with pair "job.cancel") "job")
            #:name "choosing the row asks the host to cancel that job"))))))

(define (spec)
  (veritas-run job-suite))
