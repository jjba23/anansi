;; anansi -- the modes this tree ships, spec for `(anansi modes)'
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M3-08's *done when* is five modes, each a file that loads in a headless core,
;; plus M6-05's reader and small-web modes, and ADR-103's adblock mode.  Eight
;; files, eight modes.
;; with its own tests.  So this file starts a session with no host, no display and
;; no engine -- a `view.create' that answers a made-up handle, a `send' that
;; records nothing -- installs the shipped modes the way the program does, and
;; asserts what each one is: its rule in the policy bundle, the key its map adds to
;; the snapshot, or the hook its file added to the registry.
;;
;; The last test is the M3 exit criterion's own sentence: "a third-party mode file
;; adds a keymap, hooks a load event, renders a prompt row and adds an intercept
;; rule without touching the core".  It defines a mode in this *test*, using only
;; names `(anansi api)' exports, enables it, and checks all four claims.  If that
;; test passes, a mode is a file.
;;
;; Nothing here reads a network, starts a process or needs a display.

(define-module (veritas unit modes)
  #:use-module (veritas veritas)
  #:use-module (anansi api)
  #:use-module (anansi config)
  #:use-module (anansi modes)
  #:use-module (anansi modes clean-urls)
  #:use-module (anansi policy)
  #:use-module (json)
  #:use-module ((anansi session)
                #:select (session-dispatch-hooks!
                          session-policy
                          session-messages
                          session-keymap-snapshot
                          note-job-progress!
                          note-job-finished!))
  #:use-module (ice-9 ftw)
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  ;; `dynamic-wind*': Veritas runs a suite's tests as fibers, and a plain
  ;; `dynamic-wind' would remove the configuration file while its fibre is
  ;; suspended.  See the note on the same helper in the config spec.
  #:use-module (fibers scheduler)
  #:export (spec))

;; ====== A headless session with the shipped modes ======

;; How many configuration files this process has asked for: two tests must not
;; share a path.
(define %config-files 0)

(define (temporary-directory)
  "The environment's temporary directory when it names one, else /tmp."
  (let ((from-environment (getenv "TMPDIR")))
    (if (and from-environment (> (string-length from-environment) 0))
      from-environment
      "/tmp")))

;; Run THUNK with a real filter-list file holding TEXT, and remove it after.
(define (call-with-filter-list text thunk)
  (set! %config-files (+ %config-files 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (path (format #f "~a/anansi-adblock-~a-~a-~a.txt"
                       (temporary-directory) (getpid) nanoseconds %config-files)))
    (call-with-output-file path (lambda (port) (display text port)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk path))
     (lambda () (when (file-exists? path) (delete-file path))))))

;; Run THUNK with a real configuration file holding TEXT, and remove it after.
;; The rows are the point: a mode's rules come from the configuration, so a test
;; that faked the config would prove only that the fake agrees with itself.
(define (call-with-config text thunk)
  (set! %config-files (+ %config-files 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (path (format #f "~a/anansi-modes-~a-~a-~a.scm"
                       (temporary-directory) (getpid) nanoseconds %config-files)))
    (call-with-output-file path (lambda (port) (display text port)))
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk path))
     (lambda () (when (file-exists? path) (delete-file path))))))

;; Write TEXT to PATH.
(define (write-text path text)
  (call-with-output-file path (lambda (port) (display text port))))

;; Remove PATH and everything under it when it is a directory.
(define (remove-tree path)
  (when (file-exists? path)
    (if (file-is-directory? path)
      (begin
        (for-each (lambda (name)
                    (unless (member name '("." ".."))
                      (remove-tree (in-vicinity path name))))
                  (scandir path))
        (rmdir path))
      (delete-file path))))

;; Run THUNK with a real configuration directory holding configuration TEXT in
;; `config.scm' and an empty `modes/' drop-in directory, and remove both after.
;; The directory layout is the point: the session resolves neither path itself,
;; and a test that faked the files would prove only that the fake agrees.
(define (call-with-config-directory text thunk)
  (set! %config-files (+ %config-files 1))
  (let* ((now (gettimeofday))
         (nanoseconds (+ (* (car now) 1000000) (cdr now)))
         (root (format #f "~a/anansi-mode-directory-~a-~a-~a"
                       (temporary-directory) (getpid) nanoseconds %config-files))
         (modes (in-vicinity root "modes"))
         (config (in-vicinity root "config.scm")))
    (mkdir root)
    (mkdir modes)
    (write-text config text)
    (dynamic-wind*
     (lambda () #t)
     (lambda () (thunk config modes))
     (lambda () (remove-tree root)))))

;; A user mode file that defines one mode with one key.  It has no
;; `define-module': the loader gives it `(anansi api)' and `session'.
(define %user-probe-source
  (string-append
   "(define keys (make-keymap 'user-probe))\n"
   "(define-key keys \"C-c u\" 'user-probe-show)\n"
   "(define-command (session-registry session) 'user-probe-show '()\n"
   "  \"Show the user probe.\"\n"
   "  (lambda (session) '()) #:interactive '())\n"
   "(define-mode (session-modes session) 'user-probe-mode\n"
   "  \"A mode defined in the user's config directory.\"\n"
   "  #:keymap keys\n"
   "  #:priority 30)\n"))

;; The host side of these tests: it mints one view per `view.create' and records
;; the requests, so a property can assert what a mode made the browser ask for.
;; It answers nothing else, because no mode here asks for anything else.
(define* (mode-session #:key (config #f) (config-file #f) (mode-directory #f)
                       (recorded #f))
  (let ((views 0)
        (jobs 0))
    (make-session
     #:request (lambda (method parameters)
                 (when recorded
                   (vector-set! recorded 0
                                (cons (cons method parameters)
                                      (vector-ref recorded 0))))
                 (cond
                   [(equal? "view.create" method)
                    (set! views (+ views 1))
                    (list (cons "view" (format #f "v~a" views)))]
                   [(equal? "job.start" method)
                    (set! jobs (+ jobs 1))
                    (list (cons "job" (format #f "j~a" jobs)))]
                   [else '()]))
     #:close (lambda () #t)
     #:send (lambda (message) (if recorded
                                (vector-set! recorded 1
                                             (cons message (vector-ref recorded 1)))
                                #t))
     #:config config
     #:config-file config-file
     #:mode-directory mode-directory
     #:install-modes install-shipped-modes!)))

;; A recorder for the requests and the events of one session.
(define (make-recorder)
  (vector '() '()))

(define (recorded-requests recorder)
  (reverse (vector-ref recorder 0)))

;; The navigate arguments of every `view.command' the session sent, oldest first.
(define (navigations recorder)
  (filter-map (lambda (request)
                (and (equal? "view.command" (car request))
                  (equal? "navigate" (assoc-ref (cdr request) "command"))
                  (assoc-ref (assoc-ref (cdr request) "arguments") "url")))
              (recorded-requests recorder)))

;; A config whose rows are TEXT, loaded the way `main' loads one.
(define (config-with text)
  (call-with-config text load-config-file))

;; The bundle's intercept rules, as a list.
(define (intercept-rules session)
  (vector->list (policy-intercept (session-policy session))))

;; The bundle's content rules, as a list.
(define (content-rules session)
  (vector->list (policy-content (session-policy session))))

;; The binding a keymap snapshot gives SEQUENCE, or #f.
(define (snapshot-binding session sequence)
  (assoc-ref (assoc-ref (session-keymap-snapshot session) "bindings") sequence))

;; Run THUNK and return the sentence of the `command-error' it raised, or #f.
(define (refusal-message thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

(define modes-suite
  (suite "the shipped modes are files, and a mode is a file"
    (test "the seventeen modes install into a headless session, each with its commands"
      (let* ((session (mode-session))
             (registry (session-modes session)))
        (assert-equal #:expect '(adblock blocklist clean-urls cookie-banner dark
                                         force-https grayscale high-contrast
                                         no-autoplay no-image no-motion no-script
                                         no-webgl reader small-web user-css zoom)
          #:got (map mode-name (mode-registry-modes registry))
          #:name "installing the shipped modes defines the seventeen, in file order")
        (assert-equal #:expect (shipped-mode-names)
          #:got (map mode-name (mode-registry-modes registry))
          #:name "and the catalogue's names are the registry's")
        (for-each
         (lambda (name)
           (let ((command (session-command session
                                           (string->symbol
                                            (string-append
                                             (symbol->string name)
                                             "-toggle")))))
             (assert-true (and command (command? command))
               #:name (format #f "~a defined its toggle command" name))))
         '(adblock blocklist clean-urls cookie-banner dark force-https grayscale
                   high-contrast no-autoplay no-image no-motion no-script no-webgl
                   reader small-web user-css))
        (assert-equal #:expect "(mode-documentation mode) is never blank"
          #:got (if (every (lambda (mode)
                             (> (string-length (mode-documentation mode)) 0))
                           (mode-registry-modes registry))
                  "(mode-documentation mode) is never blank"
                  "a mode without documentation")
          #:name "every shipped mode can be described")
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "installing a mode does not enable it")))

    (test "a mode named in the modes row is enabled before the first keymap"
      (let* ((config (config-with "(anansi! 'modes '(\"dark\" \"zoom\"))\n"))
             (session (mode-session #:config config)))
        (assert-equal #:expect '(dark zoom)
          #:got (buffer-modes (session-buffer session))
          #:name "the row's names are the buffer's modes, in the row's order")
        (assert-equal #:expect "dark-toggle"
          #:got (snapshot-binding session "C-c D")
          #:name "the first snapshot already carries the mode's key")
        (assert-equal #:expect "zoom-in"
          #:got (snapshot-binding session "C-c +")
          #:name "and so does the other mode's")))

    (test "a user mode file in the config directory loads and the modes row enables it"
      (call-with-config-directory
       "(anansi! 'modes '(\"user-probe-mode\"))\n"
       (lambda (config-file modes-directory)
         (write-text (in-vicinity modes-directory "10-probe.scm")
                     %user-probe-source)
         ;; Hidden files and files that are not Scheme are not mode files.
         (write-text (in-vicinity modes-directory ".10-hidden.scm")
                     "(error \"a hidden file must not load\")\n")
         (write-text (in-vicinity modes-directory "notes.txt")
                     "(error \"a non-Scheme file must not load\")\n")
         (let* ((config (load-config-file config-file))
                (session (mode-session
                          #:config config
                          #:config-file config-file
                          #:mode-directory modes-directory)))
           (assert-equal #:expect '(user-probe-mode)
             #:got (buffer-modes (session-buffer session))
             #:name "the row enabled the mode the user file defined")
           (assert-equal #:expect "user-probe-show"
             #:got (snapshot-binding session "C-c u")
             #:name "the first keymap already carries the user mode's key")
           (assert-equal #:expect '()
             #:got (session-messages session)
             #:name "a good directory and a good row leave no finding")))))

    (test "a file that defines then raises leaves no partial definition behind"
      (call-with-config-directory
       "(anansi! 'modes '())\n"
       (lambda (config-file modes-directory)
         (write-text (in-vicinity modes-directory "10-partial.scm")
                     (string-append
                      "(define-command (session-registry session) 'partial-command '()\n"
                      "  \"Say nothing.\"\n"
                      "  (lambda (session) '()) #:interactive '())\n"
                      "(define-hook (session-hooks session) 'view.load-changed\n"
                      "  \"Watch loads.\")\n"
                      "(define-mode (session-modes session) 'partial-mode\n"
                      "  \"Defined before the failure.\")\n"
                      "(error \"boom after define\")\n"))
         (let* ((config (load-config-file config-file))
                (session (mode-session
                          #:config config
                          #:config-file config-file
                          #:mode-directory modes-directory)))
           (assert-equal #:expect '()
             #:got (buffer-modes (session-buffer session))
             #:name "the partial mode is not enabled")
           (assert-equal #:expect #f
             #:got (mode-registry-ref (session-modes session) 'partial-mode)
             #:name "the partial mode is not in the registry")
           (assert-equal #:expect #f
             #:got (command-registry-ref (session-registry session) 'partial-command)
             #:name "the partial command is not in the registry")
           (assert-equal #:expect #f
             #:got (hook-registry-ref (session-hooks session) 'view.load-changed)
             #:name "the partial hook is not in the registry")
           (assert-equal #:expect 1
             #:got (length (session-messages session))
             #:name "the failure is one finding")
           ;; Fix the file and ask for a reload through the routed command; the
           ;; definitions that were rolled back can now be made for the first time.
           (write-text (in-vicinity modes-directory "10-partial.scm")
                       (string-append
                        "(define-command (session-registry session) 'partial-command '()\n"
                        "  \"Say nothing.\"\n"
                        "  (lambda (session) '()) #:interactive '())\n"
                        "(define-hook (session-hooks session) 'view.load-changed\n"
                        "  \"Watch loads.\")\n"
                        "(define-mode (session-modes session) 'partial-mode\n"
                        "  \"A fixed mode.\")\n"))
           (write-text config-file "(anansi! 'modes '(\"partial-mode\"))\n")
           (assert-true (session-dispatch session 'reload-config '())
             #:name "the reload command accepts the fixed file")
           (assert-true (and (memq 'partial-mode
                                   (buffer-modes (session-buffer session)))
                          #t)
             #:name "the fixed file defined its mode and the row enabled it")))))

    (test "a missing mode directory is silent and a file path is one finding"
      (call-with-config-directory
       "(anansi! 'modes '())\n"
       (lambda (config-file modes-directory)
         (let* ((config (load-config-file config-file))
                (missing (mode-session
                          #:config config
                          #:config-file config-file
                          #:mode-directory (string-append modes-directory "/absent"))))
           (assert-equal #:expect '()
             #:got (session-messages missing)
             #:name "a missing modes directory is not a finding"))
         (let* ((config (load-config-file config-file))
                (not-directory (mode-session
                                #:config config
                                #:config-file config-file
                                #:mode-directory config-file))
                (messages (session-messages not-directory)))
           (assert-equal #:expect 1
             #:got (length messages)
             #:name "a mode path that is a file is one finding")
           (assert-matches #:pattern (make-regexp "is not a directory")
             #:got (car messages)
             #:name "and the finding says what is wrong")))))

    (test "reload scans the mode directory even when no config file is named"
      (call-with-config-directory
       "(anansi! 'modes '())\n"
       (lambda (config-file modes-directory)
         (let ((session (mode-session
                         #:config #f
                         #:config-file #f
                         #:mode-directory modes-directory)))
           (write-text (in-vicinity modes-directory "10-later.scm")
                       (string-append
                        "(define-mode (session-modes session) 'later-mode\n"
                        "  \"A mode added after start-up.\")\n"
                        "(enable-mode session 'later-mode #:grant #t)\n"))
           (assert-equal #:expect #f
             #:got (session-dispatch session 'reload-config '())
             #:name "there is still no configuration file to apply")
           (assert-true (and (memq 'later-mode
                                   (buffer-modes (session-buffer session)))
                          #t)
             #:name "but the new mode file loaded and enabled its mode")
           (assert-equal #:expect 1
             #:got (length (session-messages session))
             #:name "the log has the no-file row and no mode finding")
           (assert-matches #:pattern (make-regexp "there is no configuration file")
             #:got (car (session-messages session))
             #:name "and the row says there was no file")))))

    (test "a broken user mode file is one finding and the rest still load"
      (call-with-config-directory
       "(anansi! 'modes '(\"user-probe-mode\"))\n"
       (lambda (config-file modes-directory)
         (write-text (in-vicinity modes-directory "10-broken.scm")
                     "(error \"the user mode is broken\")\n")
         (write-text (in-vicinity modes-directory "20-probe.scm")
                     %user-probe-source)
         (let* ((config (load-config-file config-file))
                (session (mode-session
                          #:config config
                          #:config-file config-file
                          #:mode-directory modes-directory))
                (messages (session-messages session)))
           (assert-equal #:expect '(user-probe-mode)
             #:got (buffer-modes (session-buffer session))
             #:name "the good file still loaded and its mode is on")
           (assert-equal #:expect 1
             #:got (length messages)
             #:name "the broken file is one finding")
           (assert-matches #:pattern (make-regexp "10-broken[.]scm could not be loaded")
             #:got (car messages)
             #:name "the finding names the file that failed")
           (assert-matches #:pattern (make-regexp "the user mode is broken")
             #:got (car messages)
             #:name "and the sentence the file raised")
           ;; The failed file was not marked loaded: fix it, name the new mode in
           ;; the row and reload, and it loads and enables on the reload.
           (write-text (in-vicinity modes-directory "10-broken.scm")
                       (string-append
                        "(define-mode (session-modes session) 'recovered-mode\n"
                        "  \"A user mode that loads after it is fixed.\")\n"))
           (write-text config-file
                       "(anansi! 'modes '(\"user-probe-mode\" \"recovered-mode\"))\n")
           (assert-true (session-dispatch session 'reload-config '())
             #:name "the reload applies after the broken file is fixed")
           (assert-true (and (memq 'recovered-mode
                                   (buffer-modes (session-buffer session)))
                          #t)
             #:name "the retried file loaded and its mode was enabled")
           (assert-equal #:expect 2
             #:got (length (session-messages session))
             #:name "the reload added only its reloaded row, with no finding")
           (assert-equal #:expect (format #f "reloaded ~a" config-file)
             #:got (car (last-pair (session-messages session)))
             #:name "and that row names the configuration file")))))

    (test "reload applies the modes row to every open buffer and keeps manual modes"
      (call-with-config-directory
       "(anansi! 'modes '(\"user-probe-mode\" \"zoom\"))\n"
       (lambda (config-file modes-directory)
         (write-text (in-vicinity modes-directory "10-probe.scm")
                     %user-probe-source)
         (let* ((config (load-config-file config-file))
                (session (mode-session
                          #:config config
                          #:config-file config-file
                          #:mode-directory modes-directory))
                (first-buffer (session-buffer session)))
           (enable-mode session 'dark #:buffer first-buffer #:grant #t)
           ;; Give the first window a view, then put a second buffer in a second
           ;; pane so two buffers are open.
           (open-url session "https://example.org/")
           (session-dispatch session 'split-window-below '())
           (session-dispatch session 'new-buffer '())
           (let ((second-buffer (session-buffer session)))
             (assert-equal #:expect 2
               #:got (length (session-buffers session))
               #:name "two buffers are open")
             (assert-equal #:expect '()
               #:got (buffer-modes second-buffer)
               #:name "the new buffer started with no configured mode")
             ;; A new user mode file appears, and the row gains it while dropping
             ;; zoom; dark was enabled by hand and is not in the row at all.
             (write-text (in-vicinity modes-directory "20-shout.scm")
                         (string-append
                          "(define keys (make-keymap 'shout))\n"
                          "(define-key keys \"C-c s\" 'shout-show)\n"
                          "(define-command (session-registry session) 'shout-show '()\n"
                          "  \"Show the shout.\"\n"
                          "  (lambda (session) '()) #:interactive '())\n"
                          "(define-mode (session-modes session) 'shout-mode\n"
                          "  \"A second user mode.\"\n"
                          "  #:keymap keys)\n"))
             (write-text config-file
                         "(anansi! 'modes '(\"shout-mode\" \"user-probe-mode\"))\n")
             (assert-true (session-dispatch session 'reload-config '())
               #:name "the reload applied the new file and row")
             (assert-equal #:expect 1
               #:got (length (session-messages session))
               #:name "the reload said only that it reloaded the file")
             (assert-true (and (memq 'user-probe-mode (buffer-modes first-buffer))
                            (memq 'shout-mode (buffer-modes first-buffer))
                            (memq 'dark (buffer-modes first-buffer))
                            (not (memq 'zoom (buffer-modes first-buffer)))
                            #t)
               #:name "the first buffer gained the new mode, kept dark and lost zoom")
             (assert-true (and (memq 'user-probe-mode (buffer-modes second-buffer))
                            (memq 'shout-mode (buffer-modes second-buffer))
                            (not (memq 'dark (buffer-modes second-buffer)))
                            (not (memq 'zoom (buffer-modes second-buffer)))
                            #t)
               #:name "the second buffer got exactly the configured modes")
             (assert-equal #:expect "shout-show"
               #:got (snapshot-binding session "C-c s")
               #:name "the new mode's key is in the keymap of the focused buffer")
             ;; A second reload of the unchanged directory must not re-evaluate
             ;; the files: defining a mode twice would be a finding.
             (assert-true (session-dispatch session 'reload-config '())
               #:name "a reload with no change still applies")
             (assert-equal #:expect 2
               #:got (length (session-messages session))
               #:name "and adds only its reloaded row: the mode files loaded once")
             (assert-true (and (memq 'shout-mode (buffer-modes first-buffer))
                            (memq 'shout-mode (buffer-modes second-buffer))
                            #t)
               #:name "the modes stay on every buffer"))))))

    (test "reload reports an unknown mode and a failing callback without stopping"
      (call-with-config-directory
       "(anansi! 'modes '(\"user-probe-mode\"))\n"
       (lambda (config-file modes-directory)
         (write-text (in-vicinity modes-directory "10-probe.scm")
                     %user-probe-source)
         (write-text (in-vicinity modes-directory "30-fragile.scm")
                     (string-append
                      "(define-mode (session-modes session) 'fragile-mode\n"
                      "  \"A user mode whose enable callback fails.\"\n"
                      "  #:enable (lambda (session buffer mode)\n"
                      "             (enable-mode session 'nonesuch-mode)))\n"))
         (let* ((config (load-config-file config-file))
                (session (mode-session
                          #:config config
                          #:config-file config-file
                          #:mode-directory modes-directory)))
           (write-text config-file
                       (string-append
                        "(anansi! 'modes '(\"user-probe-mode\" "
                        "\"nonesuch\" \"fragile-mode\"))\n"))
           (assert-true (session-dispatch session 'reload-config '())
             #:name "the reload still applies")
           (let ((messages (session-messages session)))
             (assert-true (and (find (lambda (row)
                                       (string-contains row "enables the mode nonesuch"))
                                     messages)
                            #t)
               #:name "the unknown name is reported")
             (assert-true
               (and (find (lambda (row)
                            (string-contains row
                                             "could not enable the mode fragile-mode"))
                          messages)
                 #t)
               #:name "the failing callback is reported against its mode")
             (assert-true (and (find (lambda (row)
                                       (string-contains row
                                                        "there is no mode named nonesuch-mode"))
                                     messages)
                            #t)
               #:name "and the refusal reads as its sentence, not raw data"))
           (assert-true (and (memq 'user-probe-mode
                                   (buffer-modes (session-buffer session)))
                          (not (memq 'fragile-mode
                                     (buffer-modes (session-buffer session))))
                          #t)
             #:name "the good mode stays on and the failed mode stays off")))))

    (test "a mode the configuration names but the core lacks is a message, not a refusal"
      (let* ((config (config-with "(anansi! 'modes '(\"nonesuch\"))\n"))
             (session (mode-session #:config config)))
        (assert-equal #:expect '()
          #:got (buffer-modes (session-buffer session))
          #:name "nothing was enabled")
        (assert-equal #:expect 1
          #:got (length (session-messages session))
          #:name "the start-up said so")
        (assert-matches #:pattern (make-regexp "enables the mode nonesuch")
          #:got (car (session-messages session))
          #:name "and named the row it could not honour")))

    (test "the blocklist compiles the configured patterns into intercept rules"
      (let* ((config (config-with
                      (string-append
                       "(anansi! 'blocklist '(\"ads.example.com\" \"t.example\"))\n"
                       "(anansi! 'modes '(\"blocklist\"))\n")))
             (session (mode-session #:config config))
             (rules (intercept-rules session)))
        (assert-equal #:expect 2
          #:got (length rules)
          #:name "one rule per pattern")
        (assert-equal #:expect '("block" "block")
          #:got (map (lambda (rule) (assoc-ref rule "action")) rules)
          #:name "both are blocks")
        (assert-equal #:expect '("ads.example.com" "t.example")
          #:got (map (lambda (rule) (assoc-ref rule "pattern")) rules)
          #:name "and the patterns are the row's, sorted")
        (assert-equal #:expect '("blocklist" "blocklist")
          #:got (map (lambda (rule) (assoc-ref rule "mode")) rules)
          #:name "each rule names the mode that asked for it")
        (assert-equal #:expect '()
          #:got (policy-diff (session-policy session) (session-policy session))
          #:name "two compiles of one session are the same bundle")))

    (test "the blocklist's rules survive the policy bundle's JSON encoding"
      ;; The milestone's done-when: a rule does not merely sit in a Scheme vector,
      ;; it reaches the encoder the host decodes.
      (let* ((config (config-with
                      (string-append
                       "(anansi! 'blocklist '(\"ads.example.com\"))\n"
                       "(anansi! 'modes '(\"blocklist\"))\n")))
             (session (mode-session #:config config))
             (json (scm->json-string (policy->alist (session-policy session)))))
        (assert-true (and (string-contains json "\"pattern\":\"ads.example.com\"") #t)
          #:name "the configured pattern is in the bundle's JSON")
        (assert-true (and (string-contains json "\"action\":\"block\"") #t)
          #:name "with the action the host executes")
        (assert-true (and (string-contains json "\"mode\":\"blocklist\"") #t)
          #:name "and the mode that asked for it")))

    (test "the blocklist compiles nothing when its row is empty"
      (let ((session (mode-session)))
        (enable-mode session 'blocklist #:grant #t)
        (assert-equal #:expect '()
          #:got (intercept-rules session)
          #:name "a mode with no patterns blocks nothing, not everything")))

    (test "the adblock mode compiles a filter list into intercept and content rules"
      (call-with-filter-list
       (string-append
        "! test list\n"
        "||ads.example.com^\n"
        "||tracker.example.org^\n"
        "@@||allowed.example.com^\n"
        "||allowed.example.com^\n"
        "||metrics.example.com^$third-party\n"
        "||cdn.example.net/ads.js\n"
        "##.ad-banner\n"
        "example.com##.scoped\n")
       (lambda (filter-path)
         (let* ((config (config-with
                         (string-append
                          (format #f "(anansi! 'adblock-lists '~s)\n"
                                  (list filter-path))
                          "(anansi! 'modes '(\"adblock\"))\n")))
                (session (mode-session #:config config))
                (rules (intercept-rules session))
                (content (content-rules session))
                (json (scm->json-string (policy->alist (session-policy session)))))
           (assert-equal #:expect '(adblock)
             #:got (buffer-modes (session-buffer session))
             #:name "the mode is enabled by the modes row")
           (assert-equal #:expect '("allowed.example.com" "ads.example.com"
                                    "allowed.example.com" "cdn.example.net"
                                    "metrics.example.com" "tracker.example.org")
             #:got (map (lambda (rule) (assoc-ref rule "pattern")) rules)
             #:name "the bundle sorts rules by text, allow first")
           (assert-equal #:expect '("allow" "block" "block" "block" "block" "block")
             #:got (map (lambda (rule) (assoc-ref rule "action")) rules)
             #:name "the exception is an allow rule, and allow wins regardless of order")
           (assert-equal #:expect '("adblock" "adblock" "adblock" "adblock"
                                    "adblock" "adblock")
             #:got (map (lambda (rule) (assoc-ref rule "mode")) rules)
             #:name "each rule names the adblock mode")
           (assert-equal #:expect "/ads.js"
             #:got (assoc-ref (list-ref rules 3) "path")
             #:name "the path rule carries its literal path")
           (assert-equal #:expect "third-party"
             #:got (assoc-ref (list-ref rules 4) "party")
             #:name "the option rule carries its party")
           (assert-equal #:expect 2
             #:got (length content)
             #:name "the generic and scoped selectors compile to two sheets")
           (assert-equal #:expect "css"
             #:got (assoc-ref (car content) "kind")
             #:name "a stylesheet")
           (assert-equal #:expect "adblock"
             #:got (assoc-ref (car content) "mode")
             #:name "attributed to the adblock mode")
           (assert-true
             (and (string-contains (assoc-ref (car content) "text")
                                   ".ad-banner { display: none !important; }")
               #t)
             #:name "the generic sheet hides its selector")
           (assert-true
             (equal? (vector "example.com")
                     (assoc-ref (cadr content) "sites"))
             #:name "the scoped sheet names the site it applies to")
           (assert-true (and (string-contains json "\"mode\":\"adblock\"") #t)
             #:name "the rules survive the policy bundle's JSON encoding")
           (let ((prompt (session-dispatch session 'adblock-prompt '())))
             (assert-true
               (any (lambda (row)
                      (and (string-contains (prompt-row-title row)
                                            "Blocked hosts: 5")
                        #t))
                    (prompt-rows prompt))
               #:name "the prompt reports the compiled block count")
             (assert-true
               (any (lambda (row)
                      (and (string-contains (prompt-row-title row)
                                            "Exceptions: 1 allow rule")
                        #t))
                    (prompt-rows prompt))
               #:name "and counts the compiled allow rules")
             (assert-true
               (any (lambda (row)
                      (and (string-contains (prompt-row-title row)
                                            "Hidden elements: 2 selectors")
                        #t))
                    (prompt-rows prompt))
               #:name "and the selectors hidden by scoped sheets"))))))

    (test "the adblock allow row wins, and an unreadable list compiles nothing"
      (call-with-filter-list
       (string-append
        "||example.com^\n"
        "||ads.example.com^\n"
        "||keep.example.net^\n"
        "@@||sub.example.com^\n")
       (lambda (filter-path)
         (let* ((config (config-with
                         (string-append
                          (format #f "(anansi! 'adblock-lists '~s)\n"
                                  (list filter-path))
                          "(anansi! 'adblock-allow '(\"sub.example.com\"))\n"
                          "(anansi! 'modes '(\"adblock\"))\n")))
                (session (mode-session #:config config)))
           (assert-equal #:expect '("sub.example.com" "example.com"
                                    "keep.example.net")
             #:got (map (lambda (rule) (assoc-ref rule "pattern"))
                        (intercept-rules session))
             #:name "the parent block stays and both allow rules carve the child")
           (assert-equal #:expect '("allow" "block" "block")
             #:got (map (lambda (rule) (assoc-ref rule "action"))
                        (intercept-rules session))
             #:name "the allow row and the list exception become allow rules")
           (assert-equal #:expect '()
             #:got (content-rules session)
             #:name "no generic selector means no empty sheet"))))
      (let* ((missing (format #f "~a/anansi-missing-adblock-~a.txt"
                              (temporary-directory) (getpid)))
             (config (config-with
                      (format #f
                              "(anansi! 'adblock-lists '~s)\n(anansi! 'modes '(\"adblock\"))\n"
                              (list missing))))
             (session (mode-session #:config config))
             (prompt (session-dispatch session 'adblock-prompt '())))
        (assert-equal #:expect '()
          #:got (intercept-rules session)
          #:name "an unreadable list compiles to no block rules")
        (assert-true
          (any (lambda (row)
                 (and (string=? "cannot be read" (prompt-row-detail row))
                   (string=? missing (prompt-row-title row))
                   #t))
               (prompt-rows prompt))
          #:name "and the prompt names the list it could not read"))
      (let ((session (mode-session)))
        (enable-mode session 'adblock #:grant #t)
        (assert-equal #:expect '()
          #:got (intercept-rules session)
          #:name "a mode with no lists blocks nothing")
        (assert-equal #:expect '()
          #:got (content-rules session)
          #:name "and injects no sheet")))

    (test "adblock-update starts a fetch-list job and adblock-prompt shows the last refresh"
      (let ((empty (mode-session)))
        (assert-matches
          #:pattern (make-regexp "adblock-sources")
          #:got (refusal-message
                 (lambda () (session-dispatch empty 'adblock-update '())))
          #:name "a session with no source row refuses by name")
        (let* ((prompt (session-dispatch empty 'adblock-prompt '()))
               (row (find (lambda (row)
                            (equal? "adblock:last-refresh" (prompt-row-id row)))
                          (prompt-rows prompt))))
          (assert-equal #:expect "No filter-list refresh yet"
            #:got (prompt-row-title row)
            #:name "a session with no refresh says so in the prompt")))
      (let* ((config (config-with
                      (string-append
                       "(anansi! 'adblock-sources '(\"https://example.test/a = /tmp/a\"\n"
                       "                             \"https://example.test/b = /tmp/b\"))\n"
                       "(anansi! 'adblock-timeout 45 'adblock-max-bytes 2048)\n")))
             (recorder (make-recorder))
             (session (mode-session #:config config #:recorded recorder)))
        (session-dispatch session 'adblock-update '())
        (let* ((request (find (lambda (entry)
                                (equal? "job.start" (car entry)))
                              (recorded-requests recorder)))
               (params (cdr request))
               (arguments (assoc-ref params "arguments"))
               (budget (assoc-ref params "budget")))
          (assert-equal #:expect "fetch-list"
            #:got (assoc-ref params "kind")
            #:name "the command asks for a fetch-list job")
          (assert-equal #:expect
            (cons "source"
                  (string-append "https://example.test/a = /tmp/a"
                                 "\n"
                                 "https://example.test/b = /tmp/b"))
            #:got (assoc "source" arguments)
            #:name "the rows travel newline-separated as one argument")
          (assert-equal #:expect "45" #:got (assoc-ref arguments "timeout")
            #:name "and the timeout row")
          (assert-equal #:expect "2048" #:got (assoc-ref arguments "max-bytes")
            #:name "and the size cap row")
          (assert-equal #:expect 150 #:got (assoc-ref budget "seconds")
            #:name "the job budget allows sixty seconds plus two timeouts")
          (assert-equal #:expect 2 #:got (assoc-ref budget "urls")
            #:name "and the URL budget is the row count"))
        (let ((prompt (session-dispatch session 'adblock-prompt '())))
          (let ((row (find (lambda (row)
                             (equal? "adblock:last-refresh" (prompt-row-id row)))
                           (prompt-rows prompt))))
            (assert-true (and row #t)
              #:name "the prompt has a last-refresh row")
            (when row
              (assert-equal #:expect "Last refresh: running"
                #:got (prompt-row-title row)
                #:name "a running refresh is named as running")
              (assert-matches #:pattern (make-regexp "started")
                #:got (prompt-row-detail row)
                #:name "with its start time")))
          (assert-true
            (any (lambda (row)
                   (equal? "https://example.test/a = /tmp/a"
                           (prompt-row-title row)))
                 (prompt-rows prompt))
            #:name "and lists the configured source row"))
        (note-job-progress! session
                            '(("job" . "j1") ("fraction" . 1.0)
                              ("message" . "2 filter lists refreshed")))
        (note-job-finished! session
                            '(("job" . "j1") ("status" . "exited") ("code" . 0)))
        (let* ((prompt (session-dispatch session 'adblock-prompt '()))
               (row (find (lambda (row)
                            (equal? "adblock:last-refresh" (prompt-row-id row)))
                          (prompt-rows prompt))))
          (assert-equal #:expect "Last refresh: exited"
            #:got (prompt-row-title row)
            #:name "the prompt names a clean last refresh")
          (assert-matches #:pattern (make-regexp "UTC -- 2 filter lists refreshed")
            #:got (prompt-row-detail row)
            #:name "with its time and result"))
        (session-dispatch session 'adblock-update '())
        (note-job-finished! session
                            '(("job" . "j2") ("status" . "failed") ("code" . 1)
                              ("reason" . "a source is not an HTTP or HTTPS URL")))
        (let* ((prompt (session-dispatch session 'adblock-prompt '()))
               (row (find (lambda (row)
                            (equal? "adblock:last-refresh" (prompt-row-id row)))
                          (prompt-rows prompt))))
          (assert-equal #:expect "Last refresh: failed"
            #:got (prompt-row-title row)
            #:name "a failed refresh is its own title")
          (assert-matches #:pattern (make-regexp "not an HTTP or HTTPS URL")
            #:got (prompt-row-detail row)
            #:name "and the failure names why")))
      (let* ((config (config-with "(anansi! 'modes '(\"adblock\"))\n"))
             (session (mode-session #:config config)))
        (assert-equal #:expect "adblock-update"
          #:got (snapshot-binding session "C-c F")
          #:name "C-c F runs adblock-update when adblock is enabled")))

    (test "an adblock list rewritten on disk recompiles on the next compile"
      (call-with-filter-list
       "||old.example.com^\n"
       (lambda (filter-path)
         (let* ((config (config-with
                         (string-append
                          (format #f "(anansi! 'adblock-lists '~s)\n"
                                  (list filter-path))
                          "(anansi! 'modes '(\"adblock\"))\n")))
                (session (mode-session #:config config)))
           (assert-equal #:expect '("old.example.com")
             #:got (map (lambda (rule) (assoc-ref rule "pattern"))
                        (intercept-rules session))
             #:name "the first compile reads the initial list")
           (call-with-output-file filter-path
                                  (lambda (port)
                                    (display "||new.example.com^\n" port)
                                    (display "||other.example.com^\n" port)))
           (assert-equal #:expect '("new.example.com" "other.example.com")
             #:got (map (lambda (rule) (assoc-ref rule "pattern"))
                        (intercept-rules session))
             #:name "a rewritten file changes the compilation key and recompiles")))))

    (test "the dark mode compiles one sheet into the content section"
      (let ((session (mode-session)))
        (enable-mode session 'dark #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule")
          (assert-equal #:expect "css"
            #:got (assoc-ref (car rules) "kind")
            #:name "a sheet")
          (assert-matches #:pattern (make-regexp "prefers-color-scheme|color-scheme")
            #:got (assoc-ref (car rules) "text")
            #:name "whose text is the dark sheet")
          (assert-equal #:expect "dark"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the dark mode"))))

    (test "reader mode compiles a scoped sheet and the script that chooses it"
      (let ((session (mode-session)))
        (enable-mode session 'reader #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 2
            #:got (length rules)
            #:name "a sheet and a script")
          (assert-equal #:expect '("css" "script")
            #:got (map (lambda (rule) (assoc-ref rule "kind")) rules)
            #:name "in that order, so the sheet is there when the script runs")
          (assert-equal #:expect '("reader" "reader")
            #:got (map (lambda (rule) (assoc-ref rule "mode")) rules)
            #:name "both attributed to the reader mode")
          (assert-matches #:pattern (make-regexp "data-anansi-reader")
            #:got (assoc-ref (car rules) "text")
            #:name "the sheet is scoped to the state the script sets")
          (assert-matches #:pattern (make-regexp "400")
            #:got (assoc-ref (cadr rules) "text")
            #:name "the script uses the documented text minimum")
          (assert-matches #:pattern (make-regexp "refused")
            #:got (assoc-ref (cadr rules) "text")
            #:name "and a page without an article gets a named state, not a blank one"))))

    (test "small-web mode compiles one sheet and touches no script"
      (let ((session (mode-session)))
        (enable-mode session 'small-web #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule")
          (assert-equal #:expect "css"
            #:got (assoc-ref (car rules) "kind")
            #:name "a sheet")
          (assert-equal #:expect "small-web"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the small-web mode")
          (assert-matches #:pattern (make-regexp "max-width: 44rem")
            #:got (assoc-ref (car rules) "text")
            #:name "with the small web's measure"))))

    (test "the grayscale mode compiles one CSS filter sheet"
      (let ((session (mode-session)))
        (enable-mode session 'grayscale #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule")
          (assert-equal #:expect "css"
            #:got (assoc-ref (car rules) "kind")
            #:name "a sheet")
          (assert-equal #:expect "grayscale"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the grayscale mode")
          (assert-matches #:pattern (make-regexp "grayscale\\(100%\\)")
            #:got (assoc-ref (car rules) "text")
            #:name "draining colour with a CSS filter"))))

    (test "the high-contrast mode compiles one sheet with a focus ring"
      (let ((session (mode-session)))
        (enable-mode session 'high-contrast #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule")
          (assert-equal #:expect "css"
            #:got (assoc-ref (car rules) "kind")
            #:name "a sheet")
          (assert-equal #:expect "high-contrast"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the high-contrast mode")
          (assert-matches #:pattern (make-regexp ":focus-visible")
            #:got (assoc-ref (car rules) "text")
            #:name "drawing a visible keyboard focus ring")
          (assert-matches #:pattern (make-regexp "contrast\\(115%\\)")
            #:got (assoc-ref (car rules) "text")
            #:name "and boosting contrast on the root"))))

    (test "the no-motion mode compiles one sheet that stops animation and smooth scroll"
      (let ((session (mode-session)))
        (enable-mode session 'no-motion #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule")
          (assert-equal #:expect "no-motion"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the no-motion mode")
          (assert-matches #:pattern (make-regexp "animation: none")
            #:got (assoc-ref (car rules) "text")
            #:name "turning animations off")
          (assert-matches #:pattern (make-regexp "scroll-behavior: auto")
            #:got (assoc-ref (car rules) "text")
            #:name "and restoring instant scrolling"))))

    (test "the no-image mode blocks image requests and hides their elements"
      (let ((session (mode-session)))
        (enable-mode session 'no-image #:grant #t)
        (let ((rules (intercept-rules session))
              (content (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one intercept rule")
          (assert-equal #:expect '("block" "*")
            #:got (list (assoc-ref (car rules) "action")
                        (assoc-ref (car rules) "pattern"))
            #:name "blocking every request the matcher names")
          (assert-equal #:expect '("image")
            #:got (vector->list (assoc-ref (car rules) "types"))
            #:name "with the image resource type")
          (assert-equal #:expect "no-image"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the no-image mode")
          (assert-equal #:expect 1
            #:got (length content)
            #:name "one content rule")
          (assert-equal #:expect "css"
            #:got (assoc-ref (car content) "kind")
            #:name "a sheet that hides the elements")
          (assert-matches #:pattern (make-regexp "background-image: none")
            #:got (assoc-ref (car content) "text")
            #:name "and suppresses CSS background images")
          (assert-equal #:expect "no-image"
            #:got (assoc-ref (car content) "mode")
            #:name "both rules name the same mode"))))

    (test "the no-script mode blocks external scripts and adds no content rule"
      (let ((session (mode-session)))
        (enable-mode session 'no-script #:grant #t)
        (let ((rules (intercept-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one intercept rule")
          (assert-equal #:expect '("block" "*")
            #:got (list (assoc-ref (car rules) "action")
                        (assoc-ref (car rules) "pattern"))
            #:name "blocking every request the matcher names")
          (assert-equal #:expect '("script")
            #:got (vector->list (assoc-ref (car rules) "types"))
            #:name "with the script resource type")
          (assert-equal #:expect "no-script"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the no-script mode")
          (assert-equal #:expect '()
            #:got (content-rules session)
            #:name "and no content rule of its own"))))

    (test "the no-webgl mode compiles one script that refuses WebGL contexts"
      (let ((session (mode-session)))
        (enable-mode session 'no-webgl #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule")
          (assert-equal #:expect "script"
            #:got (assoc-ref (car rules) "kind")
            #:name "a script")
          (assert-equal #:expect "no-webgl"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the no-webgl mode")
          (assert-matches #:pattern (make-regexp "getContext")
            #:got (assoc-ref (car rules) "text")
            #:name "that wraps the canvas context method")
          (assert-matches #:pattern (make-regexp "webgl2")
            #:got (assoc-ref (car rules) "text")
            #:name "and names the WebGL context kinds"))))

    (test "the no-autoplay mode compiles one script that pauses media"
      (let ((session (mode-session)))
        (enable-mode session 'no-autoplay #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule")
          (assert-equal #:expect "script"
            #:got (assoc-ref (car rules) "kind")
            #:name "a script")
          (assert-equal #:expect "no-autoplay"
            #:got (assoc-ref (car rules) "mode")
            #:name "attributed to the no-autoplay mode")
          (assert-matches #:pattern (make-regexp "removeAttribute\\('autoplay'\\)")
            #:got (assoc-ref (car rules) "text")
            #:name "clearing the autoplay attribute")
          (assert-matches #:pattern (make-regexp "MutationObserver")
            #:got (assoc-ref (car rules) "text")
            #:name "and watching the body for later media"))))

    (test "the cookie-banner mode compiles a hiding sheet and a reject script"
      (let ((session (mode-session)))
        (enable-mode session 'cookie-banner #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 2
            #:got (length rules)
            #:name "a sheet and a script")
          (assert-equal #:expect '("css" "script")
            #:got (map (lambda (rule) (assoc-ref rule "kind")) rules)
            #:name "in that order")
          (assert-equal #:expect '("cookie-banner" "cookie-banner")
            #:got (map (lambda (rule) (assoc-ref rule "mode")) rules)
            #:name "both attributed to the cookie-banner mode")
          (assert-matches #:pattern (make-regexp "onetrust-banner-sdk")
            #:got (assoc-ref (car rules) "text")
            #:name "the sheet names the common consent containers")
          (assert-matches #:pattern (make-regexp "clickReject")
            #:got (assoc-ref (cadr rules) "text")
            #:name "the script looks for a reject control")
          (assert-matches #:pattern (make-regexp "data-anansi-cookie-banner")
            #:got (assoc-ref (cadr rules) "text")
            #:name "and records what it did on the root"))))

    (test "clean-URLs strips tracking parameters and navigates once"
      (assert-equal #:expect "https://example.org/a?b=1#frag"
        #:got (clean-url "https://example.org/a?utm_source=news&b=1#frag")
        #:name "a tracking parameter is dropped and the rest is kept in order")
      (assert-equal #:expect "https://example.org/a"
        #:got (clean-url "https://example.org/a?utm_source=news")
        #:name "an address whose only query parameter is a tracker drops the ?")
      (assert-equal #:expect #f
        #:got (clean-url "https://example.org/a?b=1")
        #:name "an already clean address is unchanged")
      (assert-equal #:expect "https://example.org/a?b=1"
        #:got (clean-url "https://example.org/a?UTM_CAMPAIGN=x&b=1")
        #:name "a parameter name is compared in lower case")
      (assert-equal #:expect "https://example.org/#top"
        #:got (clean-url "https://example.org/?fbclid=x#top")
        #:name "the fragment is preserved when the whole query is a tracker")
      (assert-equal #:expect #f
        #:got (clean-url "ftp://example.org/?utm_source=x")
        #:name "only http and https addresses are rewritten")
      (let* ((recorder (make-recorder))
             (session (mode-session #:recorded recorder)))
        (open-url session "https://example.org/")
        (enable-mode session 'clean-urls #:grant #t)
        (let ((before (length (navigations recorder))))
          (session-dispatch-hooks!
           session
           '(("event" . "view.url-changed") ("view" . "v1")
             ("url" . "https://example.org/a?utm_source=news&b=1")))
          (assert-equal #:expect "https://example.org/a?b=1"
            #:got (last (navigations recorder))
            #:name "a page that landed with a tracking parameter is navigated clean")
          (assert-equal #:expect (+ before 1)
            #:got (length (navigations recorder))
            #:name "once")
          ;; The same report again is the site's answer, not a new navigation.
          (session-dispatch-hooks!
           session
           '(("event" . "view.url-changed") ("view" . "v1")
             ("url" . "https://example.org/a?utm_source=news&b=1")))
          (assert-equal #:expect (+ before 1)
            #:got (length (navigations recorder))
            #:name "and the loop guard stops a site that redirects back")
          (session-dispatch-hooks!
           session
           '(("event" . "view.url-changed") ("view" . "v1")
             ("url" . "https://example.org/already-clean")))
          (assert-equal #:expect (+ before 1)
            #:got (length (navigations recorder))
            #:name "a clean address is left alone")))
      ;; Disabled: the hook stays on the registry and must stay quiet.
      (let* ((recorder (make-recorder))
             (session (mode-session #:recorded recorder)))
        (open-url session "https://example.org/")
        (let ((before (length (navigations recorder))))
          (session-dispatch-hooks!
           session
           '(("event" . "view.url-changed") ("view" . "v1")
             ("url" . "https://example.org/a?utm_source=news")))
          (assert-equal #:expect before
            #:got (length (navigations recorder))
            #:name "a mode that is not enabled cleans nothing"))))

    (test "each new mode toggles on and off and claims its own C-c key"
      (let ((session (mode-session))
            (new-modes '(("clean-urls" . "C-c Q")
                         ("cookie-banner" . "C-c O")
                         ("grayscale" . "C-c G")
                         ("high-contrast" . "C-c C")
                         ("no-autoplay" . "C-c T")
                         ("no-image" . "C-c I")
                         ("no-motion" . "C-c M")
                         ("no-script" . "C-c S")
                         ("no-webgl" . "C-c V"))))
        (for-each
         (lambda (entry)
           (let ((name (string->symbol (car entry)))
                 (command (string->symbol
                           (string-append (car entry) "-toggle"))))
             ;; The grant is recorded so the toggle can turn the mode back on.
             (enable-mode session name #:grant #t)
             (assert-equal #:expect (string-append (car entry) "-toggle")
               #:got (snapshot-binding session (cdr entry))
               #:name (format #f "~a is bound to ~a" (cdr entry) (car entry)))
             (session-dispatch session command '())
             (assert-equal #:expect #f
               #:got (and (memq name (buffer-modes (session-buffer session))) #t)
               #:name (format #f "~a disables ~a" command (car entry)))
             (session-dispatch session command '())
             (assert-equal #:expect #t
               #:got (and (memq name (buffer-modes (session-buffer session))) #t)
               #:name (format #f "~a enables ~a again" command (car entry)))))
         new-modes)))

    (test "the context menu offers the reading modes that are installed"
      (let* ((session (mode-session))
             (prompt (context-menu session))
             (ids (map prompt-row-id (prompt-rows prompt))))
        (assert-true (and (member "context:reader" ids)
                       (member "context:small-web" ids)
                       (member "context:dark" ids)
                       #t)
          #:name "reader, small web and dark are rows when their commands exist")
        (assert-true (and (member "context:back" ids) #t)
          #:name "and the page actions are still there")))

    (test "the user CSS mode compiles a file path, and nothing when the row is empty"
      (let* ((config (config-with "(anansi! 'user-css \"/tmp/my.css\")\n"))
             (session (mode-session #:config config)))
        (enable-mode session 'user-css #:grant #t)
        (let ((rules (content-rules session)))
          (assert-equal #:expect 1
            #:got (length rules)
            #:name "one rule for a configured sheet")
          (assert-equal #:expect "/tmp/my.css"
            #:got (assoc-ref (car rules) "url")
            #:name "the rule names the file, not its text")
          (assert-equal #:expect "css"
            #:got (assoc-ref (car rules) "kind")
            #:name "as a stylesheet")))
      (let ((session (mode-session)))
        (enable-mode session 'user-css #:grant #t)
        (assert-equal #:expect '()
          #:got (content-rules session)
          #:name "an unconfigured sheet is no rule at all")))

    (test "force-HTTPS compiles one upgrade rule and reacts to an http page"
      (let* ((recorder (make-recorder))
             (session (mode-session #:recorded recorder)))
        (open-url session "https://example.org/")
        (enable-mode session 'force-https #:grant #t)
        (assert-equal #:expect '(("upgrade" "*"))
          #:got (map (lambda (rule)
                       (list (assoc-ref rule "action")
                             (assoc-ref rule "pattern")))
                     (intercept-rules session))
          #:name "every http request is upgraded")
        (let ((before (length (navigations recorder))))
          (session-dispatch-hooks!
           session
           '(("event" . "view.url-changed") ("view" . "v1")
             ("url" . "http://example.org/page")))
          (assert-equal #:expect "https://example.org/page"
            #:got (last (navigations recorder))
            #:name "a page that landed on http:// is navigated to https://")
          (assert-equal #:expect (+ before 1)
            #:got (length (navigations recorder))
            #:name "once")
          ;; The same report again is the site's answer, not a new navigation.
          (session-dispatch-hooks!
           session
           '(("event" . "view.url-changed") ("view" . "v1")
             ("url" . "http://example.org/page")))
          (assert-equal #:expect (+ before 1)
            #:got (length (navigations recorder))
            #:name "and the loop guard stops a site that redirects back")))
      ;; Disabled: the hook is still on the registry and must stay quiet.
      (let* ((recorder (make-recorder))
             (session (mode-session #:recorded recorder)))
        (open-url session "https://example.org/")
        (let ((before (length (navigations recorder))))
          (session-dispatch-hooks!
           session
           '(("event" . "view.url-changed") ("view" . "v1")
             ("url" . "http://example.org/again")))
          (assert-equal #:expect before
            #:got (length (navigations recorder))
            #:name "a mode that is not enabled upgrades nothing"))))

    (test "the zoom mode steps the page and stops at the core's bounds"
      (let ((session (mode-session)))
        (enable-mode session 'zoom #:grant #t)
        (open-url session "https://example.org/")
        (session-dispatch session 'zoom-in '())
        (assert-true (> (buffer-variable (session-buffer session) 'zoom 1.0) 1.0)
          #:name "zoom-in enlarges the page")
        (let loop ((count 0))
          (when (< count 40)
            (session-dispatch session 'zoom-in '())
            (loop (+ count 1))))
        (assert-equal #:expect 5.0
          #:got (buffer-variable (session-buffer session) 'zoom 1.0)
          #:name "a held key stops at the maximum instead of refusing")
        (let loop ((count 0))
          (when (< count 60)
            (session-dispatch session 'zoom-out '())
            (loop (+ count 1))))
        (assert-equal #:expect 0.25
          #:got (buffer-variable (session-buffer session) 'zoom 1.0)
          #:name "and at the minimum in the other direction")
        (session-dispatch session 'zoom-reset '())
        (assert-equal #:expect 1.0
          #:got (buffer-variable (session-buffer session) 'zoom 1.0)
          #:name "zoom-reset shows the page at its own size")))

    ;; The M3 exit criterion, as a test: a mode defined here -- not in the core,
    ;; not in a shipped file -- does all four things a mode is for.
    (test "a third-party mode adds a keymap, a hook, a prompt row and an intercept rule"
      (let* ((session (mode-session))
             (registry (session-modes session))
             (keys (make-keymap 'probe))
             (seen '()))
        (define-key keys "C-c p" 'probe-show)
        (define-command (session-registry session) 'probe-show '()
          "Show the probe's rows in a prompt."
          (lambda (session)
            (let ((prompt (make-prompt #:title "Probe" #:limit 5)))
              (prompt-add-source!
               prompt 'probe
               (lambda (query deliver)
                 (list (make-prompt-row #:id "probe:1"
                                        #:title "the probe's row"))))
              (prompt-refresh! prompt)
              (session-show-prompt! session prompt)
              (prompt-rows (session-prompt-buffer session))))
          #:interactive '())
        (define-hook (session-hooks session) 'view.load-changed
          "The probe watches a load.")
        (add-hook-handler! (session-hooks session) 'view.load-changed
                           (lambda (session event)
                             (set! seen (assoc-ref event "state"))))
        (define-mode registry 'probe
                     "A mode defined in a test, with keys, a hook, rows and a rule."
                     #:keymap keys
                     #:priority 40
                     #:events '(view.load-changed)
                     #:capabilities '(network)
                     #:intercept (list (list (cons "action" "block")
                                             (cons "pattern" "probe.example"))))
        (enable-mode session 'probe #:grant #t)
        (assert-equal #:expect "probe-show"
          #:got (snapshot-binding session "C-c p")
          #:name "its key is in the compiled snapshot the host routes")
        (session-dispatch-hooks!
         session
         '(("event" . "view.load-changed") ("view" . "v1")
           ("state" . "started")))
        (assert-equal #:expect "started"
          #:got seen
          #:name "its hook saw the load event")
        (let ((rows (session-dispatch session 'probe-show '())))
          (assert-equal #:expect '("the probe's row")
            #:got (map prompt-row-title rows)
            #:name "its command opened a prompt with its own row"))
        (assert-equal #:expect '(("block" "probe.example" "probe"))
          #:got (map (lambda (rule)
                       (list (assoc-ref rule "action")
                             (assoc-ref rule "pattern")
                             (assoc-ref rule "mode")))
                     (intercept-rules session))
          #:name "and its intercept rule is in the bundle the host executes")
        (assert-equal #:expect '("network")
          #:got (vector->list (policy-capabilities (session-policy session)))
          #:name "with its capability declared where a policy can account for it")))))

(define (spec)
  (veritas-run modes-suite))
