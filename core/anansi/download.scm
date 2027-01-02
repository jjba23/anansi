;; anansi -- the downloads the core is watching
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; A download's state in the core: what the host reported, in a shape the *Downloads*
;; buffer and the echo area can draw (README.md, the persistence and the concurrency; task
;; M4-09).
;;
;; The *work* is not here.  A download is a file the engine writes, under a name and a
;; directory the host chose; the core never resolves a path, opens a file or spawns a
;; program (invariant 12).  What the core owns is the row: the id the host minted, the
;; name and path it reported, the byte counts, and how the download ended.  The three
;; commands that act on a download -- `download-cancel`, `download-open`,
;; `download-reveal` -- ask the host through the protocol's own methods.
;;
;; *Why progress is coalesced and the end is not.*  The protocol says so, and the reason
;; is a job's: only the newest byte count of one download is worth drawing, so an
;; undelivered progress may be dropped.  A finished report may not: a dropped end leaves
;; a row running forever, so the registry keeps the end and an ended download stays in
;; the list until it is cleared.
;;
;; *A download is not a view's.*  It can outlive the page that started it and finish
;; while the tab that asked for it is closed, which is why the events carry no view and
;; this module has no buffer.
;;
;; Nothing here reads a file, names an OS or runs on the frame path.

(define-module (anansi download)
  #:declarative? #t
  #:use-module (srfi srfi-9)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (download-statuses
            download-unsafe-extensions
            download-safe-to-open?
            make-download
            download?
            download-id
            download-url
            download-name
            download-path
            download-status
            download-received
            download-total
            download-reason
            download-started
            download-finished
            download-running?
            download-fraction
            download-note
            download-finish
            download-summary
            download-row
            download-name-from-path
            make-download-registry
            download-registry?
            download-registry-record!
            download-registry-ref
            download-registry-downloads
            download-registry-running?
            download-registry-report
            download-registry-rows))

;; The statuses a download may have: `running`, then the three ends the protocol's
;; schema lists.
(define (download-statuses)
  "Return a download's statuses: @code{running} and the three ends the protocol names.

@code{completed} is a whole file on disk, @code{cancelled} is one somebody asked the host
to stop, and @code{failed} is the engine giving up with its own sentence as the reason.
The three are separate because a person's next action differs for each: only
@code{completed} can be opened or shown, and only @code{failed} is a fault."
  '(running completed cancelled failed))

(define (refuse procedure message . arguments)
  (apply scm-error 'download-error procedure message arguments (list #f)))

;; The executable and installer extensions anansi never opens a download with.  It is a
;; closed list on purpose: a pattern or a MIME guess would make the rule depend on what a
;; server claimed, and a page's `Content-Type` is the page's to choose.  The list holds
;; the formats a desktop would start as a program, not every file a person might dislike;
;; a browser that refused a PDF would be a browser that could not open its own downloads.
(define %unsafe-extensions
  '("apk" "appimage" "bat" "cmd" "com" "deb" "dmg" "exe" "jar" "msi" "pkg" "ps1"
    "rpm" "scr" "sh" "vbs"))

(define (download-unsafe-extensions)
  "Return the file extensions anansi never opens from a download.

They are executable and installer formats, compared case-insensitively against the last
extension of the safe name the host reported.  The list is what a mode may show and what
a release note can cite; it is not a configuration row, because a browser whose safety
rule a page could turn off would not have one."
  %unsafe-extensions)

;; Whether NAME ends in one of `download-unsafe-extensions'.  A trailing dot or space
;; is removed first, because a file system that ignores them would run `setup.exe.`
;; exactly as it runs `setup.exe`.  A leading dot is a hidden file's name
;; (`~/.bashrc`), not an extension, so a stem of nothing is not a match.
(define (download-unsafe-name? name)
  (let* ((trimmed (string-trim-right name
                                     (lambda (character)
                                       (or (char=? character #\.)
                                         (char=? character #\space)))))
         (dot (string-rindex trimmed #\.)))
    (and dot
      (> dot 0)
      (member (string-downcase (substring trimmed (+ dot 1))) %unsafe-extensions)
      #t)))

;; ====== One download ======

(define-record-type <download>
  (%make-download id url name path status received total reason started finished)
  %download?
  (id %download-id)
  ;; Where the file came from, or #f when the engine had no address worth showing.
  (url %download-url %set-download-url!)
  ;; The file's name after the host made the page's suggestion safe.
  (name %download-name %set-download-name!)
  ;; Where the host is writing it.  The core shows this string and never resolves it.
  (path %download-path %set-download-path!)
  ;; `running` or one of the three ends.
  (status %download-status %set-download-status!)
  ;; How many bytes are written.
  (received %download-received %set-download-received!)
  ;; How many bytes the whole file is, or #f while the engine does not know.
  (total %download-total %set-download-total!)
  ;; Why it ended, when the engine or the host said.
  (reason %download-reason %set-download-reason!)
  ;; When the core first saw the download and when it ended, in whole seconds
  ;; since the epoch, or #f when that moment was not recorded.
  (started %download-started %set-download-started!)
  (finished %download-finished %set-download-finished!))

(define (download? value)
  "Return @code{#t} when @var{value} is a download."
  (%download? value))

(define (download-id download)
  "Return @var{download}'s id, the host's name for the transfer."
  (%download-id download))

(define (download-url download)
  "Return the address @var{download} came from, or @code{#f} when none was shown."
  (%download-url download))

(define (download-name download)
  "Return the safe file name @var{download} writes."
  (%download-name download))

(define (download-path download)
  "Return the path @var{download} is being written to."
  (%download-path download))

(define (download-status download)
  "Return @var{download}'s status: @code{running} or one of the three ends."
  (%download-status download))

(define (download-received download)
  "Return how many bytes of @var{download} have been written."
  (%download-received download))

(define (download-total download)
  "Return @var{download}'s total byte count, or @code{#f} while it is unknown."
  (%download-total download))

(define (download-reason download)
  "Return why @var{download} ended, or @code{#f} when nobody said."
  (%download-reason download))

(define (download-started download)
  "Return when @var{download} was first seen, in whole seconds, or @code{#f}."
  (%download-started download))

(define (download-finished download)
  "Return when @var{download} ended, in whole seconds, or @code{#f}."
  (%download-finished download))

(define (non-empty-string? value)
  (and (string? value) (not (string-null? value))))

(define* (make-download #:key id name path (url #f) (status 'running)
                        (received 0) (total #f) (reason #f)
                        (started #f) (finished #f))
  "Return a download called @var{id} writing @var{name} at @var{path}.

@var{id} is the host's, @var{name} is the safe name the host reported, and @var{path} is
where the host is writing the file; all three are non-empty strings, because a download
without them is a row nothing could open or show.  @var{url} is optional: a page can
offer a file from a @code{blob:} address or from no address this browser wants to show.
RECEIVED, TOTAL, REASON, STARTED and FINISHED are the rest of a row a persisted file
restores; a new download uses their defaults."
  (unless (non-empty-string? id)
    (refuse 'make-download "a download's id is a non-empty string, not ~s" id))
  (unless (non-empty-string? name)
    (refuse 'make-download "a download's name is a non-empty string, not ~s" name))
  (unless (non-empty-string? path)
    (refuse 'make-download "a download's path is a non-empty string, not ~s" path))
  (unless (or (not url) (string? url))
    (refuse 'make-download "a download's url is a string or #f, not ~s" url))
  (unless (memq status (download-statuses))
    (refuse 'make-download
            "a download's status is one of ~s, not ~s"
            (download-statuses)
            status))
  (unless (and (integer? received) (>= received 0))
    (refuse 'make-download "a download's received count is a whole number, not ~s"
            received))
  (unless (or (not total) (and (integer? total) (>= total 0)))
    (refuse 'make-download "a download's total is a whole number or #f, not ~s" total))
  (unless (or (not reason) (string? reason))
    (refuse 'make-download "a download's reason is a string or #f, not ~s" reason))
  (unless (or (not started) (and (integer? started) (>= started 0)))
    (refuse 'make-download "a download's start time is whole seconds or #f, not ~s"
            started))
  (unless (or (not finished) (and (integer? finished) (>= finished 0)))
    (refuse 'make-download "a download's finish time is whole seconds or #f, not ~s"
            finished))
  (%make-download id url name path status received total reason started finished))

(define (download-running? download)
  "Return @code{#t} when @var{download} has not ended."
  (eq? (download-status download) 'running))

;; The share of the file written, from 0 to 1, or #f while the total is unknown.  It is
;; derived rather than stored so that the two byte counts cannot disagree, and a total of
;; zero is no share at all rather than a division.
(define (download-fraction download)
  "Return the share of @var{download} written, from 0 to 1, or @code{#f} if unknown.

The total is what an HTTP response's length header gives, so a download with no length
has no share: a progress bar draws the byte count instead, which is what the host
reported and not a number this module invented."
  (unless (download? download)
    (refuse 'download-fraction "a share is asked of a download, not ~s" download))
  (let ((total (download-total download)))
    (and total
      (> total 0)
      (min 1 (max 0 (/ (download-received download) total))))))

;; Whether DOWNLOAD is finished and not an executable or installer file.
(define (download-safe-to-open? download)
  "Return @code{#t} when @var{download} is finished and not an executable file.

A running download is not openable yet, and a cancelled or failed one is a partial file
whose name promises more than it holds, so only a completed one is a candidate.  The name
is the safe name the host reported, and the rule is the extension list: an executable or
installer is never handed to the desktop's opener, because opening it would run a file a
page chose.  \"Reveal\" still shows it in the file manager, where the person decides."
  (unless (download? download)
    (refuse 'download-safe-to-open? "a download is asked, not ~s" download))
  (and (eq? (download-status download) 'completed)
    (not (download-unsafe-name? (download-name download)))))

;; Record one progress report: the byte counts the newest one carried, and the name, path
;; and URL when it carried them.  A report is coalesced by the time it reaches the core,
;; so this is the newest state and never a history.
(define* (download-note download #:key received total (name #f) (path #f) (url #f)
                        (started #f))
  "Record @var{download}'s newest progress and return it.

A download that has ended is left alone: a late progress line from a file the host
already reported the end of describes work nobody is waiting for, and letting it move
the bar would make a finished download look alive again."
  (unless (download? download)
    (refuse 'download-note "progress is noted on a download, not ~s" download))
  (when (download-running? download)
    (when (and (integer? received) (>= received 0))
      (%set-download-received! download received))
    (when (and (integer? total) (>= total 0))
      (%set-download-total! download total))
    (when (non-empty-string? name) (%set-download-name! download name))
    (when (non-empty-string? path) (%set-download-path! download path))
    (when (string? url) (%set-download-url! download url))
    (when (and started (not (download-started download)))
      (%set-download-started! download started)))
  download)

(define* (download-finish download #:key status (reason #f) (finished #f))
  "End @var{download} with @var{status}, and return it.

@var{status} is one of the three ends `download-statuses' names; @code{running} is
refused, because a download does not end by running.  A status the core does not know is
refused too: the protocol closes the set, and a row whose state came from a newer host
would be a row the *Downloads* buffer could not describe.  FINISHED, when given, is the
moment it ended, in whole seconds since the epoch."
  (unless (download? download)
    (refuse 'download-finish "a download is finished, not ~s" download))
  (unless (and (memq status (download-statuses)) (not (eq? status 'running)))
    (refuse 'download-finish
            "a download ends as one of ~s, not ~s"
            (delete 'running (download-statuses))
            status))
  (unless (or (not finished) (and (integer? finished) (>= finished 0)))
    (refuse 'download-finish
            "a download's finish time is whole seconds or #f, not ~s"
            finished))
  (%set-download-status! download status)
  (%set-download-reason! download reason)
  (when finished (%set-download-finished! download finished))
  download)

;; The name a path ends in, for a report that arrived without one.  A finished report
;; carries the path and not the name, and a row that began at that report needs something
;; to call the file; the split is on the string and never touches the filesystem.
(define (download-name-from-path path)
  "Return the last component of @var{path}, for a report that named no file.

The core never resolves a path, and this does not: it is a string operation, and the
answer is only what a row is called."
  (unless (string? path)
    (refuse 'download-name-from-path "a path is a string, not ~s" path))
  (let ((slash (string-rindex path #\/)))
    (if slash (substring path (+ slash 1)) path)))

;; One line of a download's state, for the *Downloads* buffer and the echo area: what it
;; is, how far it got, and where it went.
(define (download-summary download)
  "Return @var{download} as one line a person reads.

A running download says its share when the total is known and its byte count when it is
not; an ended one says how it ended, how big it is, where it is, and why when there is a
reason.  It is one line because the *Downloads* buffer is a list and the echo area is a
row, and a download that needed two lines would be a download the two places draw
differently."
  (unless (download? download)
    (refuse 'download-summary "a summary is asked of a download, not ~s" download))
  (let* ((id (download-id download))
         (name (download-name download))
         (received (download-received download))
         (total (download-total download))
         (reason (download-reason download))
         (share (download-fraction download))
         (size (if total
                 (format #f "~a of ~a bytes" received total)
                 (format #f "~a bytes" received))))
    (if (download-running? download)
      (string-append
       (format #f "~a ~a -- running, " id name)
       (if share (format #f "~a%" (inexact->exact (round (* 100 share)))) size)
       (if share (format #f " (~a)" size) ""))
      (string-append
       (format #f "~a ~a -- ~a, ~a" id name (download-status download) size)
       (format #f " (~a)" (download-path download))
       (if (and (eq? (download-status download) 'completed)
             (download-unsafe-name? name))
         "; an executable file, which anansi does not open"
         "")
       (if reason (string-append ": " reason) "")))))

;; The row a chrome that lists downloads would draw, for a window that lists them.
(define (download-row download)
  "Return @var{download} as a @code{(id summary running?)} triple.

It is the smallest shape a row can be: what to name it by, what to draw, and whether it
is still going, so a window can sort the running ones first without parsing the
sentence."
  (unless (download? download)
    (refuse 'download-row "a row is asked of a download, not ~s" download))
  (list (download-id download) (download-summary download) (download-running? download)))

;; ====== The registry ======

;; The downloads a session knows, newest first, as an alist of id to download.  A session
;; has tens of downloads at most, and the list is read when a command runs or an event
;; arrives -- never per frame -- so an alist with `assoc' is the right shape.
(define-record-type <download-registry>
  (%make-download-registry entries)
  %download-registry?
  (entries %download-registry-entries %set-download-registry-entries!))

(define (download-registry? value)
  "Return @code{#t} when @var{value} is a download registry."
  (%download-registry? value))

(define* (make-download-registry #:key (downloads '()))
  "Return a download registry, empty or holding DOWNLOADS newest first."
  (unless (list? downloads)
    (refuse 'make-download-registry
            "a download registry's rows are a list, not ~s" downloads))
  (let loop ((rest downloads) (seen '()) (entries '()))
    (cond
      [(null? rest) (%make-download-registry (reverse entries))]
      [else
        (let ((download (car rest)))
          (unless (download? download)
            (refuse 'make-download-registry
                    "a registry holds downloads, not ~s" download))
          (if (member (download-id download) seen)
            (loop (cdr rest) seen entries)
            (loop (cdr rest)
                  (cons (download-id download) seen)
                  (cons (cons (download-id download) download) entries))))])))

(define (check-registry procedure registry)
  (unless (download-registry? registry)
    (refuse procedure "a download registry is needed here, not ~s" registry))
  registry)

(define (download-registry-record! registry download)
  "Put @var{download} in @var{registry}, newest first, and return it.

A download the registry already holds is *replaced*: the host mints one id per download,
and the same id arriving again is a report about the same download, not a second one."
  (check-registry 'download-registry-record! registry)
  (unless (download? download)
    (refuse 'download-registry-record! "a registry holds downloads, not ~s" download))
  (%set-download-registry-entries!
   registry
   (cons (cons (download-id download) download)
         (assoc-remove (%download-registry-entries registry) (download-id download))))
  download)

(define (assoc-remove entries id)
  (filter (lambda (entry) (not (equal? (car entry) id))) entries))

(define (download-registry-ref registry id)
  "Return the download @var{registry} holds under @var{id}, or @code{#f}."
  (check-registry 'download-registry-ref registry)
  (let ((entry (and (string? id) (assoc id (%download-registry-entries registry)))))
    (and entry (cdr entry))))

(define (download-registry-downloads registry)
  "Return every download in @var{registry}, newest first."
  (check-registry 'download-registry-downloads registry)
  (map cdr (%download-registry-entries registry)))

(define (download-registry-running? registry)
  "Return @code{#t} when any download in @var{registry} is still running."
  (check-registry 'download-registry-running? registry)
  (any download-running? (download-registry-downloads registry)))

(define (download-registry-report registry)
  "Return @var{registry} as lines: a header, then one line per download, newest first."
  (check-registry 'download-registry-report registry)
  (let ((downloads (download-registry-downloads registry)))
    (if (null? downloads)
      (list "no download has run; a page that offers a file starts one")
      (cons (format #f "~a download~a: ~a running"
                    (length downloads)
                    (if (= 1 (length downloads)) "" "s")
                    (length (filter download-running? downloads)))
            (map download-summary downloads)))))

(define (download-registry-rows registry)
  "Return @var{registry} as the rows the *Downloads* buffer shows.

It is `download-registry-report''s text, one row per line, which is what a page of rows
is: the header says how many are running, and each download's own line says what became
of it.  A session that has downloaded nothing gets one sentence rather than an empty
page, because an empty page looks like a page that failed to load."
  (download-registry-report registry))
