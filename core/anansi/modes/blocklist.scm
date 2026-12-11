;; anansi -- the blocklist mode
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;; The first real mode (M3-08): a request the host must not make.
;;
;; It is a *file*, and that is the point of the task.  Nothing here is imported by
;; the core: the module is loaded by the program (`(anansi modes)' lists it), it
;; registers a mode, a command and a keymap in the session it is handed, and the
;; only names it uses are `(anansi api)'s.  A mode that needed a core change to
;; exist would be a mode the core's authors wrote; this one is a mode anybody
;; could have written.
;;
;; *What it compiles.*  The patterns in the configuration's `blocklist' row become
;; the policy bundle's `intercept' rules, one `block' rule each.  The host applies
;; them on the request path, so a blocked request never touches Lisp and the
;; browser does not slow down when the list grows: Section 7.3's whole reason for a
;; bundle.  With no patterns the section is empty, because a mode whose list is
;; empty must not add a rule that blocks everything.
;;
;; *What it declares.*  `network', because blocking is a statement about what the
;; mode may do with the network, and `view.load-changed', because the mode reads a
;; load's outcome so `describe-mode' can say what it touches.
;;
;; Nothing here names an OS, a path or an environment variable, and nothing here
;; runs on the input or frame path (invariant 12).

(define-module (anansi modes blocklist)
  #:declarative? #t
  #:use-module (anansi api)
  #:export (blocklist-rules
            open-blocklist-prompt
            define-blocklist-mode!))

;; The intercept rules the blocklist compiles, one per configured pattern.
;;
;; It is a *producer* and not a list: the patterns are a configuration row, and the
;; row can change between a start-up and a reload, so the rules are read when the
;; policy bundle is compiled rather than when the file is loaded.  The producer is
;; pure -- it reads, sorts nothing and writes nothing -- because the bundle's
;; compile is a read.
(define (blocklist-rules session buffer mode)
  (map (lambda (pattern)
         (list (cons "action" "block") (cons "pattern" pattern)))
       (config-value (session-config session) 'blocklist)))

;; The rows of the prompt: one per configured pattern, so opening the mode's
;; prompt answers "what is blocked right now?" without the REPL.
(define (blocklist-rows session)
  (map (lambda (pattern)
         (make-prompt-row #:id (string-append "pattern:" pattern)
                          #:title pattern
                          #:detail "a blocked host pattern"))
       (config-value (session-config session) 'blocklist)))

(define (open-blocklist-prompt session)
  "Show the host patterns the blocklist refuses, as a prompt's rows.

This is the `blocklist-prompt' command: it renders the mode's own state as prompt
rows, which is the part of the hackability contract (Section 4.9, item 3) that a
mode proves by doing rather than by describing."
  (let ((prompt (make-prompt #:title "Blocked host patterns" #:limit 20)))
    (prompt-add-source! prompt 'blocklist
                        (lambda (query deliver) (blocklist-rows session)))
    (prompt-refresh! prompt)
    (session-show-prompt! session prompt)
    prompt))

;; Turn the mode on when it is off and off when it is on.  A mode file's command
;; is an ordinary command: it takes the session and answers nothing a person has
;; to read, and `enable-mode' is what refuses a name the session does not have.
(define (blocklist-toggle session)
  "Turn the blocklist mode on or off for the focused buffer."
  (if (memq 'blocklist (buffer-modes (session-buffer session)))
    (disable-mode session 'blocklist)
    (enable-mode session 'blocklist)))

(define (define-blocklist-mode! session)
  "Define the blocklist mode and its two commands in @var{session}.

The program calls this once, before the configuration's `modes' row is enabled, so
`M-x' can offer `blocklist-toggle' and `blocklist-prompt' the moment the browser
starts.  The mode is not enabled here: enabling is the configuration's decision
(its `modes' row) or the user's (the toggle)."
  (let ((keys (make-keymap 'blocklist)))
    (define-key keys "C-c B" 'blocklist-toggle)
    (define-key keys "C-c P" 'blocklist-prompt)
    (define-command (session-registry session) 'blocklist-toggle '()
                    "Turn the blocklist mode on or off for the focused buffer."
                    blocklist-toggle
                    #:interactive '())
    (define-command (session-registry session) 'blocklist-prompt '()
                    "Show the host patterns the blocklist refuses."
                    open-blocklist-prompt
                    #:interactive '())
    (define-mode (session-modes session) 'blocklist
                 "Refuse network requests whose host matches the blocklist row."
                 #:keymap keys
                 #:priority 20
                 #:events '(view.load-changed)
                 #:capabilities '(network)
                 #:intercept blocklist-rules)))
