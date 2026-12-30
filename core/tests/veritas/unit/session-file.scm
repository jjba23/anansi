;; anansi -- a session on disk, spec for `(anansi session-file)' and the
;; session's restore (README.md, the roadmap, task M4-08)
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; M4-08's *done when* is a restart that restores tabs, splits and positions,
;; and an unselected page that is not loaded.  The session here is built the way
;; a person builds one -- open a page, pin the tab, open another, split it -- then
;; written, read and restored into a fresh session, and the requests the restored
;; session makes are the proof of the lazy load: one create and one navigate for
;; the active tab, and nothing at all for the tab nobody is looking at.
;;
;; Version 2 of the session datum also carries groups, custom tab names and
;; collapse; version 1 datums from older sessions still restore, with those
;; fields at their defaults.

(define-module (veritas unit session-file)
  #:use-module (veritas veritas)
  #:use-module (anansi session)
  #:use-module (anansi session-file)
  #:use-module (anansi buffer)
  #:use-module (anansi frame)
  #:use-module (anansi tab)
  #:use-module (anansi window)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (srfi srfi-60)
  #:export (spec))

(define (temporary-directory)
  (or (getenv "TMPDIR") "/tmp"))

(define (call-with-temporary-directory thunk)
  (let ((path (string-append (temporary-directory)
                             "/anansi-session-"
                             (symbol->string (gensym "session-"))
                             "-"
                             (number->string (getpid)))))
    (mkdir path)
    (define (cleanup)
      (for-each (lambda (name)
                  (unless (member name '("." ".."))
                    (let ((entry (string-append path "/" name)))
                      (when (file-exists? entry) (delete-file entry)))))
                (scandir path)))
    (catch #t
           (lambda ()
             (let ((result (thunk path)))
               (cleanup)
               result))
           (lambda (key . arguments)
             (cleanup)
             (apply throw key arguments)))))

;; A session over a host that records its requests and answers the two the core
;; keeps: a view handle for `view.create', and the empty object for everything
;; else.  The events are dropped; this suite is about the requests a restore
;; makes, which is what "the page is not loaded" means on the wire.
(define (recording-session recorded)
  (make-session #:request (lambda (method parameters)
                            (vector-set! recorded 0
                                         (cons (cons method parameters)
                                               (vector-ref recorded 0)))
                            (if (equal? method "view.create")
                              (list (cons "view" "v1"))
                              '()))
                #:close (lambda () #t)
                #:send (lambda (message) #t)))

(define (requests recorded)
  (reverse (vector-ref recorded 0)))

;; A person's session: one pinned page, a second tab with a split.
(define (a-day-session recorded)
  (let ((session (recording-session recorded)))
    (session-dispatch session 'open-url (list "https://one.example/"))
    (session-dispatch session 'tab-pin '())
    (session-dispatch session 'tab-new (list "https://two.example/"))
    (session-dispatch session 'split-window-right '())
    session))

;; A tree session: a group holding a renamed, collapsed tab.
(define (a-tree-session recorded)
  (let ((session (recording-session recorded)))
    (session-dispatch session 'open-url (list "https://one.example/"))
    (session-dispatch session 'tab-new (list "https://two.example/"))
    (session-dispatch session 'tab-group '())
    (session-prompt-input! session "text" "Work")
    (session-prompt-input! session "key" "RET")
    (session-dispatch session 'tab-rename '())
    (session-prompt-input! session "text" "Inbox")
    (session-prompt-input! session "key" "RET")
    (session-dispatch session 'tab-toggle-collapse '())
    session))

;; Drop the version 2 clauses from a tab entry so a datum reads as version 1.
(define (v1-tab-entry entry)
  (cons 'tab
        (filter (lambda (clause)
                  (not (memq (car clause) '(name collapsed))))
                (cdr entry))))

(define session-file-suite
  (suite "a session is a file, and a restart loads one page"
    (test "the tabs, splits, pins and cursors come back"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/session.scm"))
                (before (a-day-session (vector '() '())))
                (datum (session->sexp before)))
           (write-session-file! path before)
           (assert-equal #:expect #o600
             #:got (bitwise-and (stat:mode (stat path)) #o777)
             #:name "a session is readable only by its owner")
           (let ((restored (recording-session (vector '() '()))))
             (session-restore! restored (read-session-file path))
             (let* ((workspace (session-workspace restored))
                    (tabs (workspace-tabs workspace)))
               (assert-equal #:expect '(1 2)
                 #:got (map tab-id tabs)
                 #:name "both tabs are back, in strip order")
               (assert-equal #:expect 2
                 #:got (tab-id (workspace-active-tab workspace))
                 #:name "the tab that was shown is shown")
               (assert-true (tab-pinned? (car tabs))
                 #:name "the pin is back")
               (assert-equal #:expect 2
                 #:got (length (frame-windows (session-frame restored)))
                 #:name "the split has its two panes")
               (assert-equal #:expect "https://two.example/"
                 #:got (buffer-url (session-buffer restored))
                 #:name "the active pane shows the page it showed")
               (assert-equal #:expect datum
                 #:got (session->sexp restored)
                 #:name "and the datum that comes back is the datum that went in"))))))

      (test "a restore loads only the active tab's page"
        (call-with-temporary-directory
         (lambda (directory)
           (let* ((path (string-append directory "/session.scm"))
                  (before (a-day-session (vector '() '())))
                  (recorded (vector '() '())))
             (write-session-file! path before)
             (let ((restored (recording-session recorded)))
               (session-restore! restored (read-session-file path))
               (session-resume! restored)
               (let ((methods (map car (requests recorded))))
                 (assert-equal #:expect '("view.create" "view.command")
                   #:got methods
                   #:name "one view and one navigation, for one page")
                 (assert-equal #:expect "https://two.example/"
                   #:got (assoc-ref (assoc-ref (assoc-ref (cadr (requests recorded))
                                                          "params")
                                               "arguments")
                                    "url")
                   #:name "the navigation is the active tab's page")
                 (let* ((tabs (workspace-tabs (session-workspace restored)))
                        (inactive (car tabs)))
                   (assert-equal #:expect 'unloaded
                     #:got (tab-lifecycle inactive)
                     #:name "the unselected tab is still unloaded")
                   (assert-false
                     (any window-view (frame-windows (tab-frame inactive)))
                     #:name "and it has no view at all")))))))))

    (test "groups, custom tab names and collapse survive a save and restore"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/session.scm"))
                (before (a-tree-session (vector '() '())))
                (datum (session->sexp before)))
           (write-session-file! path before)
           (let ((restored (recording-session (vector '() '()))))
             (session-restore! restored (read-session-file path))
             (let* ((workspace (session-workspace restored))
                    (groups (workspace-groups workspace))
                    (group (car groups))
                    (tab (second (workspace-tabs workspace)))
                    (active (workspace-active-tab workspace)))
               (assert-equal #:expect 1
                 #:got (workspace-group-count workspace)
                 #:name "the group is back")
               (assert-equal #:expect "Work"
                 #:got (tab-group-name group)
                 #:name "with its name")
               (assert-equal #:expect "blue"
                 #:got (tab-group-color group)
                 #:name "with its colour")
               (assert-true (tab-group-collapsed? group)
                 #:name "and its collapsed state")
               (assert-equal #:expect "Inbox"
                 #:got (tab-name tab)
                 #:name "the tab's custom name is back")
               (assert-equal #:expect (tab-group-id group)
                 #:got (tab-parent tab)
                 #:name "and the tab hangs inside the group")
               (assert-equal #:expect "Inbox"
                 #:got (tab-title active)
                 #:name "the active tab is still the renamed one")
               (assert-equal #:expect (tab-group-id group)
                 #:got (tab-parent active)
                 #:name "and is still inside the group")
               (assert-equal #:expect datum
                 #:got (session->sexp restored)
                 #:name "the version 2 datum comes back unchanged")))))))

    (test "a version 1 session datum still restores with tree defaults"
      (let* ((before (a-day-session (vector '() '())))
             (datum (session->sexp before))
             (v1 (cons 'anansi-session
                       (cons (list 'version 1)
                             (map (lambda (entry)
                                    (if (eq? (car entry) 'tab)
                                      (v1-tab-entry entry)
                                      entry))
                                  (cddr datum))))))
        (let ((restored (recording-session (vector '() '()))))
          (session-restore! restored v1)
          (let* ((workspace (session-workspace restored))
                 (tabs (workspace-tabs workspace)))
            (assert-equal #:expect 2
              #:got (length tabs)
              #:name "both version 1 tabs restore")
            (assert-true (tab-pinned? (car tabs))
              #:name "with the pin preserved")
            (assert-equal #:expect #f
              #:got (tab-name (car tabs))
              #:name "an unnamed tab has no custom name")
            (assert-false (tab-collapsed? (car tabs))
              #:name "and a tab starts expanded")
            (assert-equal #:expect '(version 2)
              #:got (cadr (session->sexp restored))
              #:name "the restored session writes as the current datum")))))

    (test "a torn or foreign session is ignored, not restored"
      (call-with-temporary-directory
       (lambda (directory)
         (let* ((path (string-append directory "/session.scm"))
                (session (a-day-session (vector '() '())))
                (text (session-file-text session))
                (torn (substring text 0 (- (string-length text) 40))))
           (call-with-output-file path (lambda (port) (display torn port)))
           (assert-equal #:expect #f
             #:got (load-session-file path)
             #:name "a session that ends early is not a session")
           (write-session-file! path session)
           (assert-true (pair? (read-session-file path))
             #:name "a whole file reads")))))

    (test "a session of another version is refused by name"
      (assert-true
        (and (catch 'session-file-error
                    (lambda ()
                      (envelope->session-datum
                       '(anansi-session-file (version 2)
                                             (digest "sha256:00")
                                             (session (anansi-session))))
                      #f)
                    (lambda (key . arguments) #t))
          #t)
        #:name "version 2 is a file this build does not read"))))

(define (spec)
  (veritas-run session-file-suite))

