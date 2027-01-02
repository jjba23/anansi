;; anansi -- the downloads the core watches, spec for `(anansi download)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M4-09's core half: the registry a download lives in, the sentences a person reads,
;; the four commands, and the two events that move a row.
;;
;; The *work* is the host's: the engine writes the file under a name and directory the
;; host chose, and `anansi-host` has its own tests for the safe name, the progress
;; coalescing and the opener.  This file proves what the core does with what the host
;; reports, and that the core never names a path or a program of its own.
;;
;; The session tests use a fake host, so the three methods are observed as the requests
;; they are: `download.cancel`, `download.open` and `download.reveal`, each naming the
;; download the prompt's chosen row stood for.

(define-module (veritas unit download)
  #:use-module (veritas veritas)
  #:use-module (anansi download)
  #:use-module (anansi download-file)
  #:use-module (anansi api)
  #:use-module (anansi core)
  #:use-module ((anansi session)
                #:select (note-download-progress!
                          note-download-finished!
                          session-downloads
                          session-messages))
  #:use-module (anansi prompt)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:export (spec))

;; The sentence of the `download-error' THUNK raised, or #f.
(define (refusal-message thunk)
  (catch 'download-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; The sentence of the `command-error' THUNK raised, or #f.
(define (command-refusal thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; A session over a host that records the requests and mints view ids.
(define (download-session)
  (let ((requests '())
        (views 0))
    (let ((session
           (make-session
            #:request (lambda (method parameters)
                        (set! requests (append requests (list (cons method parameters))))
                        (cond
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

;; A progress report as the host sends it, through the session's own handler.
(define* (progress session id #:key (received 0) (total #f) (name "report.pdf")
                   (path "/home/joe/Downloads/report.pdf")
                   (url "https://example.org/report.pdf"))
  (note-download-progress!
   session
   (append (list (cons "event" "download.progress")
                 (cons "download" id)
                 (cons "name" name)
                 (cons "path" path)
                 (cons "received" received))
           (if total (list (cons "total" total)) '())
           (if url (list (cons "url" url)) '()))))

;; A finished report as the host sends it, through the session's own handler.
(define* (finished session id status #:key (reason #f))
  (note-download-finished!
   session
   (append (list (cons "event" "download.finished")
                 (cons "download" id)
                 (cons "status" status)
                 (cons "path" "/home/joe/Downloads/report.pdf"))
           (if reason (list (cons "reason" reason)) '()))))

(define download-suite
  (suite "a download is the host's file and the core's row"
    (test "a download says what it is writing and how far it has got"
      (let ((download (make-download #:id "d1"
                                     #:name "report.pdf"
                                     #:path "/home/joe/Downloads/report.pdf"
                                     #:url "https://example.org/report.pdf")))
        (assert-equal #:expect "d1" #:got (download-id download)
          #:name "the id is the host's")
        (assert-equal #:expect 'running #:got (download-status download)
          #:name "a download starts running")
        (assert-equal #:expect 0 #:got (download-received download)
          #:name "with no bytes written")
        (assert-equal #:expect #f #:got (download-total download)
          #:name "and no total until the engine knows one")
        (assert-equal #:expect #f #:got (download-fraction download)
          #:name "so no share either")
        (download-note download #:received 40 #:total 100)
        (assert-equal #:expect 2/5 #:got (download-fraction download)
          #:name "the share is the byte counts', not a number the core invented")
        (assert-equal
          #:expect "d1 report.pdf -- running, 40% (40 of 100 bytes)"
          #:got (download-summary download)
          #:name "and the line a person reads says both")))

    (test "a download ends as one of the three the protocol names, and never as running"
      (let ((download (make-download #:id "d1" #:name "a.bin" #:path "/tmp/a.bin")))
        (assert-matches #:pattern (make-regexp "not running")
          #:got (refusal-message (lambda () (download-finish download #:status 'running)))
          #:name "ending a download by running it is refused")
        (assert-matches #:pattern (make-regexp "one of \\(completed cancelled failed\\)")
          #:got (refusal-message (lambda () (download-finish download #:status 'paused)))
          #:name "a status the protocol does not name is refused and listed")
        (download-finish download #:status 'cancelled #:reason "the browser asked")
        (assert-equal #:expect 'cancelled #:got (download-status download)
          #:name "a cancellation is its own end")
        (assert-equal #:expect "the browser asked" #:got (download-reason download)
          #:name "with the sentence about who stopped it")
        (download-note download #:received 99)
        (assert-equal #:expect 0 #:got (download-received download)
          #:name "a late progress line cannot move a download that ended")))

    (test "a download without an id, a name or a path is refused by name"
      (assert-matches #:pattern (make-regexp "id is a non-empty string")
        #:got (refusal-message
               (lambda () (make-download #:id "" #:name "a" #:path "/tmp/a")))
        #:name "an empty id names nothing")
      (assert-matches #:pattern (make-regexp "name is a non-empty string")
        #:got (refusal-message
               (lambda () (make-download #:id "d1" #:name "" #:path "/tmp/a")))
        #:name "and an empty name says nothing")
      (assert-matches #:pattern (make-regexp "path is a non-empty string")
        #:got (refusal-message
               (lambda () (make-download #:id "d1" #:name "a" #:path "")))
        #:name "and a download with no path could never be opened"))

    (test "a file's name is its path's last component, and no path is resolved"
      (assert-equal #:expect "report.pdf"
        #:got (download-name-from-path "/home/joe/Downloads/report.pdf")
        #:name "the last component is the name")
      (assert-equal #:expect "report.pdf"
        #:got (download-name-from-path "report.pdf")
        #:name "a path with no separator is already a name"))

    (test "the registry is newest first and holds one row per id"
      (let ((registry (make-download-registry)))
        (download-registry-record! registry
                                   (make-download #:id "d1" #:name "a" #:path "/tmp/a"))
        (download-registry-record! registry
                                   (make-download #:id "d2" #:name "b" #:path "/tmp/b"))
        (assert-equal #:expect '("d2" "d1")
          #:got (map download-id (download-registry-downloads registry))
          #:name "the newest download is first")
        (assert-true (eq? (download-registry-ref registry "d2")
                          (car (download-registry-downloads registry)))
          #:name "and a download is looked up by the id the host minted")
        (assert-equal #:expect #f
          #:got (download-registry-ref registry "d9")
          #:name "an id nobody minted is #f, not a refusal")
        (download-registry-record! registry
                                   (make-download #:id "d1" #:name "a" #:path "/tmp/a"))
        (assert-equal #:expect 2
          #:got (length (download-registry-downloads registry))
          #:name "reporting the same id again replaces its row, never duplicates it")))

    (test "the registry's rows count the running downloads and say nothing is empty"
      (let ((registry (make-download-registry)))
        (assert-equal
          #:expect '("no download has run; a page that offers a file starts one")
          #:got (download-registry-rows registry)
          #:name "a session that downloaded nothing says so in a sentence")
        (download-registry-record! registry
                                   (make-download #:id "d1" #:name "a" #:path "/tmp/a"))
        (download-registry-record! registry
                                   (make-download #:id "d2" #:name "b" #:path "/tmp/b"))
        (download-finish (download-registry-ref registry "d2") #:status 'completed)
        (let ((rows (download-registry-report registry)))
          (assert-equal #:expect "2 downloads: 1 running"
            #:got (car rows)
            #:name "the header counts what is still going")
          (assert-equal #:expect 3
            #:got (length rows)
            #:name "and every download gets its own row"))))

    ;; ====== The session's half ======
    (test "the first progress report makes the row the host is describing"
      (let* ((pair (download-session))
             (session (car pair)))
        (progress session "d1" #:received 40 #:total 100)
        (let ((download (download-registry-ref (session-downloads session) "d1")))
          (assert-true (and download (download? download))
            #:name "a download this session had not seen is recorded")
          (when download
            (assert-equal #:expect "report.pdf" #:got (download-name download)
              #:name "with the safe name the host reported")
            (assert-equal #:expect "/home/joe/Downloads/report.pdf"
              #:got (download-path download)
              #:name "and the path it is writing")
            (assert-equal #:expect 40 #:got (download-received download)
              #:name "and its byte count")))
        (progress session "d1" #:received 80 #:total 100)
        (assert-equal #:expect 80
          #:got (download-received (download-registry-ref (session-downloads session) "d1"))
          #:name "a later report moves the same row")))

    (test "a progress report with no file to name is dropped rather than invented"
      (let* ((pair (download-session))
             (session (car pair)))
        (assert-equal #:expect #f
          #:got (note-download-progress!
                 session
                 '(("event" . "download.progress") ("download" . "d1")
                   ("received" . 10)))
          #:name "a row with no name and no path is not a row")
        (assert-equal #:expect '()
          #:got (download-registry-downloads (session-downloads session))
          #:name "and the registry stays empty")))

    (test "a finished report ends the row and leaves a message"
      (let* ((pair (download-session))
             (session (car pair)))
        (progress session "d1" #:received 100 #:total 100)
        (finished session "d1" "cancelled" #:reason "the browser asked")
        (let ((download (download-registry-ref (session-downloads session) "d1")))
          (assert-equal #:expect 'cancelled #:got (download-status download)
            #:name "the status is the host's word")
          (assert-equal #:expect "the browser asked" #:got (download-reason download)
            #:name "and the reason is the sentence the host sent"))
        (assert-true
          (and (any (lambda (message) (string-contains message "-- cancelled"))
                    (session-messages session))
            #t)
          #:name "the end is left in *Messages*, where a person reads it later")))

    (test "a finished report for a row this session never saw is named from its path"
      (let* ((pair (download-session))
             (session (car pair)))
        (finished session "d7" "completed")
        (let ((download (download-registry-ref (session-downloads session) "d7")))
          (assert-true (and download (download? download))
            #:name "the end alone is enough to record a download")
          (assert-equal #:expect "report.pdf"
            #:got (and download (download-name download))
            #:name "named by the last component of the path the event carried"))))

    (test "a status the protocol does not have is recorded as failed"
      (let* ((pair (download-session))
             (session (car pair)))
        (progress session "d1")
        (finished session "d1" "paused")
        (assert-equal #:expect 'failed
          #:got (download-status (download-registry-ref (session-downloads session) "d1"))
          #:name "a download the core cannot describe is over, not running forever")))

    (test "the two events the core applies reach the handlers by name"
      ;; The seam the download module cannot prove: `apply-event!' is where the core
      ;; turns a wire event into a handler call, and a misspelled constant there would
      ;; drop every download report without failing anything else.
      (let* ((pair (download-session))
             (session (car pair)))
        ((@@ (anansi core) apply-event!)
         session
         '(("event" . "download.progress")
           ("download" . "d1")
           ("name" . "report.pdf")
           ("path" . "/home/joe/Downloads/report.pdf")
           ("received" . 1)))
        (assert-true
          (and (download-registry-ref (session-downloads session) "d1") #t)
          #:name "download.progress reached the registry")
        ((@@ (anansi core) apply-event!)
         session
         '(("event" . "download.finished")
           ("download" . "d1")
           ("status" . "completed")
           ("path" . "/home/joe/Downloads/report.pdf")))
        (assert-equal #:expect 'completed
          #:got (download-status (download-registry-ref (session-downloads session) "d1"))
          #:name "and download.finished ended the row")))

    (test "the downloads command shows a *Downloads* buffer built from the registry"
      (let* ((pair (download-session))
             (session (car pair)))
        (session-dispatch session 'downloads '())
        (let ((buffer (buffer-with session "anansi:downloads")))
          (assert-true (and buffer (buffer? buffer))
            #:name "the *Downloads* buffer is showing")
          (when buffer
            (assert-equal #:expect "*Downloads*" #:got (buffer-title buffer)
              #:name "with its name on the mode line")
            (assert-equal #:expect 'transcript #:got (buffer-page buffer)
              #:name "and the core's row page as its document")))
        (progress session "d1")
        (session-dispatch session 'downloads '())
        (assert-true
          (and (any (lambda (row) (string-contains row "report.pdf"))
                    (download-registry-rows (session-downloads session)))
            #t)
          #:name "and the rows the page shows name the file")))

    (test "the download-cancel command names the running downloads and cancels the chosen one"
      (let* ((pair (download-session))
             (session (car pair)))
        (assert-matches #:pattern (make-regexp "there is no download to cancel")
          #:got (command-refusal (lambda () (session-dispatch session 'download-cancel '())))
          #:name "a session with no download says so by name")
        (progress session "d1")
        (finished session "d2" "completed")
        (session-dispatch session 'download-cancel '())
        (let ((prompt (session-prompt-buffer session)))
          (assert-true (prompt? prompt)
            #:name "the command opens a prompt over the running downloads")
          (assert-equal #:expect '("d1")
            #:got (map prompt-row-id (prompt-rows prompt))
            #:name "with one row per running download, and no ended one")
          (session-submit-prompt! session)
          (assert-equal #:expect "d1"
            #:got (assoc-ref (request-with pair "download.cancel") "download")
            #:name "choosing the row asks the host to cancel that download"))))

    (test "the two file commands act only on completed downloads"
      (let* ((pair (download-session))
             (session (car pair)))
        (assert-matches #:pattern (make-regexp "there is no finished download to open")
          #:got (command-refusal (lambda () (session-dispatch session 'download-open '())))
          #:name "a session with no finished download says so by name")
        (assert-matches #:pattern (make-regexp "there is no finished download to show")
          #:got (command-refusal (lambda () (session-dispatch session 'download-reveal '())))
          #:name "and the reveal command says it in its own words")
        (progress session "d1")
        (assert-matches #:pattern (make-regexp "there is no finished download to open")
          #:got (command-refusal (lambda () (session-dispatch session 'download-open '())))
          #:name "a running download is not openable")
        (finished session "d1" "completed")
        (session-dispatch session 'download-open '())
        (assert-equal #:expect '("d1")
          #:got (map prompt-row-id (prompt-rows (session-prompt-buffer session)))
          #:name "a completed download is offered")
        (session-submit-prompt! session)
        (assert-equal #:expect "d1"
          #:got (assoc-ref (request-with pair "download.open") "download")
          #:name "and choosing it asks the host to open the file")
        (session-dispatch session 'download-reveal '())
        (session-submit-prompt! session)
        (assert-equal #:expect "d1"
          #:got (assoc-ref (request-with pair "download.reveal") "download")
          #:name "and reveal asks the host to show its directory")))

    (test "a finished executable download is not safe to open, and its row says why"
      (let ((pdf (make-download #:id "d1" #:name "report.pdf"
                                #:path "/home/joe/Downloads/report.pdf"))
            (exe (make-download #:id "d2" #:name "Setup.EXE"
                                #:path "/home/joe/Downloads/Setup.EXE"))
            (running (make-download #:id "d3" #:name "report.pdf"
                                    #:path "/home/joe/Downloads/r.pdf"))
            (archive (make-download #:id "d4" #:name "notes.tar.gz"
                                    #:path "/home/joe/Downloads/notes.tar.gz")))
        (download-finish pdf #:status 'completed)
        (download-finish exe #:status 'completed)
        (download-finish archive #:status 'completed)
        (assert-true (download-safe-to-open? pdf)
          #:name "a completed PDF is openable")
        (assert-equal #:expect #f #:got (download-safe-to-open? exe)
          #:name "an executable's extension is compared without case")
        (assert-equal #:expect #f #:got (download-safe-to-open? running)
          #:name "a running download is not finished, so it is not openable")
        (assert-true (download-safe-to-open? archive)
          #:name "the last extension decides, so a .tar.gz is not executable")
        (assert-true (and (member "exe" (download-unsafe-extensions)) #t)
          #:name "the rule's own list names the extension")
        (assert-true (and (string-contains (download-summary exe) "executable file") #t)
          #:name "the row a person reads says why it will not open")
        (assert-equal #:expect #f
          #:got (string-contains (download-summary pdf) "executable")
          #:name "and an ordinary file's row says nothing about executables")))

    (test "downloads persist across a restart and a restored row opens by its path"
      (let ((path (format #f "~a/anansi-downloads-~a-~a.scm"
                          (or (getenv "TMPDIR") "/tmp") (getpid)
                          (+ (* (car (gettimeofday)) 1000000)
                             (cdr (gettimeofday))))))
        (dynamic-wind
          (lambda () #t)
          (lambda ()
            (let* ((requests '())
                   (session (make-session
                             #:request (lambda (method parameters)
                                         (set! requests
                                               (append requests
                                                       (list (cons method parameters))))
                                         (if (equal? "view.create" method)
                                           (list (cons "view" "v1"))
                                           '()))
                             #:close (lambda () #t)
                             #:send (lambda (message) #t)
                             #:download-file path)))
              (progress session "d1" #:name "report.pdf"
                        #:path "/home/joe/Downloads/report.pdf"
                        #:url "https://example.org/report.pdf"
                        #:received 10 #:total 20)
              (assert-true (file-exists? path)
                #:name "the first progress report writes the downloads file")
              (finished session "d1" "completed")
              (let* ((loaded (load-downloads-file path))
                     (rows (download-registry-downloads loaded)))
                (assert-equal #:expect '("d1")
                  #:got (map download-id rows)
                  #:name "the row survives a fresh load")
                (assert-equal #:expect "https://example.org/report.pdf"
                  #:got (download-url (car rows))
                  #:name "with its origin")
                (assert-equal #:expect 'completed
                  #:got (download-status (car rows))
                  #:name "its final status")
                (assert-true (and (download-started (car rows))
                               (download-finished (car rows))
                               #t)
                  #:name "and the moments it started and ended")
                (let* ((restored-requests '())
                       (restored (make-session
                                  #:request (lambda (method parameters)
                                              (set! restored-requests
                                                    (append restored-requests
                                                            (list (cons method parameters))))
                                              (if (equal? "view.create" method)
                                                (list (cons "view" "v1"))
                                                '()))
                                  #:close (lambda () #t)
                                  #:send (lambda (message) #t)
                                  #:downloads loaded
                                  #:download-file path)))
                  (session-dispatch restored 'download-open '())
                  (session-submit-prompt! restored)
                  (let ((request
                         (car (filter (lambda (request)
                                        (equal? "download.open" (car request)))
                                      restored-requests))))
                    (assert-equal #:expect "d1"
                      #:got (and request
                              (assoc-ref (cdr request) "download"))
                      #:name "opening a restored row sends its id")
                    (assert-equal #:expect "/home/joe/Downloads/report.pdf"
                      #:got (and request
                              (assoc-ref (cdr request) "path"))
                      #:name "and the path the host can fall back to"))))))
          (lambda () (when (file-exists? path) (delete-file path))))))

    (test "download-open never offers an executable file to the opener"
      (let* ((pair (download-session))
             (session (car pair)))
        (progress session "d1"
                  #:name "install.sh"
                  #:path "/home/joe/Downloads/install.sh"
                  #:url "https://example.org/install.sh")
        (finished session "d1" "completed")
        (assert-matches #:pattern (make-regexp "install.sh is an executable file")
          #:got (command-refusal (lambda () (session-dispatch session 'download-open '())))
          #:name "the only finished download is named as one anansi will not open")
        (assert-equal #:expect #f
          #:got (request-with pair "download.open")
          #:name "and no opener request was sent")
        (progress session "d2"
                  #:name "report.pdf"
                  #:path "/home/joe/Downloads/report.pdf"
                  #:url "https://example.org/report.pdf")
        (finished session "d2" "completed")
        (session-dispatch session 'download-open '())
        (assert-equal #:expect '("d2")
          #:got (map prompt-row-id (prompt-rows (session-prompt-buffer session)))
          #:name "a safe download beside the executable is the one offered")
        (session-submit-prompt! session)
        (assert-equal #:expect "d2"
          #:got (assoc-ref (request-with pair "download.open") "download")
          #:name "and choosing it asks the host to open the safe file")))))

(define (spec)
  (veritas-run download-suite))
