;; anansi -- the adblock mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; Ad blocking from standard filter lists (issue #54, ADR-103).
;;
;; The mode reads the files the `adblock-lists' row names, compiles them with
;; `(anansi adblock)' into block and allow rules with path, domain, party and
;; resource-type matchers and scoped CSS sheets, and hands those to the policy
;; bundle the same way `blocklist' and `user-css' do.  The engine-neutral
;; contract stays the only boundary: no extension API, no Scheme on the request
;; path, and no core change for a new list.
;;
;; *Reading, once.*  A filter list is a file and a big one is not cheap to parse,
;; while the bundle is compiled again on every focus move that changes the
;; rules.  The compilation is cached in a buffer variable under the file stamps
;; and the `adblock-allow' row it was compiled from; a changed file (its
;; modification time or size) or a changed row recompiles on the next compile,
;; and an unchanged one costs a stat per list.  A file that cannot be read is
;; not fatal: it compiles to no rules and the prompt says so.
;;
;; *What it declares.*  `network', because blocking is a statement about what
;; the mode may do with the network, and `filesystem', because it reads the
;; list files.  Both are prompted for on an interactive first enable, as every
;; capability is.
;;
;; Nothing here names an OS, a path or an environment variable, and nothing here
;; runs on the input or frame path (invariant 12).

(define-module (anansi modes adblock)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (ice-9 textual-ports)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-19)
  #:use-module (anansi api)
  #:export (adblock-compiled
            adblock-mode-intercept-rules
            adblock-mode-content-rules
            adblock-rows
            open-adblock-prompt
            adblock-toggle
            adblock-update
            define-adblock-mode!))

;; The buffer variable the last compilation and its key live in.
(define %compilation-variable 'adblock-compilation)

;; A list file's stamp: what changes when the file changes.  The pair of
;; modification time and size is the same view `reload-config' takes of a config
;; file, and `#f' answers for a path that names no readable file.
(define (file-stamp path)
  (false-if-exception
   (let ((info (stat path)))
     (cons (stat:mtime info) (stat:size info)))))

(define (read-file-text path)
  (and (string? path)
    (catch #t
           (lambda () (call-with-input-file path get-string-all))
           (lambda arguments #f))))

;; Read each path's text.  Answer two values: the readable texts (in config
;; order) and the paths that could not be read.
(define (read-list-files paths)
  (let loop ((rest paths) (texts '()) (unreadable '()))
    (if (null? rest)
      (values (reverse texts) (reverse unreadable))
      (let* ((path (car rest))
             (text (read-file-text path)))
        (if text
          (loop (cdr rest) (cons text texts) unreadable)
          (loop (cdr rest) texts (cons path unreadable)))))))

;; What a compile depends on besides the code: each list path with its stamp,
;; and the allow row.  Equal keys mean the cached rules are still the answer.
(define (compilation-key session)
  (let ((config (session-config session)))
    (list (map (lambda (path)
                 (cons path (and (string? path) (file-stamp path))))
               (config-value config 'adblock-lists))
          (config-value config 'adblock-allow))))

;; The current compilation and the unreadable paths, as `(compilation unreadable)'.
;; The buffer variable is the mode's own per-buffer state (the object model), so
;; two buffers keep their own last compile and nothing global is shared.
(define (adblock-compiled session buffer)
  "Return the adblock mode's compiled rules and unreadable list paths for BUFFER.

The answer is @code{(COMPILATION UNREADABLE)}: the @code{(anansi adblock)} value
and the list of configured paths whose text could not be read.  The pair is
cached in a buffer variable under the list files' stamps and the
@code{adblock-allow} row, so a focus move that does not change either does not
read or parse a list again."
  (let* ((key (compilation-key session))
         (cached (buffer-variable buffer %compilation-variable)))
    (if (and (pair? cached) (equal? (car cached) key))
      (cdr cached)
      (let* ((config (session-config session))
             (paths (config-value config 'adblock-lists))
             (allow (config-value config 'adblock-allow)))
        (call-with-values
          (lambda () (read-list-files paths))
          (lambda (texts unreadable)
            (let ((value
                   (list (adblock-compile texts #:allow allow) unreadable)))
              (set-buffer-variable! buffer %compilation-variable
                                    (cons key value))
              value)))))))

(define (adblock-mode-intercept-rules session buffer mode)
  "Return the adblock mode's intercept rules: its blocks, then its allow rules."
  (adblock-intercept-rules (car (adblock-compiled session buffer))))

(define (adblock-mode-content-rules session buffer mode)
  "Return the adblock mode's content rules: one CSS sheet per effective site scope."
  (adblock-content-rules (car (adblock-compiled session buffer))))

(define (skip-detail reason)
  (case reason
    [(option) "network rules with unsupported options"]
    [(path) "network rules with unsupported URL paths"]
    [(pattern) "other network patterns"]
    [(cosmetic-extended) "extended element-hiding rules"]
    [(scriptlet) "scriptlet rules"]
    [(invalid) "malformed entries"]
    [else "rules"]))

(define (counted count singular plural)
  (format #f "~a ~a~a" count singular (if (= count 1) "" plural)))

;; The refresh time a person reads: the job's finish moment as UTC, or its start
;; while it runs.  A job record carries seconds since the epoch, so the mode owns
;; the presentation and the core keeps only the number.
(define (refresh-moment-text job)
  (let ((finished (job-finished job))
        (started (job-started job)))
    (cond
      [(number? finished)
       (date->string (time-utc->date (make-time time-utc 0 finished) 0)
                     "~Y-~m-~d ~H:~M:~S UTC")]
      [(number? started)
       (format #f "started ~a"
               (date->string (time-utc->date (make-time time-utc 0 started) 0)
                             "~Y-~m-~d ~H:~M:~S UTC"))]
      [else "at an unknown time"])))

;; The row `adblock-prompt' shows for the last `fetch-list' job: when it ran and
;; how it ended, or a sentence that no refresh has run yet.
(define (last-refresh-row session)
  (let ((job (job-registry-latest (session-jobs session) "fetch-list")))
    (if job
      (let ((status (job-status job))
            (result (or (job-reason job)
                      (job-message job)
                      (job-summary job))))
        (make-prompt-row
         #:id "adblock:last-refresh"
         #:title (format #f "Last refresh: ~a" status)
         #:detail (format #f "~a -- ~a" (refresh-moment-text job) result)))
      (make-prompt-row
       #:id "adblock:last-refresh"
       #:title "No filter-list refresh yet"
       #:detail "M-x adblock-update downloads the adblock-sources lists"))))

(define (adblock-rows session buffer)
  "Return the rows `adblock-prompt' shows: the list files and what they compiled."
  (let* ((paths (config-value (session-config session) 'adblock-lists))
         (sources (config-value (session-config session) 'adblock-sources))
         (compiled (adblock-compiled session buffer))
         (compilation (car compiled))
         (unreadable (cadr compiled))
         (blocked (adblock-block-hosts compilation))
         (allowed (adblock-allow-hosts compilation))
         (allow-rules
          (filter (lambda (rule)
                    (string=? (assoc-ref rule "action") "allow"))
                  (adblock-intercept-rules compilation)))
         (selectors (adblock-hide-selectors compilation))
         (skipped (adblock-skipped compilation)))
    (append
     (if (null? paths)
       (list (make-prompt-row
              #:id "adblock:no-lists"
              #:title "No filter lists configured"
              #:detail "set the adblock-lists row to filter-list files"))
       (map (lambda (path)
              (make-prompt-row
               #:id (string-append "adblock:list:" path)
               #:title path
               #:detail (if (member path unreadable)
                          "cannot be read"
                          "read and compiled")))
            paths))
     (if (null? sources)
       (list (make-prompt-row
              #:id "adblock:no-sources"
              #:title "No filter-list sources configured"
              #:detail "set the adblock-sources row to \"URL = PATH\" entries"))
       (map (lambda (source)
              (make-prompt-row
               #:id (string-append "adblock:source:" source)
               #:title source
               #:detail "downloaded by adblock-update"))
            sources))
     (list (last-refresh-row session))
     (list
      (make-prompt-row
       #:id "adblock:blocked"
       #:title (format #f "Blocked hosts: ~a" (length blocked))
       #:detail (format #f "~a compiled into block rules"
                        (counted (length blocked) "host pattern" "s")))
      (make-prompt-row
       #:id "adblock:allowed"
       #:title (format #f "Exceptions: ~a"
                       (counted (length allow-rules) "allow rule" "s"))
       #:detail (format #f "~a allowed by host; allow rules win over blocks"
                        (counted (length allowed) "host" "s")))
      (make-prompt-row
       #:id "adblock:hidden"
       #:title (format #f "Hidden elements: ~a"
                       (counted (length selectors) "selector" "s"))
       #:detail "selectors compiled into scoped CSS sheets"))
     (map (lambda (entry)
            (let ((reason (car entry))
                  (count (cdr entry)))
              (make-prompt-row
               #:id (string-append "adblock:skipped:"
                                   (symbol->string reason))
               #:title (format #f "Skipped ~a rules: ~a"
                               (symbol->string reason) count)
               #:detail (string-append (skip-detail reason)
                                       ", not applied by the host contract"))))
          skipped))))

(define (open-adblock-prompt session)
  "Show the adblock mode's filter lists and what they compiled to.

This is the `adblock-prompt' command: the list files, the effective block and
exception counts, the hidden selector count, and every category of rule the
host contract could not apply, each in a prompt row."
  (let ((prompt (make-prompt #:title "Adblock filter lists" #:limit 20))
        (buffer (session-buffer session)))
    (prompt-add-source! prompt 'adblock
                        (lambda (query deliver)
                          (adblock-rows session buffer)))
    (prompt-refresh! prompt)
    (session-show-prompt! session prompt)
    prompt))

(define (adblock-toggle session)
  "Turn the adblock mode on or off for the focused buffer."
  (if (memq 'adblock (buffer-modes (session-buffer session)))
    (disable-mode session 'adblock)
    (enable-mode session 'adblock)))

(define (adblock-update session)
  "Download the filter lists named in the adblock-sources row as a supervised job.

This is the `adblock-update` command.  It reads `adblock-sources`,
`adblock-timeout` and `adblock-max-bytes` from the session's configuration and
asks the host for a `fetch-list` job with the rows newline-separated and the two
bounds as strings.  The mode fetches nothing itself: the job child downloads
each HTTP or HTTPS URL, writes each destination atomically only after the whole
response arrived, and keeps the previous file on any refusal.  `adblock-prompt`
shows the last refresh time and result, and a session with no source row refuses
by name instead of starting a job about nothing."
  (let* ((config (session-config session))
         (sources (config-value config 'adblock-sources))
         (timeout (config-value config 'adblock-timeout))
         (max-bytes (config-value config 'adblock-max-bytes)))
    (unless (pair? sources)
      (scm-error 'command-error 'adblock-update
                 (string-append
                  "no filter-list sources are configured: set the adblock-sources "
                  "row to \"URL = PATH\" entries")
                 '() #f))
    (session-start-job! session "fetch-list"
                        #:arguments
                        (list (cons "source" (string-join sources "\n"))
                              (cons "timeout" (number->string timeout))
                              (cons "max-bytes" (number->string max-bytes)))
                        #:seconds (min 86400
                                       (+ 60 (* timeout (length sources))))
                        #:urls (max 1 (length sources)))
    session))

(define (define-adblock-mode! session)
  "Define the adblock mode and its two commands in @var{session}.

The program calls this once, before the configuration's `modes' row is enabled,
so `M-x' can offer `adblock-toggle' and `adblock-prompt' the moment the browser
starts.  The mode is not enabled here: enabling is the configuration's decision
(its `modes' row) or the user's (the toggle)."
  (let ((keys (make-keymap 'adblock)))
    (define-key keys "C-c A" 'adblock-toggle)
    (define-key keys "C-c L" 'adblock-prompt)
    (define-key keys "C-c F" 'adblock-update)
    (define-command (session-registry session) 'adblock-toggle '()
      "Turn the adblock mode on or off for the focused buffer."
      adblock-toggle
      #:interactive '())
    (define-command (session-registry session) 'adblock-prompt '()
      "Show the adblock mode's filter lists and what they compiled to."
      open-adblock-prompt
      #:interactive '())
    (define-command (session-registry session) 'adblock-update '()
      "Download the filter lists named in the adblock-sources row as a supervised job."
      adblock-update
      #:interactive '())
    (define-mode (session-modes session) 'adblock
      "Block hosts named by filter lists and hide the selectors they name."
      #:keymap keys
      #:priority 20
      #:events '(view.load-changed)
      #:capabilities '(network filesystem)
      #:intercept adblock-mode-intercept-rules
      #:content adblock-mode-content-rules)))
