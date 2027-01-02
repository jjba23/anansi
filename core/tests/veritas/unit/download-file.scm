;; anansi -- the downloads file, spec for `(anansi download-file)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The downloads file is the core's persisted half of M4-09: an envelope with a
;; version and a digest over a list of download rows, written atomically and read
;; tolerantly at start-up.  These properties cover the round trip, the refusals a
;; torn or foreign file gets, the running-row interruption and the cap.

(define-module (veritas unit download-file)
  #:use-module (veritas veritas)
  #:use-module (anansi download)
  #:use-module (anansi download-file)
  #:use-module (ice-9 format)
  #:use-module (ice-9 regex)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (fibers scheduler)
  #:export (spec))

(define (temporary-path label)
  (let ((now (gettimeofday)))
    (format #f "~a/anansi-~a-~a-~a.scm"
            (or (getenv "TMPDIR") "/tmp")
            label (getpid)
            (+ (* (car now) 1000000) (cdr now)))))

(define (call-with-temp-file label thunk)
  (let ((path (temporary-path label)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk path))
     (lambda () (when (file-exists? path) (delete-file path))))))

(define (refusal-message thunk)
  (catch 'download-file-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

(define* (row id #:key (status 'completed)
              (name "report.pdf")
              (path "/home/joe/Downloads/report.pdf")
              (url "https://example.org/report.pdf")
              (received 10) (total 20) (reason #f)
              (started 100) (finished 110))
  (make-download #:id id #:name name #:path path #:url url #:status status
                 #:received received #:total total #:reason reason
                 #:started started #:finished finished))

(define (registry-with downloads)
  (make-download-registry #:downloads downloads))

(define download-file-suite
  (suite "a download row survives the session that watched it"
    (test "a downloads file round-trips every field of every row"
      (call-with-temp-file
       "downloads-roundtrip"
       (lambda (path)
         (let* ((d2 (row "d2"))
                (d1 (row "d1" #:status 'cancelled
                         #:name "archive.tar.gz"
                         #:path "/home/joe/Downloads/archive.tar.gz"
                         #:url #f #:received 5 #:total #f
                         #:reason "the user asked"))
                (downloads (registry-with (list d2 d1))))
           (write-downloads-file! path downloads)
           (let* ((text (call-with-input-file path get-string-all))
                  (loaded (read-downloads-file path))
                  (rows (download-registry-downloads loaded))
                  (newest (car rows))
                  (oldest (cadr rows)))
             (assert-true (and (string-prefix? ";; anansi downloads" text) #t)
               #:name "the file carries its header")
             (assert-equal #:expect '("d2" "d1")
               #:got (map download-id rows)
               #:name "the rows come back newest first")
             (assert-equal #:expect '(completed cancelled)
               #:got (map download-status rows)
               #:name "with their statuses")
             (assert-equal #:expect "https://example.org/report.pdf"
               #:got (download-url newest)
               #:name "and the URL the host reported")
             (assert-equal #:expect 10 #:got (download-received newest)
               #:name "the byte counts are kept")
             (assert-equal #:expect 20 #:got (download-total newest)
               #:name "including the total")
             (assert-equal #:expect 100 #:got (download-started newest)
               #:name "the start time is kept")
             (assert-equal #:expect 110 #:got (download-finished newest)
               #:name "and the finish time")
             (assert-equal #:expect "the user asked"
               #:got (download-reason oldest)
               #:name "and a reason is kept when there was one"))))))

    (test "a damaged downloads file is refused by name"
      (call-with-temp-file
       "downloads-damaged"
       (lambda (path)
         (write-downloads-file! path (registry-with (list (row "d1"))))
         (let* ((text (call-with-input-file path get-string-all))
                (at (string-contains text "report.pdf")))
           (call-with-output-file path
                                  (lambda (port)
                                    (display (if at
                                               (string-append (substring text 0 at)
                                                              "reported"
                                                              (substring text (+ at 10)))
                                               text)
                                             port))))
         (assert-matches #:pattern (make-regexp "digest does not match")
           #:got (refusal-message (lambda () (read-downloads-file path)))
           #:name "a changed byte makes the digest disagree")
         (call-with-output-file path (lambda (port) (display "" port)))
         (assert-matches #:pattern (make-regexp "is empty")
           #:got (refusal-message (lambda () (read-downloads-file path)))
           #:name "an empty file is refused")
         (call-with-output-file path
                                (lambda (port)
                                  (write (list 'anansi-downloads-file
                                               (list 'version 2)
                                               (list 'digest
                                                     (string-append
                                                      "sha256:"
                                                      (make-string 64 #\0)))
                                               (list 'downloads '()))
                                         port)))
         (assert-matches #:pattern (make-regexp "reads downloads file version 1")
           #:got (refusal-message (lambda () (read-downloads-file path)))
           #:name "another envelope version is refused by number"))))

    (test "load-downloads-file fails open and marks a running row interrupted"
      (call-with-temp-file
       "downloads-load"
       (lambda (path)
         (assert-equal #:expect '()
           #:got (download-registry-downloads (load-downloads-file path))
           #:name "a missing file is an empty registry")
         (write-downloads-file!
          path
          (registry-with (list (row "d1" #:status 'running #:finished #f)
                               (row "d2"))))
         (let* ((loaded (load-downloads-file path))
                (rows (download-registry-downloads loaded)))
           (assert-equal #:expect '("d1" "d2")
             #:got (map download-id rows)
             #:name "both rows survive the load")
           (assert-equal #:expect 'failed
             #:got (download-status (car rows))
             #:name "the running row comes back failed")
           (assert-matches #:pattern (make-regexp "browser ended")
             #:got (download-reason (car rows))
             #:name "with the sentence saying why it was interrupted")
           (assert-equal #:expect 'completed
             #:got (download-status (cadr rows))
             #:name "and a completed row is unchanged")
           (assert-equal #:expect #f
             #:got (download-registry-running? loaded)
             #:name "nothing restored looks alive"))
         (call-with-output-file path
                                (lambda (port)
                                  (display "(anansi-downloads-file (version 1)" port)))
         (let ((messages '()))
           (let ((loaded (load-downloads-file
                          path
                          #:on-torn
                          (lambda (message)
                            (set! messages (cons message messages))))))
             (assert-equal #:expect '()
               #:got (download-registry-downloads loaded)
               #:name "a torn file loads as an empty registry")
             (assert-equal #:expect 1 #:got (length messages)
               #:name "and hands the sentence to the reporter")
             (assert-matches #:pattern (make-regexp "readable")
               #:got (car messages)
               #:name "which says what was wrong"))))))

    (test "the downloads file keeps the newest rows up to its limit"
      (call-with-temp-file
       "downloads-cap"
       (lambda (path)
         (let* ((downloads (registry-with
                            (list (row "d5") (row "d4") (row "d3")
                                  (row "d2") (row "d1"))))
                (text (downloads-file-text downloads #:limit 2)))
           (assert-true (and (string-contains text "\"d5\"") #t)
             #:name "the newest row is kept")
           (assert-true (and (string-contains text "\"d4\"") #t)
             #:name "as is the next newest")
           (assert-equal #:expect #f
             #:got (and (string-contains text "\"d3\"") #t)
             #:name "and an older row past the limit is pruned")
           (write-downloads-file! path downloads #:limit 2)
           (let* ((loaded (read-downloads-file path))
                  (ids (map download-id (download-registry-downloads loaded))))
             (assert-equal #:expect '("d5" "d4")
               #:got ids
               #:name "the file keeps exactly the newest two rows"))))))))

(define (spec)
  (veritas-run download-file-suite))
