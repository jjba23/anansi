;; anansi -- saving a page as a PDF or a BMP screenshot, spec for `save-page`
;;
;; SPDX-License-Identifier: MIT
;; Copyright ?? Josep Bigorra <jjbigorra@gmail.com>

;; The command's own half: the path it asks for, the suffix that chooses the
;; writer, the `view.command save-page` message it sends, and the refusals that
;; happen before an engine is asked.  The host's half -- the adapter it reaches
;; and the bytes it writes -- is `anansi-host/tests/cef_capture.rs` and the
;; adapter's own M6-01 check.
;;
;; The fixture is the storage spec's: a fake host that records every request and
;; answers from a script, so the command is observed as the protocol message it
;; is, with no socket and no file.

(define-module (veritas unit capture)
  #:use-module (veritas veritas)
  #:use-module (anansi api)
  #:use-module ((anansi session)
                #:select (session-input-prompt
                          session-messages))
  #:use-module ((anansi failures) #:select (make-ipc-error))
  #:use-module (ice-9 regex)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (spec))

;; The sentence of the `command-error' THUNK raised, or #f.
(define (refusal-message thunk)
  (catch 'command-error
         (lambda () (thunk) #f)
         (lambda (key procedure message arguments data)
           (apply format #f message arguments))))

;; A session over a host that records every request and answers REFUSAL for a
;; save.  It mints one view per `view.create`.
(define* (capture-session #:key (refusal #f))
  (let ((requests '())
        (views 0))
    (let ((session
           (make-session
            #:request
            (lambda (method parameters)
              (set! requests (append requests (list (cons method parameters))))
              (cond
                [(equal? "view.create" method)
                 (set! views (+ views 1))
                 (list (cons "view" (format #f "v~a" views)))]
                [(and refusal
                   (equal? "save-page" (assoc-ref parameters "command")))
                 (throw 'ipc-error refusal)]
                [else '()]))
            #:close (lambda () #t)
            #:send (lambda (message) #t))))
      (cons session (lambda () requests)))))

;; The save-page commands a session sent, oldest first.
(define (save-requests pair)
  (filter (lambda (request)
            (and (equal? "view.command" (car request))
              (equal? "save-page" (assoc-ref (cdr request) "command"))))
          ((cdr pair))))

;; Type PATH into the command's open input prompt and press Return.
(define (type-path! session path)
  (session-prompt-input! session "text" path)
  (session-prompt-input! session "key" "RET"))

(define capture-suite
  (suite "saving a page is one path and the engine's two writers"
    (test "a .pdf path sends save-page with the PDF kind"
      (let* ((pair (capture-session))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'save-page '())
        (assert-true (and (session-input-prompt session) #t)
          #:name "the command opens one input prompt for the path")
        (type-path! session "/tmp/anansi-page.pdf")
        (let ((sent (save-requests pair)))
          (assert-length #:expect 1 #:got sent
            #:name "one save is one request")
          (let ((parameters (cdr (car sent))))
            (assert-equal #:expect "v1"
              #:got (assoc-ref parameters "view")
              #:name "addressed to the focused window's view")
            (assert-equal #:expect '(("kind" . "pdf")
                                     ("path" . "/tmp/anansi-page.pdf"))
              #:got (assoc-ref parameters "arguments")
              #:name "with the kind and the path as its only arguments")))
        (assert-equal #:expect #f
          #:got (session-input-prompt session)
          #:name "Return closes the prompt")
        (assert-true
          (and (any (lambda (message)
                      (string-contains message
                                       "saved the page to /tmp/anansi-page.pdf as a PDF"))
                    (session-messages session))
            #t)
          #:name "the echo area says what was written and where")))

    (test "a .bmp path chooses the screenshot writer"
      (let* ((pair (capture-session))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'save-page '())
        (type-path! session "/tmp/anansi-page.bmp")
        (let* ((sent (save-requests pair))
               (parameters (cdr (car sent))))
          (assert-equal #:expect '(("kind" . "screenshot")
                                   ("path" . "/tmp/anansi-page.bmp"))
            #:got (assoc-ref parameters "arguments")
            #:name "the same command sends the other writer"))))

    (test "a suffix outside the two writers is refused before the host is asked"
      (let* ((pair (capture-session))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'save-page '())
        (assert-matches
          #:pattern (make-regexp "end the path with \\.pdf or \\.bmp")
          #:got (refusal-message
                 (lambda ()
                   (session-prompt-input! session "text" "/tmp/page.png")
                   (session-prompt-input! session "key" "RET")))
          #:name "the refusal names both supported suffixes")
        (assert-equal #:expect '() #:got (save-requests pair)
          #:name "and no request was sent")
        (assert-true (and (session-input-prompt session) #t)
          #:name "the prompt keeps the text for correction")))

    (test "a window with no page refuses before it opens a prompt"
      (let* ((pair (capture-session))
             (session (car pair)))
        (assert-matches #:pattern (make-regexp "no page view")
          #:got (refusal-message (lambda () (session-dispatch session 'save-page '())))
          #:name "there is nothing to save")
        (assert-equal #:expect #f #:got (session-input-prompt session)
          #:name "and no prompt is opened")
        (assert-equal #:expect '() #:got (save-requests pair)
          #:name "and no request is sent")))

    (test "an engine that cannot save is refused with its own sentence"
      (let* ((pair (capture-session
                    #:refusal
                    (make-ipc-error
                     'capability-missing
                     "the Chromium adapter has no save format called pdf"
                     "save-page")))
             (session (car pair)))
        (session-dispatch session 'open-url (list "https://example.org/"))
        (session-dispatch session 'save-page '())
        (let ((sentence
               (refusal-message
                (lambda ()
                  (session-prompt-input! session "text" "/tmp/page.pdf")
                  (session-prompt-input! session "key" "RET")))))
          (assert-matches #:pattern (make-regexp "could not be saved to /tmp/page.pdf")
            #:got sentence
            #:name "the command names the destination it could not write")
          (assert-matches #:pattern (make-regexp "no save format called pdf")
            #:got sentence
            #:name "and repeats the host's own sentence")
          (assert-true (and (session-input-prompt session) #t)
            #:name "the prompt stays open for another destination")
          (assert-equal #:expect "/tmp/page.pdf"
            #:got (prompt-input (session-input-prompt session))
            #:name "and keeps the path the host refused"))))))

(define (spec)
  (veritas-run capture-suite))
