;;; navigisto -- an Emacs-like browser whose engine is a choice, not a fact
;;;
;;; SPDX-License-Identifier: MIT
;;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; Chrome's DevTools protocol is a WebSocket, which Guile on this
;;; computer does not have, so the socket is the Rust host's and the
;;; protocol is this file's.  That division is the whole design: the host
;;; knows what a socket is and nothing about pages, and this driver knows
;;; what a page is and nothing about sockets.
;;;
;;; The protocol is spoken as the browser speaks it unflattened: a target
;;; is created for the page, attached to, and the commands about the page
;;; are sent on the target's session, which is what keeps two pages drawn
;;; at once from answering each other's questions.
;;;
;;; Loading is awaited with a promise rather than polled, because a page
;;; that was read while it was still loading is a page with half its words
;;; and no reason for the other half.

;;; Code:

(define-module (navigisto engines chrome)
  #:use-module (ice-9 format)
  #:use-module (navigisto engine)
  #:use-module (navigisto json)
  #:use-module (navigisto wire)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (make-chrome-engine
            chrome-spawn
            chrome-call
            chrome-session
            chrome-page
            chrome-wait-for-load))

(define *identifier* (make-parameter 0))

(define (next-identifier!)
  (*identifier* (+ 1 (*identifier*)))
  (*identifier*))

(define* (host-call host method params)
  "Send METHOD to the Rust host HOST and return its value, or raise its reason."
  (call-with-values (lambda () (wire-call host method params))
    (lambda (ok? value)
      (if ok? value (error "navigisto: the host failed" value)))))

(define* (chrome-spawn host #:key (program "google-chrome")
                       (arguments '("--headless=new")))
  "Start PROGRAM headless and return the URL it says it listens on.

The URL is read from the program's own stderr rather than guessed from a
port, because a browser that guessed a DevTools port would be a browser
that connected to whatever else was listening there."
  (host-call host "spawn"
             (list (cons 'program program)
                   (cons 'args (list->vector
                                (append arguments
                                        (list "--remote-debugging-port=0"
                                              "--no-first-run"
                                              "--no-default-browser-check"
                                              "--disable-gpu"
                                              "about:blank"))))
                   (cons 'wait_for "DevTools listening on "))))

(define* (chrome-call host socket method #:key (params '()) (session #f)
                      (timeout 400))
  "Send METHOD with PARAMS on SOCKET, and return the result it answered.

Events are dropped and the first reply is awaited, because a DevTools
stream carries events the browser never asked for and a caller that took
the first message would take an event for an answer."
  (let* ((id (next-identifier!))
         (message (append (list (cons 'id id)
                                (cons 'method method)
                                (cons 'params params))
                          (if session
                            (list (cons 'sessionId session))
                            '()))))
    (host-call host "ws-send"
               (list (cons 'handle socket) (cons 'text (json-write message))))
    (let loop ((attempt 0))
      (if (>= attempt timeout)
        (error "navigisto: the engine did not answer" method)
        (let ((framed (host-call host "ws-recv"
                                 (list (cons 'handle socket)))))
          (if (json-object? framed)
            (let ((reply (json-read
                          (or (json-ref* framed 'text "null") "null"))))
              (if (and (json-object? reply)
                    (equal? id (json-ref* reply 'id -1)))
                (let ((error (json-ref* reply 'error #f)))
                  (if error
                    (error "navigisto: the engine refused" method
                           (json-ref* error 'message ""))
                    (json-ref* reply 'result '())))
                (loop (+ attempt 1))))
            (loop (+ attempt 1))))))))

(define (chrome-wait-for-load host socket session)
  "Wait until SESSION's page has loaded, and return #t.

The wait is a promise the page resolves when it loads and resolves
anyway after ten seconds, because an engine that never answered would
be an engine the browser would wait on forever."
  (chrome-call host socket "Runtime.evaluate"
               #:params (list (cons 'expression
                                    (string-append
                                     "new Promise(function (resolve) {"
                                     "if (document.readyState === 'complete') {"
                                     "resolve(true); } else {"
                                     "window.addEventListener('load',"
                                     " function () { resolve(true); },"
                                     " { once: true });"
                                     "setTimeout(function () { resolve(true); },"
                                     " 10000); } })"))
                              (cons 'awaitPromise #t)
                              (cons 'returnByValue #t))
               #:session session)
  #t)

(define* (chrome-session host socket)
  "Return the session SESSION's page is drawn on, or #f.

The page is drawn in a target of its own rather than in the browser's
first target, because the first target of Chrome is a blank tab and a
browser that drew into it would leave a blank tab after every page."
  (let* ((target (chrome-call host socket "Target.createTarget"
                              #:params (list (cons 'url "about:blank"))))
         (target-id (json-ref* target 'targetId #f))
         (attached (chrome-call host socket "Target.attachToTarget"
                                #:params (list (cons 'targetId target-id)
                                               (cons 'flatten #t))))
         (session (json-ref* attached 'sessionId #f)))
    (chrome-call host socket "Page.enable" #:session session)
    (chrome-call host socket "Runtime.enable" #:session session)
    session))

(define* (chrome-evaluate host socket session script)
  "Return what SCRIPT answers on SESSION's page, or #f."
  (let* ((result (chrome-call host socket "Runtime.evaluate"
                              #:params (list (cons 'expression script)
                                             (cons 'returnByValue #t))
                              #:session session))
         (answer (json-ref* result 'result '())))
    (json-ref* answer 'value #f)))

(define (chrome-page host socket session)
  "Return the page SESSION draws, as the page every engine hands back."
  (let ((url (chrome-evaluate host socket session "location.href"))
        (title (chrome-evaluate host socket session "document.title"))
        (html (chrome-evaluate host socket session
                               "document.documentElement.outerHTML")))
    (list (cons 'url (if (string? url) url ""))
          (cons 'title (if (string? title) title ""))
          (cons 'html (if (string? html)
                        (string-append "<!doctype html>" html)
                        "<p>The page drew nothing.</p>")))))

(define (chrome-navigate host socket session url)
  "Make SESSION's page fetch URL, wait for it, and return it."
  (chrome-call host socket "Page.navigate"
               #:params (list (cons 'url url)) #:session session)
  (chrome-wait-for-load host socket session)
  (chrome-page host socket session))

(define (chrome-history host socket session direction)
  "Go back or forward in SESSION's history, and return the page.

The history is read and indexed rather than asked to go back by a
script, because `history.back' is not something DevTools can wait for,
and a browser that read the page before it arrived would draw the page
it was on."
  (let* ((history (chrome-call host socket "Page.getNavigationHistory"
                               #:session session))
         (index (json-ref* history 'currentIndex 0))
         (entries (json-ref* history 'entries (vector)))
         (wanted (if (eq? direction 'back) (- index 1) (+ index 1))))
    (when (and (>= wanted 0) (< wanted (vector-length entries)))
      (let* ((entry (vector-ref entries wanted))
             (entry-id (json-ref* entry 'id #f)))
        (chrome-call host socket "Page.navigateToHistoryEntry"
                     #:params (list (cons 'entryId entry-id))
                     #:session session)
        (chrome-wait-for-load host socket session)))
    (chrome-page host socket session)))

(define (chrome-dispatch host socket session method params)
  "Return what METHOD with PARAMS answers on SESSION's page."
  (case method
    ((navigate)
     (chrome-navigate host socket session (json-ref* params 'url #f)))
    ((reload)
     (chrome-call host socket "Page.reload" #:session session)
     (chrome-wait-for-load host socket session)
     (chrome-page host socket session))
    ((back) (chrome-history host socket session 'back))
    ((forward) (chrome-history host socket session 'forward))
    ((title) (chrome-evaluate host socket session "document.title"))
    ((url) (chrome-evaluate host socket session "location.href"))
    ((execute)
     (chrome-evaluate host socket session (json-ref* params 'script "")))
    ((screenshot)
     (chrome-call host socket "Page.captureScreenshot"
                  #:params (list (cons 'format "png")) #:session session))
    (else (list (cons 'error (format #f "no ~a" method))))))

(define* (make-chrome-engine #:key (program "google-chrome")
                             (host-program "navigisto-host"))
  "Return the Chrome engine, drawn through the Rust host.

The host is started once for the engine and kept for the page's life,
because a host started for every question would be a browser that took
longer to ask a question than to answer it."
  (make-engine 'chrome
               '(navigate reload back forward title url execute screenshot)
               (lambda ()
                 (let* ((host (wire-open-pipe #:program host-program))
                        (spawned (chrome-spawn host #:program program))
                        (url (json-ref* spawned 'url #f))
                        (socket (json-ref* (host-call
                                            host "ws-connect"
                                            (list (cons 'url url)))
                                           'handle #f))
                        (session (chrome-session host socket))
                        (replies '()))
                   (make-wire
                    #:write-line
                    (lambda (line)
                      (let* ((request (json-read line))
                             (method (json-ref* request 'method "navigate"))
                             (params (json-ref* request 'params '()))
                             (value (chrome-dispatch
                                     host socket session
                                     (if (string? method)
                                       (string->symbol method)
                                       method)
                                     params))
                             (reply (json-write
                                     (list (cons 'id (json-ref* request 'id 0))
                                           (cons 'ok #t)
                                           (cons 'value value)))))
                        (set! replies (append replies (list reply)))
                        line))
                    #:read-line
                    (lambda ()
                      (let ((line (if (null? replies)
                                    "{\"ok\":false,\"error\":\"closed\"}"
                                    (car replies))))
                        (set! replies (cdr replies))
                        line))
                    #:close
                    (lambda ()
                      (catch #t
                             (lambda ()
                               (host-call host "close"
                                          (list (cons 'handle
                                                      (json-ref* spawned 'handle 0))))
                               (lambda args #f))
                             (catch #t (lambda () (wire-close! host))
                                    (lambda args #f))
                             #t)))))))
